//
//  AudioStreamBasicDescription+Equatable.swift
//  RateSync
//
//  Created by Vincent Neo on 2/1/23.
//

import CoreAudioTypes

extension AudioStreamBasicDescription: @retroactive Equatable {
    public static func == (lhs: AudioStreamBasicDescription, rhs: AudioStreamBasicDescription) -> Bool {
        lhs.mSampleRate == rhs.mSampleRate
            && lhs.mBitsPerChannel == rhs.mBitsPerChannel
            && lhs.mFormatID == rhs.mFormatID
            && lhs.mFormatFlags == rhs.mFormatFlags
            && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame
            && lhs.mBytesPerPacket == rhs.mBytesPerPacket
            && lhs.mFramesPerPacket == rhs.mFramesPerPacket
            && lhs.mBytesPerFrame == rhs.mBytesPerFrame
    }
}
