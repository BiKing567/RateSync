import CoreAudio
import CoreAudioTypes
import XCTest

final class AudioFormatSelectorTests: XCTestCase {
    func testUsesAvailableBitDepthAtSelectedSampleRate() {
        let selectedFormat = AudioFormatSelector.nearestFormat(
            sampleRate: 44_100,
            bitDepth: 24,
            supportedSampleRates: [44_100, 96_000],
            formats: [format(sampleRate: 44_100, bitDepth: 16), format(sampleRate: 96_000, bitDepth: 24)],
            preferSampleRateMultiples: false
        )

        XCTAssertEqual(selectedFormat?.mSampleRate, 44_100)
        XCTAssertEqual(selectedFormat?.mBitsPerChannel, 16)
    }

    func testPrefersHalfRateMultipleWhenEnabled() {
        let selectedFormat = AudioFormatSelector.nearestFormat(
            sampleRate: 88_200,
            bitDepth: 24,
            supportedSampleRates: [44_100, 48_000],
            formats: [format(sampleRate: 44_100, bitDepth: 24), format(sampleRate: 48_000, bitDepth: 24)],
            preferSampleRateMultiples: true
        )

        XCTAssertEqual(selectedFormat?.mSampleRate, 44_100)
        XCTAssertEqual(selectedFormat?.mBitsPerChannel, 24)
    }

    func testReturnsNilWhenNoDeviceFormatsExist() {
        let selectedFormat = AudioFormatSelector.nearestFormat(
            sampleRate: 44_100,
            bitDepth: 16,
            supportedSampleRates: [],
            formats: [],
            preferSampleRateMultiples: false
        )

        XCTAssertNil(selectedFormat)
    }

