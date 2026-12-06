import Foundation
import AppKit
import SwiftUI
import WidgetKit

private struct RateSyncWidgetMetrics {
    static let signalBarWidth: CGFloat = 12
    static let signalBarHeight: CGFloat = 3
    static let signalBarRadius: CGFloat = 1.5
    static let metadataBottomPadding: CGFloat = 16
    static let mediumSectionSpacing: CGFloat = 8
    static let mediumDividerHeight: CGFloat = 1
    static let mediumDividerOpacity: CGFloat = 0.48
    static let widgetSurface = Color.primary.opacity(0.045)
    static let accentGlow = Color.accentColor.opacity(0.16)
    static let sampleRateMinimumScaleFactor: CGFloat = 0.68
    static let bitDepthMinimumScaleFactor: CGFloat = 0.8

    static let small = RateSyncWidgetMetrics(
        artworkSize: 52, artworkCornerRadius: 10, metadataSpacing: 10, readoutSpacing: 4,
        titleLineLimit: 1, titleSize: 20, artistSize: 14, sampleRateSize: 36, bitDepthSize: 17
    )
    static let medium = RateSyncWidgetMetrics(
        artworkSize: 128, artworkCornerRadius: 22, metadataSpacing: 14, readoutSpacing: 2,
        titleLineLimit: 2, titleSize: 24, artistSize: 16, sampleRateSize: 27, bitDepthSize: 14
    )

    let artworkSize: CGFloat
    let artworkCornerRadius: CGFloat
    let metadataSpacing: CGFloat
    let titleArtistSpacing: CGFloat = 2
    let readoutSpacing: CGFloat
    let titleLineLimit: Int
    let titleFont: Font
    let artistFont: Font
    let sampleRateFont: Font
    let bitDepthFont: Font

    private init(
        artworkSize: CGFloat, artworkCornerRadius: CGFloat, metadataSpacing: CGFloat,
        readoutSpacing: CGFloat, titleLineLimit: Int,
        titleSize: CGFloat, artistSize: CGFloat, sampleRateSize: CGFloat, bitDepthSize: CGFloat
    ) {
        self.artworkSize = artworkSize
        self.artworkCornerRadius = artworkCornerRadius
        self.metadataSpacing = metadataSpacing
        self.readoutSpacing = readoutSpacing
        self.titleLineLimit = titleLineLimit
        self.titleFont = .system(size: titleSize, weight: .semibold, design: .rounded)
        self.artistFont = .system(size: artistSize, weight: .medium, design: .rounded)
        self.sampleRateFont = .system(size: sampleRateSize, weight: .semibold, design: .rounded)
        self.bitDepthFont = .system(size: bitDepthSize, weight: .medium, design: .rounded)
    }
}

struct RateSyncWidgetEntry: TimelineEntry {
    let date: Date
    let audioFormat: SharedAudioFormat?
    let nowPlayingTrack: SharedNowPlayingTrack?
}

struct RateSyncWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> RateSyncWidgetEntry {
        RateSyncWidgetEntry(
            date: Date(),
            audioFormat: SharedAudioFormat(sampleRate: 96_000, bitDepth: 24, updatedAt: Date()),
            nowPlayingTrack: SharedNowPlayingTrack(title: "Song Title", artist: "Artist Name", artworkDataBase64: nil, updatedAt: Date())
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (RateSyncWidgetEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RateSyncWidgetEntry>) -> Void) {
        let entry = currentEntry()
        completion(Timeline(entries: [entry], policy: .after(RateSyncWidgetConfiguration.nextRefreshDate(after: entry.date))))
    }

    private func currentEntry() -> RateSyncWidgetEntry {
        RateSyncWidgetEntry(
            date: Date(),
            audioFormat: RateSyncWidgetConfiguration.widgetAudioFormat(persisted: RateSyncWidgetConfiguration.loadAudioFormat()),
            nowPlayingTrack: RateSyncWidgetConfiguration.loadNowPlayingTrack()
        )
    }
}

private struct AlbumArtworkView: View {
    let track: SharedNowPlayingTrack?
    let metrics: RateSyncWidgetMetrics

