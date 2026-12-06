//
//  OutputDevices+CoreAudio.swift
//  Quality
//

import Foundation
import CoreAudio
import SimplyCoreAudio
import CoreAudioTypes
import WidgetKit

extension OutputDevices {
    func getDeviceSampleRate() {
        processQueue.async { [weak self] in
            self?.refreshCurrentOutputFormat()
        }
    }

    func outputDeviceDidChange(
        updatedSelectedDevice: AudioDevice?? = nil,
        updatedDefaultDevice: AudioDevice?? = nil
    ) {
        processQueue.async { [weak self] in
            guard let self else { return }
            if let updatedSelectedDevice {
                self.activeSelectedOutputDevice = updatedSelectedDevice
            }
            if let updatedDefaultDevice {
                self.activeDefaultOutputDevice = updatedDefaultDevice
            }
            if let op = self.dacSwitch {
                // A change to the system default leaves a manually selected
                // DAC in control, and should not invalidate its generation.
                if self.dacContextIsCurrent(op) { return }
                self.cancelDACSwitch()
            }
            self.refreshCurrentOutputFormat()
            self.cancelRetryTimer()
            self.coreAudioController.cancelPendingDirectWrite()
            self.currentTrackGeneration &+= 1
            self.pendingCandidate = nil
            self.writeConfirmationCoordinator.invalidate()
            self.signalProbe.invalidate(deviceID: nil)
            self.arbitrationTracker.resetConflict()
            self.setMultiPlayerConflictActive(false)
            self.isArbitrationPending = false
            self.arbitrationConfirmedSinglePlayer = nil
            self.arbitrationEvaluatedAt = nil
            self.multiPlayerStabilizationWorkItem?.cancel()
            self.multiPlayerStabilizationWorkItem = nil
            // Preserve the current track's verified format evidence across output device
            // switches, while resetting the probe retry budget for the new DAC.
            self.formatProbeBudget.resetForNewWindow()
            if self.isAppleMusicSource {
                if let lastKnown = self.appleMusicState.lastKnownSampleRate {
                    self.appleMusicState.sampleRateState = .resolved(lastKnown)
                } else if self.appleMusicState.sampleRateState == .querying {
                    self.appleMusicState.sampleRateState = .waiting
                }
            }

            let controlledDevice = self.controlledOutputDevice
            guard let controlledDeviceID = controlledDevice?.id else { return }

            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activeOutputPlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: controlledDeviceID
            )

            guard !activeOutputPlayers.isEmpty else {
                RateSyncLog.switching.info("[OutputDevice] no registered player actively outputting to controlled device \(controlledDeviceID), preserving current format")
                self.arbitrationTracker.handleEmptyProcesses()
                return
            }

            self.evaluateMultiPlayerActivityInternal(
                controlledDeviceID: controlledDeviceID,
                processes: processes,
                activeOutputPlayers: activeOutputPlayers,
                requiresLiveEvidence: activeOutputPlayers.count == 1
            )
        }
    }

    func hasConfirmedTrackFormat(for track: MediaTrack) -> Bool {
        trackFormatCache.hasConfirmedFormat(for: track)
    }

    func isTrackLockedOnDevice(_ track: MediaTrack, device: AudioDevice?) -> Bool {
        trackFormatCache.isTrackLocked(
            track,
            deviceRate: device?.nominalSampleRate,
            deviceUID: device?.uid
        )
    }

    func isCurrentDeviceMatched(for track: MediaTrack, device: AudioDevice?) -> Bool {
        trackFormatCache.isDeviceMatched(
            track,
            deviceUID: device?.uid,
            sampleRate: device?.nominalSampleRate,
            bitDepth: coreAudioController.outputBitDepth(for: device),
            enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue
        )
    }

    func refreshCurrentOutputFormat() {
        let device = controlledOutputDevice
        guard let sampleRate = device?.nominalSampleRate,
              sampleRate.isFinite,
              sampleRate > 0 else {
            previousSampleRate = nil
            previousBitDepth = nil
            RateSyncWidgetConfiguration.clearAudioFormat()
            reloadWidgetTimeline(reason: "output format unavailable")
            DispatchQueue.main.async { [weak self] in
                self?.currentSampleRate = nil
                self?.currentBitDepth = nil
            }
            return
        }

        let bitDepth = coreAudioController.outputBitDepth(for: device)
        let previousFormat = RateSyncWidgetConfiguration.loadAudioFormat()
        let formatChanged = previousFormat?.sampleRate != sampleRate
            || previousFormat?.bitDepth != bitDepth

        DispatchQueue.main.async { [weak self] in
            self?.currentSampleRate = sampleRate / 1_000
            self?.currentBitDepth = bitDepth
        }
        previousSampleRate = sampleRate
        previousBitDepth = bitDepth

        guard formatChanged else { return }
        RateSyncWidgetConfiguration.saveAudioFormat(sampleRate: sampleRate, bitDepth: bitDepth)
        reloadWidgetTimeline(reason: "output format refreshed")
    }

    func getFormats(device: AudioDevice, supportedRates: [Float64]? = nil) -> [AudioStreamBasicDescription]? {
        coreAudioController.formats(for: device, supportedRates: supportedRates)
    }

    func recordFormatWrite(
        _ applySucceeded: Bool,
        change: DeviceFormatChange,
        sourceRate: Double,
        sourceBitDepth: Int?,
        currentOutputBitDepth: Int?,
        generation: UInt64
    ) {
        let defaultDevice = change.device
        let suitableFormat = change.format
        if !applySucceeded {
            if let currentTrack {
                trackFormatCache.remove(currentTrack)
            }
            let currentStreamFormat = coreAudioController.outputStreamPhysicalFormat(for: defaultDevice)
            let fallback = DeviceFormatVerification.fallbackStateOnFailure(
                nominalRate: defaultDevice.nominalSampleRate,
                streamPhysicalFormat: currentStreamFormat,
                currentOutputBitDepth: currentOutputBitDepth,
                previousSampleRate: previousSampleRate,
                previousBitDepth: previousBitDepth
            )
            RateSyncLog.switching.error("Device '\(defaultDevice.name, privacy: .public)' rejected format target=(\(suitableFormat.mSampleRate, privacy: .public) Hz, \(suitableFormat.mBitsPerChannel, privacy: .public) bit) nominal=(\(defaultDevice.nominalSampleRate ?? -1, privacy: .public) Hz)")
            if let fallbackRate = fallback.sampleRate {
                updateSampleRate(
                    fallbackRate,
                    bitDepth: fallback.bitDepth,
                    runUserScript: false,
                    preserveCandidate: true
                )
            } else {
                previousSampleRate = nil
                previousBitDepth = fallback.bitDepth
            }
            pendingCandidate = RateGateDecisionPolicy.CandidateTracking(
                rate: suitableFormat.mSampleRate,
                generation: generation,
                firstSeen: Date()
            )
            return
        }

        let postApplyReadBackBitDepth = coreAudioController.outputBitDepth(for: defaultDevice)
        let finalAppliedBitDepth = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            sourceReportedBitDepth: sourceBitDepth,
            targetBitDepth: suitableFormat.mBitsPerChannel,
            readBackBitDepth: postApplyReadBackBitDepth,
            currentOutputBitDepth: currentOutputBitDepth,
            previousBitDepth: previousBitDepth
        )
        updateSampleRate(suitableFormat.mSampleRate, bitDepth: finalAppliedBitDepth, runUserScript: true)
        cancelRetryTimer()
        if let currentTrack {
            trackFormatCache.recordLockedResult(
                currentTrack,
                deviceUID: defaultDevice.uid,
                sampleRate: suitableFormat.mSampleRate,
                bitDepth: finalAppliedBitDepth,
                sourceSampleRate: sourceRate,
                protecting: currentTrack
            )
            if let bundleID = Self.resolveBundleIdentifier(track: currentTrack) {
                recordConfirmedPlayerFormat(
                    bundleIdentifier: bundleID,
                    sampleRate: suitableFormat.mSampleRate,
                    bitDepth: finalAppliedBitDepth,
                    track: currentTrack,
                    sourceSampleRate: sourceRate,
                    sourceBitDepth: sourceBitDepth,
                    deviceUID: defaultDevice.uid
                )
            }
        }
    }
    
    func updateSampleRate(
        _ sampleRate: Float64,
        bitDepth: Int?,
        runUserScript: Bool = true,
        preserveCandidate: Bool = false
    ) {
        self.previousSampleRate = sampleRate
        if !preserveCandidate {
            self.pendingCandidate = nil
        }
        self.previousBitDepth = bitDepth
        RateSyncWidgetConfiguration.saveAudioFormat(sampleRate: sampleRate, bitDepth: bitDepth)
        reloadWidgetTimeline(reason: "RateSync applied format")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let readableSampleRate = sampleRate / 1000
            self.currentSampleRate = readableSampleRate
            self.currentBitDepth = bitDepth
        }
        if runUserScript {
            UserScriptRunner.run(sampleRate: sampleRate, bitDepth: bitDepth)
        }
    }

}

/// All CoreAudio access for a write uses the device and format selected before
/// pausing. Bookkeeping stays on processQueue after the result is validated.
struct DeviceFormatChange {
    let device: AudioDevice
    let format: AudioStreamBasicDescription
    let writesBitDepth: Bool

    func apply() -> Bool {
        write() && isApplied()
    }

    func write() -> Bool {
        if writesBitDepth {
            guard let stream = device.streams(scope: .output)?.first else { return false }
            if stream.physicalFormat != format { stream.physicalFormat = format }
            return true
        }
        return device.setNominalSampleRate(format.mSampleRate)
    }

    func isApplied() -> Bool {
        if writesBitDepth {
            return DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: format.mSampleRate, targetBitDepth: format.mBitsPerChannel,
                streamPhysicalFormat: device.streams(scope: .output)?.first?.physicalFormat,
                nominalRate: device.nominalSampleRate
            )
        }
        return DeviceFormatVerification.isSampleRateApplied(targetRate: format.mSampleRate,
                                                          nominalRate: device.nominalSampleRate, rateSetOk: true)
    }
}
