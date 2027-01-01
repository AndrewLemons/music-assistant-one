import ActivityKit
import AppIntents
import ImageIO
import SwiftUI
import WidgetKit

@main
struct SpeakerCardBundle: WidgetBundle {
    var body: some Widget {
        SpeakerCardWidget()
    }
}

/// Follows the layout of the system's own player, so switching between them goes unnoticed.
struct SpeakerCardWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SpeakerActivityAttributes.self) { context in
            SpeakerCardView(
                speaker: context.attributes.speaker,
                state: context.state.displayed(isStale: context.isStale)
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            // Like the system's player: white on glass that shows the wallpaper.
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .activityBackgroundTint(.black.opacity(0.3))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state.displayed(isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    SpeakerCardView(speaker: context.attributes.speaker, state: state)
                }
            } compactLeading: {
                CardArtwork(song: state.song, size: 24)
            } compactTrailing: {
                PlayingSymbol(isPlaying: state.isPlaying)
            } minimal: {
                CardArtwork(song: state.song, size: 24)
            }
        }
    }
}

private struct SpeakerCardView: View {
    /// iOS hides a card's contents while the phone is locked, if Live Activities aren't allowed
    /// then (Settings > Face ID & Passcode). The song stays hidden; the controls needn't be.
    @Environment(\.redactionReasons) private var redactionReasons
    let speaker: String
    let state: SpeakerActivityAttributes.ContentState

    var body: some View {
        VStack(spacing: 6) {
            if redactionReasons.isEmpty {
                song
            } else {
                hiddenSong
            }
            HStack(spacing: 44) {
                button("previous", "Previous Track", "backward.fill").disabled(!state.canSkip)
                button(
                    state.isPlaying ? "pause" : "play", state.isPlaying ? "Pause" : "Play",
                    state.isPlaying ? "pause.fill" : "play.fill", font: .title
                )
                .contentTransition(.symbolEffect(.replace))
                button("next", "Next Track", "forward.fill").disabled(!state.canSkip)
            }
            .unredacted()
        }
    }

    private var hiddenSong: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(.quaternary, in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Music Assistant One").font(.subheadline.weight(.semibold))
                Text("Unlock to see what’s playing").font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .unredacted()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var song: some View {
        HStack(spacing: 12) {
            CardArtwork(song: state.song, size: 48)
            VStack(alignment: .leading, spacing: 1) {
                Label(speaker, systemImage: "hifispeaker.fill")
                    .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    .labelIconToTitleSpacing(4)
                Text(state.song.title).font(.subheadline.weight(.semibold))
                Text(state.failed ? "Couldn’t reach your server" : state.song.subtitle)
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            PlayingSymbol(isPlaying: state.isPlaying)
        }
        .accessibilityElement(children: .combine)
        if state.song.duration > 0 {
            CardProgress(state: state)
        }
    }

    private func button(_ command: String, _ label: LocalizedStringKey, _ symbol: String, font: Font = .title2)
        -> some View
    {
        Button(intent: SpeakerCardIntent(command)) {
            Image(systemName: symbol).font(font).frame(width: 52, height: 36).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct CardProgress: View {
    let state: SpeakerActivityAttributes.ContentState

    var body: some View {
        // The system advances these by itself, without the app.
        let start = state.date.addingTimeInterval(-state.elapsed)
        let range = start ... start.addingTimeInterval(state.song.duration)
        let paused = state.isPlaying ? nil : state.date
        HStack(spacing: 8) {
            Text(timerInterval: range, pauseTime: paused, countsDown: false, showsHours: state.song.duration >= 3600)
                .frame(width: width, alignment: .leading)
            Group {
                if state.isPlaying {
                    ProgressView(timerInterval: range, countsDown: false) {} currentValueLabel: {}
                } else {
                    ProgressView(value: state.position(at: state.date), total: state.song.duration)
                }
            }
            .progressViewStyle(.linear).tint(.white)
            Text(
                "-\(Text(timerInterval: range, pauseTime: paused, countsDown: true, showsHours: state.song.duration >= 3600))"
            )
            .multilineTextAlignment(.trailing)
            .frame(width: width, alignment: .trailing)
        }
        .font(.caption2.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
    }

    private var width: CGFloat {
        state.song.duration >= 3600 ? 46 : 34
    }
}

private struct PlayingSymbol: View {
    let isPlaying: Bool

    var body: some View {
        Image(systemName: isPlaying ? "waveform" : "pause.fill")
            .foregroundStyle(.secondary)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityLabel(isPlaying ? "Playing" : "Paused")
    }
}

private struct CardArtwork: View {
    let song: SpeakerActivityAttributes.Song
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                // Tells artwork that never arrived from artwork the card couldn't read.
                Image(systemName: song.thumbnail == nil ? "music.note" : "photo")
                    .font(.system(size: size * 0.45)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size / 6))
        .accessibilityHidden(true)
    }

    /// Only what the card's own data holds. Anything slow or unavailable here, such as the
    /// Keychain, could keep iOS from drawing the card.
    private var image: UIImage? {
        song.thumbnail.flatMap(decode)
    }

    /// iOS doesn't draw an image in a Live Activity that is larger than its place there, in points
    /// or pixels, even if `resizable` would shrink it. The simulator does.
    private func decode(_ data: Data) -> UIImage? {
        let scale: CGFloat = 2
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: size * scale,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }
}
