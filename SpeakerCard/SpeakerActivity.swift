#if os(iOS)
    import ActivityKit
    import AppIntents
    import Foundation

    /// The speaker card on the Lock Screen and in the Dynamic Island. It stands in for the system's
    /// player when that can't control the speaker; see `SpeakerCard`.
    struct SpeakerActivityAttributes: ActivityAttributes {
        struct Song: Codable, Hashable {
            var title: String
            var subtitle: String
            var duration: Double
            /// Artwork in `SharedArtwork`, sharper than the thumbnail if the card can read it.
            var artworkID: String?
            /// Travels with the card, so it shows even where the shared Keychain can't be read.
            var thumbnail: Data?
        }

        struct ContentState: Codable, Hashable {
            var song: Song
            /// Shown once the current song should have ended. Nothing else can change the card while
            /// iOS has suspended the app.
            var next: Song?
            var isPlaying: Bool
            var elapsed: Double
            /// When `elapsed` was correct.
            var date: Date
            var canSkip = true
            /// The latest command didn't reach the server.
            var failed = false

            var endDate: Date? {
                guard isPlaying, song.duration > 0 else { return nil }
                return date.addingTimeInterval(max(0, song.duration - elapsed))
            }

            /// When the card should move on to the next song by itself.
            var staleDate: Date? {
                next == nil ? nil : endDate
            }

            func position(at now: Date) -> Double {
                let position = elapsed + (isPlaying ? max(0, now.timeIntervalSince(date)) : 0)
                return max(0, song.duration > 0 ? min(song.duration, position) : position)
            }

            /// What to draw. The system redraws a stale card once.
            func displayed(isStale: Bool) -> Self {
                guard isStale, let next, let endDate else { return self }
                var state = self
                state.song = next
                state.next = nil
                state.elapsed = 0
                state.date = endDate
                return state
            }

            /// What a command should lead to, shown before the speaker answers.
            func predicting(_ command: String, at now: Date = .now) -> Self {
                var state = displayed(isStale: staleDate.map { $0 <= now } ?? false)
                state.failed = false
                state.elapsed = state.position(at: now)
                state.date = now
                switch command {
                case "play": state.isPlaying = true
                case "pause": state.isPlaying = false
                case "next":
                    guard let next = state.next else { break }
                    state.song = next
                    state.next = nil
                    state.elapsed = 0
                default: state.elapsed = 0
                }
                return state
            }

            /// iOS limits a card's data to 4 KB, including its attributes, and refuses more.
            func fitting(_ limit: Int = 3600) -> Self {
                func size(_ state: Self) -> Int {
                    (try? JSONEncoder().encode(state).count) ?? .max
                }
                var state = self
                state.next?.thumbnail = nil
                if size(state) > limit {
                    state.next = nil
                }
                if size(state) > limit {
                    state.song.thumbnail = nil
                }
                return state
            }

            /// Whether this only reports the progress that `previous` already implies.
            func continues(_ previous: Self) -> Bool {
                var same = self
                same.elapsed = previous.elapsed
                same.date = previous.date
                return same == previous && abs(position(at: date) - previous.position(at: date)) < 1.5
            }
        }

        let playerID: String
        let speaker: String
    }

    /// The card's buttons. iOS runs this in the app, which it wakes if needed. Unlike the system
    /// player's extension, the app may use the local network.
    struct SpeakerCardIntent: LiveActivityIntent {
        static let title: LocalizedStringResource = "Control Speaker"
        static let isDiscoverable = false
        static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

        /// The app sets this when it launches. The widget extension has nothing to run.
        @MainActor static var handler: (@MainActor (String) async -> Void)?

        /// A `players/cmd` name: play, pause, next, or previous.
        @Parameter(title: "Command") var command: String

        init() {}

        init(_ command: String) {
            self.command = command
        }

        func perform() async throws -> some IntentResult {
            await Self.handler?(command)
            return .result()
        }
    }
#endif