    var body: some View {
        artwork
            .frame(width: metrics.artworkSize, height: metrics.artworkSize)
            .clipShape(RoundedRectangle(cornerRadius: metrics.artworkCornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: metrics.artworkCornerRadius)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var artwork: some View {
        if let image = decodedArtwork {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.original)
                .widgetAccentedRenderingMode(.fullColor)
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color.accentColor.opacity(0.9), Color.accentColor.opacity(0.38)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "music.note")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
            }
        }
    }

    private var decodedArtwork: NSImage? {
        let resolvedData = track?.artworkData.flatMap { $0.count <= RateSyncWidgetConfiguration.maxArtworkDataBytes ? $0 : nil }
            ?? RateSyncWidgetConfiguration.sanitizedArtworkData(track?.artworkDataBase64)
        guard let data = resolvedData,
              let image = NSImage(data: data),
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else { return nil }
        return image
    }
}

private struct TrackMetadataTextView: View {
    let track: SharedNowPlayingTrack?
    let metrics: RateSyncWidgetMetrics

    private var title: String {
        track?.titleText ?? NSLocalizedString("Not Playing", comment: "Widget placeholder when no track is playing")
    }

    private var artist: String {
        track?.artistText ?? NSLocalizedString("No Artist", comment: "Widget placeholder when artist is unavailable")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.titleArtistSpacing) {
            Text(title)
                .font(metrics.titleFont)
                .foregroundStyle(.primary)
                .lineLimit(metrics.titleLineLimit)
                .truncationMode(.tail)
                .minimumScaleFactor(0.72)
                .fixedSize(horizontal: false, vertical: metrics.titleLineLimit > 1)

            Text(artist)
                .font(metrics.artistFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.78)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(artist)")
    }
}

private struct AudioFormatReadoutView: View {
    let audioFormat: SharedAudioFormat?
    let metrics: RateSyncWidgetMetrics

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.readoutSpacing) {
            Text(audioFormat?.sampleRateText ?? "— kHz")
                .font(metrics.sampleRateFont)
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(RateSyncWidgetMetrics.sampleRateMinimumScaleFactor)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .center, spacing: metrics.readoutSpacing) {
                RoundedRectangle(cornerRadius: RateSyncWidgetMetrics.signalBarRadius)
                    .fill(Color.accentColor)
                    .frame(width: RateSyncWidgetMetrics.signalBarWidth, height: RateSyncWidgetMetrics.signalBarHeight)
                    .accessibilityHidden(true)

                Text(audioFormat?.bitDepthText ?? "— bit")
                    .font(metrics.bitDepthFont)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(RateSyncWidgetMetrics.bitDepthMinimumScaleFactor)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RateSyncWidgetView: View {
    let entry: RateSyncWidgetEntry
    @Environment(\.widgetFamily) private var widgetFamily

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .containerBackground(for: .widget) {
                ZStack(alignment: .topTrailing) {
                    RateSyncWidgetMetrics.widgetSurface
                    RadialGradient(
                        colors: [RateSyncWidgetMetrics.accentGlow, .clear],
                        center: .topTrailing,
                        startRadius: 0,
                        endRadius: 120
                    )
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if widgetFamily == .systemMedium {
            let metrics = RateSyncWidgetMetrics.medium
            HStack(alignment: .center, spacing: metrics.metadataSpacing) {
                AlbumArtworkView(track: entry.nowPlayingTrack, metrics: metrics)

                VStack(alignment: .leading, spacing: 0) {
                    TrackMetadataTextView(track: entry.nowPlayingTrack, metrics: metrics)

                    Spacer(minLength: RateSyncWidgetMetrics.mediumSectionSpacing)
                    Rectangle()
                        .fill(Color.primary.opacity(RateSyncWidgetMetrics.mediumDividerOpacity))
                        .frame(height: RateSyncWidgetMetrics.mediumDividerHeight)
                        .widgetAccentable(false)
                        .accessibilityHidden(true)
                    Spacer(minLength: RateSyncWidgetMetrics.mediumSectionSpacing)

                    AudioFormatReadoutView(audioFormat: entry.audioFormat, metrics: metrics)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        } else {
            let metrics = RateSyncWidgetMetrics.small
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: metrics.metadataSpacing) {
                    AlbumArtworkView(track: entry.nowPlayingTrack, metrics: metrics)
                    TrackMetadataTextView(track: entry.nowPlayingTrack, metrics: metrics)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .padding(.bottom, RateSyncWidgetMetrics.metadataBottomPadding)

                AudioFormatReadoutView(audioFormat: entry.audioFormat, metrics: metrics)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@main
struct RateSyncWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: RateSyncWidgetConfiguration.widgetKind, provider: RateSyncWidgetProvider()) { entry in
            RateSyncWidgetView(entry: entry)
        }
        .configurationDisplayName(LocalizedStringResource("widget.configurationDisplayName", bundle: .main))
        .description(LocalizedStringResource("widget.configurationDescription", bundle: .main))
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
