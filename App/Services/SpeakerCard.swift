#if os(iOS)
    import ActivityKit
    import CryptoKit
    import Foundation
    import ImageIO
    import MusicAssistantCore
    import UIKit
    import UniformTypeIdentifiers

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

        struct Artwork: Sendable {
            let id: String
            let thumbnail: Data
        }

        /// Runs a command in the connected app. Returns false if it isn't connected.
        var runInApp: ((RemoteCommand) -> Bool)?

        private let presenter: any SpeakerCardPresenter
        private let send: (String, [String: JSONValue]) async throws -> JSONValue
        private let prepareArtwork: (MediaItem) async -> Artwork?
        private let report: (RemoteControlReport.Outcome) -> Void
        private let refreshDelays: [Double]
        /// Updates in order; an older one must not finish last.
        private var publishing: Task<Void, Never>?
        private var latest: State?
        /// For the current song and its neighbors, ready for the next skip.
        private var thumbnails: [String: Data] = [:]
        private var refreshing: Task<Void, Never>?
        private var loadingUntil = Date.distantPast

        init(
            presenter: any SpeakerCardPresenter = LiveActivityPresenter(),
            send: @escaping (String, [String: JSONValue]) async throws -> JSONValue = SpeakerCard.send,
            prepareArtwork: @escaping (MediaItem) async -> Artwork? = SpeakerCard.prepareArtwork,
            report: @escaping (RemoteControlReport.Outcome) -> Void = { RemoteControlReport(outcome: $0).save() },
            refreshDelays: [Double] = [0.4, 1, 2, 3, 4]
        ) {
            self.presenter = presenter
            self.send = send
            self.prepareArtwork = prepareArtwork
            self.report = report
            self.refreshDelays = refreshDelays
        }

        /// Whether the person allows Live Activities from this app.
        static var isAllowed: Bool {
            ActivityAuthorizationInfo().areActivitiesEnabled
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
            let state = complete(state)
            latest = state
            return presenter.start(.init(playerID: player.id, speaker: String(player.name.prefix(60))), state: state)
        }

        func hasThumbnail(_ id: String) -> Bool {
            thumbnails[Self.key(id)] != nil
        }

        /// The size of the artwork the card holds now, or nil without any.
        var artworkBytes: Int? {
            presenter.current?.state.song.thumbnail?.count
        }

        /// Artwork addresses can be long, and the card's data has little room.
        private static func key(_ id: String) -> String {
            guard id.utf8.count > 16 else { return id }
            return SHA256.hash(data: Data(id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }

        /// Encodes artwork for the card. Call `update` to show it.
        func addThumbnail(of image: CGImage, id: String) async {
            guard !hasThumbnail(id) else { return }
            let data = await Task.detached { Self.thumbnail(image) }.value
            addThumbnail(data, id: id)
        }

        private func addThumbnail(_ data: Data?, id: String) {
            if thumbnails.count >= 12 {
                thumbnails = thumbnails.filter { [latest?.song.artworkID, latest?.next?.artworkID].contains($0.key) }
            }
            thumbnails[Self.key(id)] = data
        }

        private func complete(_ state: State) -> State {
            var state = state
            state.song.artworkID = state.song.artworkID.map(Self.key)
            if var next = state.next {
                next.artworkID = next.artworkID.map(Self.key)
                state.next = next
            }
            state.song.thumbnail = state.song.artworkID.flatMap { thumbnails[$0] }
            return state.fitting()
        }

        func update(_ state: State) {
            let state = complete(state)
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
            state.song.artworkID = await artworkID(item)
            if let item = nextItem.current {
                state.next?.artworkID = await artworkID(item)
            }
            try Task.checkCancellation()
            update(state)
        }

        private func artworkID(_ item: MediaItem) async -> String? {
            guard let artwork = await prepareArtwork(item) else { return nil }
            addThumbnail(artwork.thumbnail, id: artwork.id)
            return artwork.id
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
                title: String(item.name.prefix(80)), subtitle: String(item.subtitle.prefix(80)),
                duration: duration.isFinite ? max(0, duration) : 0,
                artworkID: artworkID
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

        private static func prepareArtwork(_ item: MediaItem) async -> Artwork? {
            guard let server = SavedServer.load()?.address,
                  let id = item.artworkURL(server: server, pixels: SharedArtwork.idPixels)?.absoluteString,
                  let url = item.artworkURL(server: server, pixels: SharedArtwork.pixels),
                  let image = await ArtworkLoader.shared.image(url, pixels: SharedArtwork.pixels),
                  let thumbnail = await Task.detached(operation: { thumbnail(image) }).value
            else { return nil }
            if SharedArtwork.load(id: id) == nil {
                _ = await SharedArtwork.save(image, id: id)
            }
            return Artwork(id: id, thumbnail: thumbnail)
        }

        /// The sharpest small copy that fits in the card's data. JPEG, which any process can read.
        nonisolated static func thumbnail(_ image: CGImage, limit: Int = 2000) -> Data? {
            for pixels in [96, 80, 64, 48, 32] {
                guard let small = resized(image, pixels: pixels) else { continue }
                for quality in [0.7, 0.5, 0.35, 0.25] {
                    if let data = encoded(small, quality: quality), data.count <= limit {
                        return data
                    }
                }
            }
            return nil
        }

        /// A square from the middle, as the card shows it.
        private nonisolated static func resized(_ image: CGImage, pixels: Int) -> CGImage? {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), image.width > 0, image.height > 0,
                  let context = CGContext(
                      data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return nil }
            let scale = CGFloat(pixels) / CGFloat(min(image.width, image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(
                x: (CGFloat(pixels) - size.width) / 2, y: (CGFloat(pixels) - size.height) / 2,
                width: size.width, height: size.height
            ))
            return context.makeImage()
        }

        private nonisolated static func encoded(_ image: CGImage, quality: Double) -> Data? {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(
                destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
            )
            return CGImageDestinationFinalize(destination) ? data as Data : nil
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
