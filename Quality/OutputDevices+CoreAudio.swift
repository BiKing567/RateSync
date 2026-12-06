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
            self.cancelPendingDirectFormatWrite()
            self.currentTrackGeneration &+= 1
            self.pendingCandidate = nil
            self.writeConfirmationCoordinator.invalidate()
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
                if let lastKnown = self.appleMusicLastKnownCurrentTrackSampleRate {
                    self.appleMusicSampleRateState = .resolved(lastKnown)
                } else if self.appleMusicSampleRateState == .querying {
                    self.appleMusicSampleRateState = .waiting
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
        trackAndSample[track] != nil || trackDeviceMatch[track] != nil
    }

    func isTrackLockedOnDevice(_ track: MediaTrack, device: AudioDevice?) -> Bool {
        guard let lockedRate = trackAndSample[track],
              let deviceRate = device?.nominalSampleRate,
              deviceRate == lockedRate else {
            return false
        }
        if let lockedUID = trackLockedDeviceUID[track],
           let currentUID = device?.uid,
           lockedUID != currentUID {
            return false
        }
        return true
    }

    func outputBitDepth(for device: AudioDevice?) -> Int? {
        device?.streams(scope: .output)?.first?.physicalFormat
            .map { Int($0.mBitsPerChannel) }
            .flatMap { $0 > 0 ? $0 : nil }
    }

    func isCurrentDeviceMatched(for track: MediaTrack, device: AudioDevice?) -> Bool {
        let currentBitDepth = outputBitDepth(for: device)
        return SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: trackAndSample[track],
            lockedBitDepth: trackAndBitDepth[track],
            lockedDeviceUID: trackLockedDeviceUID[track],
            confirmedMatch: trackDeviceMatch[track],
            currentDeviceUID: device?.uid,
            currentDeviceSampleRate: device?.nominalSampleRate,
            currentDeviceBitDepth: currentBitDepth,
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

        let bitDepth = outputBitDepth(for: device)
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

    func supportedSampleRates(for device: AudioDevice) -> [Float64]? {
        if let cached = cachedDeviceFormats, cached.deviceID == device.id {
            return cached.nominalRates
        }
        guard let rates = device.nominalSampleRates else { return nil }
        if let formats = getFormats(device: device, supportedRates: rates) {
            cachedDeviceFormats = (device.id, rates, formats)
        }
        return rates
    }

    func getFormats(device: AudioDevice, supportedRates: [Float64]? = nil) -> [AudioStreamBasicDescription]? {
        if let cached = cachedDeviceFormats, cached.deviceID == device.id {
            return cached.formats
        }
        let streams = device.streams(scope: .output)
        guard let rangedFormats = streams?.first?.availablePhysicalFormats else { return nil }
        let rates = supportedRates ?? device.nominalSampleRates ?? []
        let expanded = AudioFormatSelector.expandRangedFormats(rangedFormats, supportedSampleRates: rates)
        cachedDeviceFormats = (device.id, rates, expanded)
        return expanded
    }

    func setFormats(device: AudioDevice?, format: AudioStreamBasicDescription?) {
        guard let device, let format else { return }
        let streams = device.streams(scope: .output)
        if streams?.first?.physicalFormat != format {
            streams?.first?.physicalFormat = format
        }
    }

    func recordFormatWrite(_ applySucceeded: Bool, change: DeviceFormatChange, source first: CMPlayerStats,
                           currentOutputBitDepth: Int?, generation: UInt64) {
        let defaultDevice = change.device
        let suitableFormat = change.format
        let sampleRate = first.sampleRate
        if !applySucceeded {
            if let currentTrack = currentTrack {
                self.clearTrackFormatCache(for: currentTrack)
            }
            let streams = defaultDevice.streams(scope: .output)
            let currentStreamFormat = streams?.first?.physicalFormat
            let fallback = DeviceFormatVerification.fallbackStateOnFailure(
                nominalRate: defaultDevice.nominalSampleRate,
                streamPhysicalFormat: currentStreamFormat,
                currentOutputBitDepth: currentOutputBitDepth,
                previousSampleRate: previousSampleRate,
                previousBitDepth: previousBitDepth
            )
            RateSyncLog.switching.error("Device '\(defaultDevice.name, privacy: .public)' rejected format target=(\(suitableFormat.mSampleRate, privacy: .public) Hz, \(suitableFormat.mBitsPerChannel, privacy: .public) bit) nominal=(\(defaultDevice.nominalSampleRate ?? -1, privacy: .public) Hz)")
            if let fallbackRate = fallback.sampleRate {
                self.updateSampleRate(
                    fallbackRate,
                    bitDepth: fallback.bitDepth,
                    runUserScript: false,
                    preserveCandidate: true
                )
            } else {
                self.previousSampleRate = nil
                self.previousBitDepth = fallback.bitDepth
            }
            self.pendingCandidate = RateGateDecisionPolicy.CandidateTracking(
                rate: suitableFormat.mSampleRate,
                generation: generation,
                firstSeen: Date()
            )
            return
        }

        let postApplyReadBackBitDepth = outputBitDepth(for: defaultDevice)
        let finalAppliedBitDepth = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            sourceReportedBitDepth: first.bitDepth,
            targetBitDepth: suitableFormat.mBitsPerChannel,
            readBackBitDepth: postApplyReadBackBitDepth,
            currentOutputBitDepth: currentOutputBitDepth,
            previousBitDepth: previousBitDepth
        )
        self.updateSampleRate(suitableFormat.mSampleRate, bitDepth: finalAppliedBitDepth, runUserScript: true)
        self.cancelRetryTimer()
        if let currentTrack = currentTrack {
            self.cacheTrackResult(
                currentTrack,
                deviceUID: defaultDevice.uid,
                sampleRate: suitableFormat.mSampleRate,
                bitDepth: finalAppliedBitDepth,
                sourceSampleRate: sampleRate,
                sourceBitDepth: first.bitDepth
            )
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

    /// Some USB drivers acknowledge the write before publishing the new
    /// stream format. Retry only readback, without blocking or writing twice.
    func performDeviceFormatWrite(
        _ change: DeviceFormatChange,
        readbackAttempt: Int = 0,
        isStillCurrent: @escaping () -> Bool,
        canRetry: @escaping () -> Bool = { true },
        assignWork: @escaping (DispatchWorkItem) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        let work = DispatchWorkItem { [weak self] in
            let accepted = readbackAttempt > 0 || change.write()
            let applied = accepted && change.isApplied()
            self?.processQueue.async { [weak self] in
                guard let self, isStillCurrent() else { return }
                if DACSwitchPolicy.shouldRetryReadback(accepted: accepted, applied: applied, attempt: readbackAttempt),
                   canRetry() {
                    self.performDeviceFormatWrite(
                        change,
                        readbackAttempt: readbackAttempt + 1,
                        isStillCurrent: isStillCurrent,
                        canRetry: canRetry,
                        assignWork: assignWork,
                        completion: completion
                    )
                } else {
                    completion(applied)
                }
            }
        }
        assignWork(work)
        if readbackAttempt == 0 {
            dacWriteQueue.async(execute: work)
        } else {
            dacWriteQueue.asyncAfter(deadline: .now() + DACSwitchPolicy.readbackInterval, execute: work)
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
