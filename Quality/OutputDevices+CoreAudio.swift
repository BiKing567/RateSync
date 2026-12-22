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
    func outputDeviceDidChange(updatedSelectedDevice: AudioDevice?? = nil, updatedDefaultDevice: AudioDevice?? = nil) {
        processQueue.async { [weak self] in
            guard let self else { return }
            if let updatedSelectedDevice { self.activeSelectedOutputDevice = updatedSelectedDevice }
            if let updatedDefaultDevice { self.activeDefaultOutputDevice = updatedDefaultDevice }
            if let op = self.dacSwitch {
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
            self.resetMultiPlayerConflict()
            self.isArbitrationPending = false
            self.arbitrationConfirmedSinglePlayer = nil
            self.arbitrationEvaluatedAt = nil
            self.multiPlayerStabilizationWorkItem?.cancel()
            self.multiPlayerStabilizationWorkItem = nil
            self.formatProbeBudget.resetForNewWindow()
            if self.isAppleMusicSource {
                if let lastKnown = self.appleMusicState.lastKnownSampleRate {
                    self.appleMusicState.sampleRateState = .resolved(lastKnown)
                } else if self.appleMusicState.sampleRateState == .querying {
                    self.appleMusicState.sampleRateState = .waiting
                }
            }

            guard let controlledDeviceID = self.controlledOutputDevice?.id else { return }
            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes, controlledDeviceID: controlledDeviceID
            )
            guard !activePlayers.isEmpty else {
                RateSyncLog.switching.info("[OutputDevice] no registered player actively outputting to controlled device \(controlledDeviceID), preserving current format")
                self.arbitrationTracker.handleEmptyProcesses()
                return
            }
            self.evaluateMultiPlayerActivityInternal(
                controlledDeviceID: controlledDeviceID, processes: processes,
                activeOutputPlayers: activePlayers, requiresLiveEvidence: activePlayers.count == 1
            )
        }
    }

    func isTrackLockedOnDevice(_ track: MediaTrack, device: AudioDevice?) -> Bool {
        trackFormatCache.isTrackLocked(track, deviceRate: device?.nominalSampleRate, deviceUID: device?.uid)
    }

    func isCurrentDeviceMatched(for track: MediaTrack, device: AudioDevice?) -> Bool {
        trackFormatCache.isDeviceMatched(
            track, deviceUID: device?.uid, sampleRate: device?.nominalSampleRate,
            bitDepth: coreAudioController.outputBitDepth(for: device),
            enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue
        )
    }

    private func publishOutputFormat(_ sampleRate: Float64?, bitDepth: Int?) {
        let apply = { [weak self] in
            self?.currentSampleRate = sampleRate.map { $0 / 1_000 }
            self?.currentBitDepth = bitDepth
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func refreshCurrentOutputFormat() {
        let device = controlledOutputDevice
        guard let sampleRate = device?.nominalSampleRate, sampleRate.isFinite, sampleRate > 0 else {
            previousSampleRate = nil
            previousBitDepth = nil
            RateSyncWidgetConfiguration.clearAudioFormat()
            reloadWidgetTimeline(reason: "output format unavailable")
            publishOutputFormat(nil, bitDepth: nil)
            return
        }

        let bitDepth = coreAudioController.outputBitDepth(for: device)
        let previousFormat = RateSyncWidgetConfiguration.loadAudioFormat()
        let formatChanged = previousFormat?.sampleRate != sampleRate || previousFormat?.bitDepth != bitDepth
        publishOutputFormat(sampleRate, bitDepth: bitDepth)
        previousSampleRate = sampleRate
        previousBitDepth = bitDepth

        guard formatChanged else { return }
        RateSyncWidgetConfiguration.saveAudioFormat(sampleRate: sampleRate, bitDepth: bitDepth)
        reloadWidgetTimeline(reason: "output format refreshed")
    }

    func recordFormatWrite(
        _ applySucceeded: Bool, change: DeviceFormatChange, sourceRate: Double,
        sourceBitDepth: Int?, currentOutputBitDepth: Int?, generation: UInt64,
        sourceLogDate: Date? = nil, bundleID: String? = nil
    ) {
        let defaultDevice = change.device
        let suitableFormat = change.format
        guard applySucceeded else {
            if let currentTrack { trackFormatCache.remove(currentTrack) }
            let fallback = DeviceFormatVerification.fallbackStateOnFailure(
                nominalRate: defaultDevice.nominalSampleRate,
                streamPhysicalFormat: coreAudioController.outputStreamPhysicalFormat(for: defaultDevice),
                currentOutputBitDepth: currentOutputBitDepth,
                previousSampleRate: previousSampleRate, previousBitDepth: previousBitDepth
            )
            RateSyncLog.switching.error("Device '\(defaultDevice.name, privacy: .public)' rejected format target=(\(suitableFormat.mSampleRate, privacy: .public) Hz, \(suitableFormat.mBitsPerChannel, privacy: .public) bit) nominal=(\(defaultDevice.nominalSampleRate ?? -1, privacy: .public) Hz)")
            if let fallbackRate = fallback.sampleRate {
                updateSampleRate(fallbackRate, bitDepth: fallback.bitDepth, runUserScript: false, preserveCandidate: true)
            } else {
                previousSampleRate = nil
                previousBitDepth = fallback.bitDepth
            }
            pendingCandidate = RateGateDecisionPolicy.CandidateTracking(rate: suitableFormat.mSampleRate, generation: generation, firstSeen: Date())
            return
        }

        let finalAppliedBitDepth = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            sourceReportedBitDepth: sourceBitDepth, targetBitDepth: suitableFormat.mBitsPerChannel,
            readBackBitDepth: coreAudioController.outputBitDepth(for: defaultDevice),
            currentOutputBitDepth: currentOutputBitDepth, previousBitDepth: previousBitDepth
        )
        updateSampleRate(suitableFormat.mSampleRate, bitDepth: finalAppliedBitDepth, runUserScript: true)
        cancelRetryTimer()
        if let sourceLogDate {
            recordAudioQueueLogConsumption(
                for: bundleID ?? currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) },
                logDate: sourceLogDate
            )
        }
        if let currentTrack {
            recordConfirmedMatch(
                track: currentTrack, deviceUID: defaultDevice.uid, sampleRate: suitableFormat.mSampleRate,
                bitDepth: finalAppliedBitDepth, sourceSampleRate: sourceRate, sourceBitDepth: sourceBitDepth, lock: true
            )
        }
    }

    func updateSampleRate(_ sampleRate: Float64, bitDepth: Int?, runUserScript: Bool = true, preserveCandidate: Bool = false) {
        previousSampleRate = sampleRate
        if !preserveCandidate { pendingCandidate = nil }
        previousBitDepth = bitDepth
        RateSyncWidgetConfiguration.saveAudioFormat(sampleRate: sampleRate, bitDepth: bitDepth)
        reloadWidgetTimeline(reason: "RateSync applied format")
        publishOutputFormat(sampleRate, bitDepth: bitDepth)
        if runUserScript { UserScriptRunner.run(sampleRate: sampleRate, bitDepth: bitDepth) }
    }
}

/// All CoreAudio access for a write uses the device and format selected before
/// pausing. Bookkeeping stays on processQueue after the result is validated.
struct DeviceFormatChange {
    let device: AudioDevice
    let format: AudioStreamBasicDescription
    let writesBitDepth: Bool

    func apply() -> Bool { write() && isApplied() }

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
        return DeviceFormatVerification.isSampleRateApplied(
            targetRate: format.mSampleRate, nominalRate: device.nominalSampleRate, rateSetOk: true
        )
    }
}
