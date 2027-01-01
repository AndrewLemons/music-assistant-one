#if os(iOS)
    import ActivityKit
    import Foundation
    import MusicAssistantCore
    import UIKit

    /// Where the card appears. Tests replace it.
    @MainActor protocol SpeakerCardPresenter {
        typealias State = SpeakerActivityAttributes.ContentState
        var current: (attributes: SpeakerActivityAttributes, state: State)? { get }
        func start(_ attributes: SpeakerActivityAttributes, state: State) -> Bool
        func update(_ state: State) async
        func end() async
    }

    struct LiveActivityPresenter: SpeakerCardPresenter {
        private nonisolated static var activity: Activity<SpeakerActivityAttributes>? {
            Activity<SpeakerActivityAttributes>.activities.first { [.active, .stale].contains($0.activityState) }
        }

        var current: (attributes: SpeakerActivityAttributes, state: State)? {
            Self.activity.map { ($0.attributes, $0.content.state) }
        }

        func start(_ attributes: SpeakerActivityAttributes, state: State) -> Bool {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
            do {
                _ = try Activity.request(
                    attributes: attributes,
                    content: .init(state: state, staleDate: state.staleDate)
                )
                return true
            } catch {
                PlaybackDiagnostics.log("speaker card failed: \(error)")
                return false
            }
        }

        func update(_ state: State) async {
            await Self.publish(state)
        }

        private nonisolated static func publish(_ state: State) async {
            await activity?.update(.init(state: state, staleDate: state.staleDate))
        }

        func end() async {
            for activity in Activity<SpeakerActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Controls a speaker from the Lock Screen when the system's player can't: on iOS 26, which has
    /// none for speakers, and where iOS keeps that player's extension off the home network.
    ///
    /// A button runs in this app, which may have been suspended or not running at all. Its commands
    /// therefore go over HTTP and need nothing but the saved server.
    @MainActor
    final class SpeakerCard {
        static let shared = SpeakerCard()

        typealias State = SpeakerActivityAttributes.ContentState
        typealias Song = SpeakerActivityAttributes.Song

        /// Runs a command in the connected app. Returns false if it isn't connected.
        var runInApp: ((RemoteCommand) -> Bool)?

        private let presenter: any SpeakerCardPresenter
        private let send: (String, [String: JSONValue]) async throws -> JSONValue
        private let prepareArtwork: (MediaItem) async -> String?
        private let report: (RemoteControlReport.Outcome) -> Void
        private let refreshDelays: [Double]
        /// Updates in order; an older one must not finish last.
        private var publishing: Task<Void, Never>?
        private var latest: State?
        private var refreshing: Task<Void, Never>?
        private var loadingUntil = Date.distantPast

        init(
            presenter: any SpeakerCardPresenter = LiveActivityPresenter(),
            send: @escaping (String, [String: JSONValue]) async throws -> JSONValue = SpeakerCard.send,
            prepareArtwork: @escaping (MediaItem) async -> String? = SpeakerCard.prepareArtwork,
            report: @escaping (RemoteControlReport.Outcome) -> Void = { RemoteControlReport(outcome: $0).save() },
            refreshDelays: [Double] = [0.4, 1, 2, 3, 4]
        ) {
            self.presenter = presenter
            self.send = send
            self.prepareArtwork = prepareArtwork
            self.report = report
            self.refreshDelays = refreshDelays
        }

        var isShowing: Bool {
            presenter.current != nil
        }

        /// Starts the card. iOS allows this only while the app is on screen.
        func show(player: Player, state: State) -> Bool {
            if presenter.current?.attributes.playerID == player.id {
                update(state)
                return true
            }
            guard presenter.current == nil else { return false }
            latest = state
            return presenter.start(.init(playerID: player.id, speaker: player.name), state: state)
        }

        func update(_ state: State) {
            guard latest.map({ state.continues($0) }) != true else { return }
            latest = state
            publishing = Task { [publishing, presenter] in
                await publishing?.value
                await presenter.update(state)
            }
        }

        func end() {
            refreshing?.cancel(); refreshing = nil
            latest = nil
            publishing = Task { [publishing, presenter] in
                await publishing?.value
                await presenter.end()
            }
        }

        /// A button on the card.
        func perform(_ command: String) async {
            guard let card = presenter.current else { return }
            if runInApp?(RemoteCommand(action: .playback(command), playerID: card.attributes.playerID)) == true {
                report(.app)
                return
            }
            let background = UIApplication.shared.beginBackgroundTask(withName: "Speaker card")
            refreshing?.cancel()
            let previous = latest ?? card.state
            let skips = ["next", "previous"].contains(command)
            loadingUntil = skips && previous.isPlaying ? .now + 8 : .distantPast
            update(previous.predicting(command))
            do {
                _ = try await send("players/cmd/\(command)", ["player_id": .string(card.attributes.playerID)])
                report(.card)
            } catch {
                report((error as? MAError)?.isSignInRequired == true ? .signedOut : .cardFailed)
                var state = previous
                state.failed = true
                update(state)
                UIApplication.shared.endBackgroundTask(background)
                return
            }
            // Speakers take a moment to load the next song.
            let refreshing = Task { [weak self, refreshDelays] in
                for delay in refreshDelays {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { break }
                    try? await self?.refresh(playerID: card.attributes.playerID)
                }
                UIApplication.shared.endBackgroundTask(background)
            }
            self.refreshing = refreshing
        }

        private func refresh(playerID: String) async throws {
            let result = try await send("player_queues/get_active_queue", ["player_id": .string(playerID)])
            try Task.checkCancellation()
            guard result["queue_id"].string != nil else { return }
            var queue = PlayerQueue(result)
            guard let item = queue.current, queue.raw["ended"].bool != true else {
                if Date.now > loadingUntil {
                    end()
                }
                return
            }
            // Speakers report a pause while they load the next song, which isn't one.
            if !queue.isPlaying, Date.now < loadingUntil {
                queue = PlayerQueue(result.merging(["state": .string("playing")]))
            }
            let nextItem = PlayerQueue(.object(["current_item": result["next_item"]]))
            let next = nextItem.current.map { Self.song($0, duration: nextItem.duration, artworkID: nil) }
            // Shows the song first; its artwork can take a moment.
            var state = Self.state(queue, item: item, next: next, canSkip: latest?.canSkip ?? true)
            if state.song.title == latest?.song.title {
                state.song.artworkID = latest?.song.artworkID
                state.next?.artworkID = latest?.next?.artworkID
            }
            update(state)
            state.song.artworkID = await prepareArtwork(item)
            if let item = nextItem.current {
                state.next?.artworkID = await prepareArtwork(item)
            }
            try Task.checkCancellation()
            update(state)
        }

        static func state(_ queue: PlayerQueue, item: MediaItem, next: Song?, canSkip: Bool, artworkID: String? = nil)
            -> State
        {
            let now = Date.now
            return State(
                song: song(item, duration: queue.duration, artworkID: artworkID), next: next,
                isPlaying: queue.isPlaying, elapsed: queue.elapsed(at: now), date: now, canSkip: canSkip
            )
        }

        /// iOS limits a card's state to 4 KB.
        static func song(_ item: MediaItem, duration: Double, artworkID: String?) -> Song {
            Song(
                title: String(item.name.prefix(120)), subtitle: String(item.subtitle.prefix(120)),
                duration: duration.isFinite ? max(0, duration) : 0,
                artworkID: artworkID.flatMap { $0.utf8.count <= 1000 ? $0 : nil }
            )
        }

        private static let client = CommandClient()

        private static func send(_ name: String, args: [String: JSONValue]) async throws -> JSONValue {
            guard let saved = SavedServer.load(), let token = try CredentialStore.token(for: saved.address)
            else { throw MAError.signInRequired }
            return try await client.command(
                name, args: args, addresses: saved.addresses, token: token, serverID: saved.account?.serverID
            )
        }

        /// Shares a song's artwork with the card. Returns its identifier once it is there.
        private static func prepareArtwork(_ item: MediaItem) async -> String? {
            guard let server = SavedServer.load()?.address,
                  let id = item.artworkURL(server: server, pixels: SharedArtwork.idPixels)?.absoluteString
            else { return nil }
            if SharedArtwork.load(id: id) != nil {
                return id
            }
            guard let url = item.artworkURL(server: server, pixels: SharedArtwork.pixels),
                  let image = await ArtworkLoader.shared.image(url, pixels: SharedArtwork.pixels),
                  await SharedArtwork.save(image, id: id) else { return nil }
            return id
        }
    }

    extension SharedArtwork {
        static func save(_ image: CGImage, id: String) async -> Bool {
            await Task.detached {
                UIImage(cgImage: image).jpegData(compressionQuality: 0.8).map { save($0, id: id) } ?? false
            }.value
        }
    }
#endif