    func testSelectBestBitDepthPrefersSmallestAccommodatingDepth() {
        // Target is 24-bit:
        // Has exact match 24-bit -> picks 24
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [16, 24, 32], targetDepth: 24), 24)
        // Only 16-bit and 32-bit available -> picks 32 (lossless container) instead of truncating to 16
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [16, 32], targetDepth: 24), 32)

        // Target is 16-bit:
        // Has 16-bit -> picks 16
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [16, 24, 32], targetDepth: 16), 16)
        // Device only has 24/32 -> picks smallest accommodating (24)
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [24, 32], targetDepth: 16), 24)
    }

    func testSelectBestBitDepthPicksHighestWhenAllDepthsInsufficient() {
        // Target 24-bit, device only supports 16-bit -> picks highest available (16)
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [16], targetDepth: 24), 16)
        // Target 32-bit, device supports 16/24-bit -> picks highest available (24)
        XCTAssertEqual(AudioFormatSelector.selectBestBitDepth(from: [16, 24], targetDepth: 32), 24)
        // No formats available -> returns nil
        XCTAssertNil(AudioFormatSelector.selectBestBitDepth(from: [], targetDepth: 24))
    }

    func testNearestFormatSelects32BitWhenDeviceOnlyOffers16And32At48kHzFor24BitTrack() {
        let selectedFormat = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [44_100, 48_000, 96_000],
            formats: [
                format(sampleRate: 48_000, bitDepth: 16),
                format(sampleRate: 48_000, bitDepth: 32)
            ],
            preferSampleRateMultiples: false
        )

        XCTAssertEqual(selectedFormat?.mSampleRate, 48_000)
        XCTAssertEqual(selectedFormat?.mBitsPerChannel, 32, "24-bit track on 16/32-bit device must select 32-bit lossless container.")
    }

    func testExpandRangedFormatsExpandsContinuousSampleRateRangeAcrossSupportedRates() {
        var ranged = AudioStreamRangedDescription()
        ranged.mFormat = format(sampleRate: 44_100, bitDepth: 24)
        ranged.mSampleRateRange = AudioValueRange(mMinimum: 44_100, mMaximum: 96_000)

        let supportedRates: [Float64] = [44_100, 48_000, 88_200, 96_000, 192_000]
        let expanded = AudioFormatSelector.expandRangedFormats([ranged], supportedSampleRates: supportedRates)

        // Rates within 44.1 - 96 kHz must all be generated with 24-bit depth.
        let generatedRates = Set(expanded.map(\.mSampleRate))
        XCTAssertTrue(generatedRates.contains(44_100))
        XCTAssertTrue(generatedRates.contains(48_000))
        XCTAssertTrue(generatedRates.contains(88_200))
        XCTAssertTrue(generatedRates.contains(96_000))
        XCTAssertFalse(generatedRates.contains(192_000), "192 kHz exceeds the maximum range and must not be generated.")

        // AudioFormatSelector.nearestFormat requesting 48 kHz succeeds in selecting 48 kHz / 24 bit.
        let selected = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: supportedRates,
            formats: expanded,
            preferSampleRateMultiples: false
        )
        XCTAssertEqual(selected?.mSampleRate, 48_000)
        XCTAssertEqual(selected?.mBitsPerChannel, 24)
    }

    func testResolveAppliedBitDepthPreservesDeviceReadBackWhenBitDepthDetectionDisabled() {
        // Disabled: device physically at 32 bit, source reports 24 bit, target depth was 24 bit
        // Reported applied depth must remain 32 bit (the actual hardware state).
        let depthWhenDisabled = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: false,
            sourceReportedBitDepth: 24,
            targetBitDepth: 24,
            readBackBitDepth: 32,
            currentOutputBitDepth: 32,
            previousBitDepth: 32
        )
        XCTAssertEqual(depthWhenDisabled, 32)

        // Enabled: device physically set to 24 bit, reads back 24 bit
        let depthWhenEnabled = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: true,
            sourceReportedBitDepth: 24,
            targetBitDepth: 24,
            readBackBitDepth: 24,
            currentOutputBitDepth: 32,
            previousBitDepth: 32
        )
        XCTAssertEqual(depthWhenEnabled, 24)
    }

    func testNearestFormatFiltersOutNonLPCMFormats() {
        let ac3Format = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormat60958AC3,
            channels: 2
        )
        let lpcmFormat = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormatLinearPCM,
            channels: 2
        )

        let selected = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [48_000],
            formats: [ac3Format, lpcmFormat],
            preferSampleRateMultiples: false
        )
        XCTAssertEqual(selected, lpcmFormat)

        let onlyNonLPCM = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [48_000],
            formats: [ac3Format],
            preferSampleRateMultiples: false
        )
        XCTAssertNil(onlyNonLPCM, "Non-LPCM formats must never be selected.")
    }

    func testExpandRangedFormatsSkipsNonLPCMDescriptors() {
        var ac3Ranged = AudioStreamRangedDescription()
        ac3Ranged.mFormat = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormat60958AC3,
            channels: 2
        )
        ac3Ranged.mSampleRateRange = AudioValueRange(mMinimum: 44_100, mMaximum: 96_000)

        var lpcmRanged = AudioStreamRangedDescription()
        lpcmRanged.mFormat = format(
            sampleRate: 44_100,
            bitDepth: 24,
            formatID: kAudioFormatLinearPCM,
            channels: 2
        )
        lpcmRanged.mSampleRateRange = AudioValueRange(mMinimum: 44_100, mMaximum: 96_000)

        let expanded = AudioFormatSelector.expandRangedFormats(
            [ac3Ranged, lpcmRanged],
            supportedSampleRates: [44_100, 48_000, 96_000]
        )

        XCTAssertEqual(expanded.count, 3)
        XCTAssertTrue(expanded.allSatisfy { $0.mFormatID == kAudioFormatLinearPCM })
    }

    func testNearestFormatHonorsPreferredChannelsAndFallsBackToStereo() {
        let eightChannel = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormatLinearPCM,
            channels: 8
        )
        let stereo = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormatLinearPCM,
            channels: 2
        )

        // Default nil preferredChannels prefers 2ch stereo when multiple channel layouts exist
        let defaultSelected = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [48_000],
            formats: [eightChannel, stereo],
            preferSampleRateMultiples: false
        )
        XCTAssertEqual(defaultSelected, stereo)

        // Explicit preferredChannels selects matching layout when available
        let explicitEight = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [48_000],
            formats: [eightChannel, stereo],
            preferSampleRateMultiples: false,
            preferredChannels: 8
        )
        XCTAssertEqual(explicitEight, eightChannel)

        // Unavailable preferredChannels falls back to 2ch stereo
        let unavailableSix = AudioFormatSelector.nearestFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            supportedSampleRates: [48_000],
            formats: [eightChannel, stereo],
            preferSampleRateMultiples: false,
            preferredChannels: 6
        )
        XCTAssertEqual(unavailableSix, stereo)
    }

    func testAudioStreamBasicDescriptionEquatableComparesAllRelevantFields() {
        let base = format(
            sampleRate: 48_000,
            bitDepth: 24,
            formatID: kAudioFormatLinearPCM,
            formatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            channels: 2,
            bytesPerPacket: 6,
            framesPerPacket: 1,
            bytesPerFrame: 6
        )
        XCTAssertEqual(base, base)

        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormat60958AC3,
            formatFlags: base.mFormatFlags, channels: 2, bytesPerPacket: 6, framesPerPacket: 1, bytesPerFrame: 6
        ))
        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormatLinearPCM,
            formatFlags: kAudioFormatFlagIsFloat, channels: 2, bytesPerPacket: 6, framesPerPacket: 1, bytesPerFrame: 6
        ))
        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormatLinearPCM,
            formatFlags: base.mFormatFlags, channels: 8, bytesPerPacket: 6, framesPerPacket: 1, bytesPerFrame: 6
        ))
        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormatLinearPCM,
            formatFlags: base.mFormatFlags, channels: 2, bytesPerPacket: 8, framesPerPacket: 1, bytesPerFrame: 6
        ))
        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormatLinearPCM,
            formatFlags: base.mFormatFlags, channels: 2, bytesPerPacket: 6, framesPerPacket: 2, bytesPerFrame: 6
        ))
        XCTAssertNotEqual(base, format(
            sampleRate: 48_000, bitDepth: 24, formatID: kAudioFormatLinearPCM,
            formatFlags: base.mFormatFlags, channels: 2, bytesPerPacket: 6, framesPerPacket: 1, bytesPerFrame: 8
        ))
    }

    private func format(
        sampleRate: Float64,
        bitDepth: UInt32,
        formatID: AudioFormatID = 0,
        formatFlags: AudioFormatFlags = 0,
        channels: UInt32 = 0,
        bytesPerPacket: UInt32 = 0,
        framesPerPacket: UInt32 = 0,
        bytesPerFrame: UInt32 = 0
    ) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        format.mSampleRate = sampleRate
        format.mBitsPerChannel = bitDepth
        format.mFormatID = formatID
        format.mFormatFlags = formatFlags
        format.mChannelsPerFrame = channels
        format.mBytesPerPacket = bytesPerPacket
        format.mFramesPerPacket = framesPerPacket
        format.mBytesPerFrame = bytesPerFrame
        return format
    }
}
