import Foundation

struct PlayerProfile: Equatable, Identifiable {
    enum FormatDetection: Equatable {
        case mediaRemoteThenLogs
        case audioQueueLogs
        case cogHTTP
    }

    let bundleIdentifier: String
    let localizationKey: String
    let processName: String
    let formatDetection: FormatDetection
    let fallbackSampleRate: Double?

    var id: String { bundleIdentifier }

    static let appleMusic = PlayerProfile(
        bundleIdentifier: "com.apple.Music",
        localizationKey: "Apple Music",
        processName: "Music",
        formatDetection: .mediaRemoteThenLogs,
        fallbackSampleRate: nil
    )
    static let spotify = PlayerProfile(
        bundleIdentifier: "com.spotify.client",
        localizationKey: "Spotify",
        processName: "Spotify",
        formatDetection: .mediaRemoteThenLogs,
        fallbackSampleRate: 44_100
    )
    static let neteaseMusic = PlayerProfile(
        bundleIdentifier: "com.netease.163music",
        localizationKey: "NetEase Music",
        processName: "NeteaseMusic",
        formatDetection: .audioQueueLogs,
        fallbackSampleRate: nil
    )
    static let qqMusic = PlayerProfile(
        bundleIdentifier: "com.tencent.QQMusicMac",
        localizationKey: "QQ Music",
        processName: "QQMusic",
        formatDetection: .audioQueueLogs,
        fallbackSampleRate: nil
    )
    static let cog = PlayerProfile(
        bundleIdentifier: "org.cogx.cog",
        localizationKey: "Cog",
        processName: "Cog",
        formatDetection: .cogHTTP,
        fallbackSampleRate: nil
    )

    static let monitoringSources = [appleMusic, spotify, neteaseMusic, qqMusic, cog]
    static let registeredBundleIdentifiers: Set<String> = Set(monitoringSources.map(\.bundleIdentifier))

    static func profile(for bundleIdentifier: String?) -> PlayerProfile? {
        monitoringSources.first { $0.bundleIdentifier == bundleIdentifier }
    }

    static func bundleIdentifier(forProcessName processName: String) -> String? {
        monitoringSources.first { $0.processName == processName }?.bundleIdentifier
    }
}
