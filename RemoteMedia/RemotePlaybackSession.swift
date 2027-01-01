import Foundation
import ImageIO
import MusicAssistantCore
import Network
import NowPlaying
import Observation
import OSLog
import UniformTypeIdentifiers

/// Field trace for the extension process, which has no reachable unified log on a device.
/// It writes only when `Library/Caches/remote-diagnostics.log` already exists in the
/// extension's container, so it stays off unless a developer creates that file.
enum RemoteDiagnostics {
    private static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("remote-diagnostics.log")
    private static let queue = DispatchQueue(label: "one.remote-diagnostics")

    private nonisolated(unsafe) static var probed = false

    /// Records what this process can reach: the network path and a public HTTPS request.
    static func probeNetwork() {
        guard FileManager.default.fileExists(atPath: url.path), !probed else { return }
        probed = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            log(
                "path status=\(path.status) reason=\(path.unsatisfiedReason) interfaces=\(path.availableInterfaces.map { "\($0.type)" }) expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
            )
        }
        monitor.start(queue: queue)
        Task.detached {
            do {
                let (_, response) = try await URLSession.shared
                    .data(from: URL(string: "https://captive.apple.com/hotspot-detect.html")!)
                log("internet probe status=\((response as? HTTPURLResponse)?.statusCode ?? -1)")
            } catch {
                log("internet probe failed: \((error as NSError).code) \(error.localizedDescription)")
            }
        }
    }

    static func log(_ message: @autoclosure () -> String) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let line = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true)) + " " + message() + "\n"
        queue.async {
            guard let handle = try? FileHandle(forWritingTo: url), let data = line.data(using: .utf8) else { return }
            if (try? handle.seekToEnd()) ?? 0 > 4_000_000 {
                try? handle.truncate(atOffset: 0)
            }
            handle.write(data); try? handle.close()
        }
    }
}

/// Whether iOS keeps this process off the local network. A failed request alone doesn't say.
enum LocalNetworkAccess {
    static func isDenied(to server: ServerAddress) async -> Bool {
        guard let host = server.baseURL.host(),
              let port = NWEndpoint.Port(rawValue: UInt16(server.baseURL.port ?? 443)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let (results, continuation) = AsyncStream.makeStream(of: Bool.self)
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready, .failed, .cancelled: continuation.yield(false)
            case .waiting: continuation.yield(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied)
            default: break
            }
        }
        connection.start(queue: .global())
        let expiry = Task {
            try? await Task.sleep(for: .seconds(2))
            continuation.yield(false)
        }
        defer { expiry.cancel(); connection.cancel() }
        return await results.first { _ in true } ?? false
    }
}

protocol RemotePlaybackAPI: Sendable {
    func command(
        _ name: String,
        args: [String: JSONValue],
        addresses: [ServerAddress],
        token: String,
        serverID: String?
    ) async throws -> JSONValue
}

extension CommandClient: RemotePlaybackAPI {}

/// Lives in the system's extension process, so commands work when the app is suspended. The system
/// allows that process very little memory, so it sends single requests and keeps no connection.
@MainActor @Observable
final class RemotePlaybackSession: RemoteMediaSessionRepresentable {
    let id: String
    private(set) var attributes: RemotePlaybackAttributes
    private let api: any RemotePlaybackAPI
    private let readToken: (ServerAddress) throws -> String?
    /// A speaker reports a pause while it loads the next song, which isn't one.
    private var loadingUntil = Date.distantPast
    private var refreshTask: Task<Void, Never>?
    private var endOfSongTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var artworkURL: URL?
    /// Kept for as long as the song shows, so the system sees the same artwork on every read.
    private var artwork: Artwork?
    private let fetchArtwork: @Sendable (URL) async throws -> Data
    private let sharedArtwork: (String) -> Data?
    private let relay: (RemoteCommand) async -> Bool
    private let report: (RemoteControlReport.Outcome) -> Void
    private let localNetworkDenied: @Sendable (ServerAddress) async -> Bool
    private let reportReach: (Bool, [ServerAddress]) -> Void
    private var lastCheck = Date.distantPast

    init(
        attributes: RemotePlaybackAttributes,
        api: any RemotePlaybackAPI = CommandClient(),
        readToken: @escaping (ServerAddress) throws -> String? = CredentialStore.token,
        fetchArtwork: @escaping @Sendable (URL) async throws -> Data = RemoteArtwork.fetch,
        sharedArtwork: @escaping (String) -> Data? = SharedArtwork.load,
        relay: @escaping (RemoteCommand) async -> Bool = { await RemoteCommandRelay.send($0) },
        report: @escaping (RemoteControlReport.Outcome) -> Void = { RemoteControlReport(outcome: $0).save() },
        localNetworkDenied: @escaping @Sendable (ServerAddress) async -> Bool = LocalNetworkAccess.isDenied,
        reportReach: @escaping (Bool, [ServerAddress]) -> Void = { RemoteReach.save($0, addresses: $1) }
    ) {
        self.api = api
        self.readToken = readToken
        self.fetchArtwork = fetchArtwork
        self.sharedArtwork = sharedArtwork
        self.relay = relay
        self.report = report
        self.localNetworkDenied = localNetworkDenied
        self.reportReach = reportReach
        id = attributes.id
        self.attributes = attributes
        RemoteDiagnostics.probeNetwork()
        RemoteDiagnostics.log(
            "session init host=\(attributes.serverURL.host() ?? "-") scheme=\(attributes.serverURL.scheme ?? "-") player=\(attributes.playerID) item=\(PlayerQueue(attributes.queue).current?.name ?? "none") image=\(attributes.queue["current_item"]["image"]["path"].string.map { URL(string: $0)?.host() ?? "?" } ?? "none")"
        )
        // The initial attributes render immediately; fetch fresh state when the extension wakes.
        scheduleRefresh(after: [0.35])
        loadArtwork()
    }

    func update(_ attributes: RemotePlaybackAttributes) {
        RemoteDiagnostics
            .log(
                "update received newer=\(attributes.timestamp >= self.attributes.timestamp) item=\(PlayerQueue(attributes.queue).current?.name ?? "none")"
            )
        checkReach()
        guard attributes.id == id, attributes.timestamp >= self.attributes.timestamp,
              !attributes.continues(self.attributes) else { return }
        self.attributes = attributes
        loadArtwork()
        refreshAtEndOfSong()
    }

    var queue: PlayerQueue {
        PlayerQueue(attributes.queue, receivedAt: attributes.timestamp)
    }

    private var player: Player {
        Player(attributes.player)
    }

    var content: (any MediaContentRepresentable)? {
        guard let item = queue.current else { return nil }
        return GenericContent(
            id: item.id,
            title: item.name,
            subtitle: item.subtitle,
            type: .audio,
            duration: queue.duration > 0 ? .finite(queue.duration) : .live,
            artwork: artwork
        )
    }

    var playbackSnapshot: MediaPlaybackSnapshot? {
        let now = Date.now
        // NowPlaying traps on a playing state whose rate isn't positive. The app can hold a
        // song start at zero speed; the system clock plays at normal speed instead.
        let speed = queue.raw["playback_speed"].double ?? 1
        let rate = speed.isFinite && speed > 0 ? Float(speed) : 1
        let state: MediaPlaybackSnapshot.PlaybackState = queue.current == nil || queue.raw["ended"].bool == true
            ? .stopped : queue.isPlaying ? .playing(rate: rate) : .paused
        let elapsed = queue.elapsed(at: now)
        return MediaPlaybackSnapshot(
            state: state,
            elapsedTime: elapsed.isFinite ? max(0, elapsed) : 0,
            timestamp: now
        )
    }

    var devices: [MediaDevice] {
        [MediaDevice(id: player.id, name: player.name, type: .speaker, capabilities: [])]
    }

    var commands: [MediaCommand] {
        [
            .play { try await self.playback("play") }.enabled(player.supports("play", queue: queue)),
            .pause { try await self.playback("pause") }.enabled(player.supports("pause", queue: queue)),
            .togglePlayPause { try await self.togglePlayback() }.enabled(player.supports(
                queue.isPlaying ? "pause" : "play",
                queue: queue
            )),
            .next { try await self.playback("next") }.enabled(player.supports("next", queue: queue)),
            .previous { try await self.playback("previous") }.enabled(player.supports("previous", queue: queue)),
            .seekToPosition { try await self.seek(to: $0) }.enabled(player.supports("seek", queue: queue)),
        ]
    }

    func togglePlayback() async throws {
        // The app and the server know the current state; this one can be old.
        let supported = player.supports(queue.isPlaying ? "pause" : "play", queue: queue)
        if await relayed(.playback("toggle"), supported: supported) {
            return
        }
        try await direct {
            try await self.refresh()
            try await self.sendPlayback(self.queue.isPlaying ? "pause" : "play")
        }
    }

    func playback(_ command: String) async throws {
        RemoteDiagnostics.log("command \(command)")
        if await relayed(.playback(command), supported: player.supports(command, queue: queue)) {
            return
        }
        try await direct { try await self.sendPlayback(command) }
    }

    private func sendPlayback(_ command: String) async throws {
        guard player.supports(command, queue: queue) else {
            throw MAError.message("This control is unavailable.")
        }
        _ = try await send("players/cmd/\(command)", args: ["player_id": .string(player.id)])
        if ["next", "previous"].contains(command), queue.isPlaying {
            loadingUntil = .now + 8
        } else if command != "play" {
            loadingUntil = .distantPast
        }
    }

    func seek(to position: Double) async throws {
        if position.isFinite, position >= 0,
           await relayed(.seek(position), supported: player.supports("seek", queue: queue))
        {
            attributes.updateQueue(queue.receivingTime(position))
            return
        }
        try await direct {
            // The speaker can have joined another group, whose queue has another name.
            try await self.refresh()
            guard position.isFinite, position >= 0, self.player.supports("seek", queue: self.queue) else {
                throw MAError.message("This item does not support seeking.")
            }
            _ = try await self.send("player_queues/seek", args: [
                "queue_id": .string(self.queue.id),
                "position": .number(min(position, self.queue.duration).rounded()),
            ])
        }
    }

    /// Runs a command in the app while it runs. Any address can lead to the local network, which
    /// iOS may keep from the extension. The app publishes the result to this session.
    private func relayed(_ action: RemoteCommand.Action, supported: Bool) async -> Bool {
        guard supported else { return false }
        let taken = await relay(RemoteCommand(action: action, playerID: attributes.playerID))
        RemoteDiagnostics.log("relay taken=\(taken)")
        if taken {
            report(.app)
        }
        return taken
    }

    /// Sends a command from this process, when iOS has suspended the app.
    private func direct(_ send: () async throws -> Void) async throws {
        // Stays if the system ends this process before the command finishes.
        report(.interrupted)
        RemoteActivityLog.add("memory left \(RemoteArtwork.availableMemory / 1024) KB")
        do { try await send() } catch {
            await reportFailure(error)
            throw error
        }
        report(.server)
        // Speakers take a moment to load the next song.
        scheduleRefresh(after: [0.4, 1, 2, 3, 4])
    }

    private func send(_ name: String, args: [String: JSONValue]) async throws -> JSONValue {
        let server = try ServerAddress(attributes.serverURL.absoluteString)
        guard let token = try readToken(server) else { throw MAError.signInRequired }
        let addresses = attributes.addresses
        do {
            let result = try await api.command(
                name, args: args, addresses: addresses, token: token, serverID: attributes.serverID
            )
            lastCheck = .now
            reportReach(true, addresses)
            return result
        } catch let error as URLError where error.code != .cancelled {
            lastCheck = .now
            reportReach(false, addresses)
            throw error
        }
    }

    /// The app relies on this to choose between this player and its own card when it leaves the
    /// screen. A VPN can come and go, so it checks again while the app sends updates.
    private func checkReach() {
        guard lastCheck.timeIntervalSinceNow < -30 else { return }
        lastCheck = .now
        Task { [weak self] in
            guard let self else { return }
            _ = try? await send("player_queues/get_active_queue", args: ["player_id": .string(player.id)])
        }
    }

    private func reportFailure(_ error: any Error) async {
        RemoteDiagnostics.log("command failed: \(error)")
        if (error as? MAError)?.isSignInRequired == true {
            report(.signedOut); return
        }
        guard let failure = error as? URLError else { report(.rejected); return }
        RemoteActivityLog.add("command failed (\(failure.code.rawValue))")
        // What iOS answers when it keeps this process off the home network.
        if failure.code == .notConnectedToInternet, attributes.addresses.allSatisfy(\.isLocalNetwork) {
            report(.localNetworkDenied); return
        }
        report(.unreachable)
        if let home = attributes.addresses.first(where: \.isLocalNetwork) ?? attributes.addresses.first,
           await localNetworkDenied(home)
        {
            report(.localNetworkDenied)
        }
    }

    private func refresh() async throws {
        let result = try await send("player_queues/get_active_queue", args: ["player_id": .string(player.id)])
        // A speaker playing an outside source has no queue; the app supplies what it plays.
        guard result["queue_id"].string != nil else { return }
        var current = PlayerQueue(result)
        // Right after a skip, the server can still report the previous song as playing.
        if current.isPlaying, Date.now > loadingUntil - 6 {
            loadingUntil = .distantPast
        } else if !current.isPlaying, current.current != nil, Date.now < loadingUntil {
            current = PlayerQueue(result.merging(["state": .string("playing")]))
        }
        var latest = attributes
        latest.updateQueue(current)
        if !latest.continues(attributes) {
            attributes = latest
        }
        loadArtwork()
        refreshAtEndOfSong()
    }

    private func loadArtwork() {
        let url = attributes.artworkURL
        // The app shares artwork before the song needs it, and says so when it arrives later.
        if let url, url != artworkURL || (artwork == nil && attributes.sharedArtworkID == url.absoluteString),
           let data = sharedArtwork(url.absoluteString)
        {
            RemoteDiagnostics.log("artwork shared bytes=\(data.count)")
            artworkTask?.cancel(); artworkTask = nil
            artworkURL = url; artwork = RemoteArtwork.artwork(id: url, data: data)
            return
        }
        guard url != artworkURL || (artwork == nil && artworkTask == nil) else { return }
        RemoteDiagnostics.log("artwork requested host=\(url?.host() ?? "none")")
        artworkTask?.cancel()
        artworkURL = url
        artwork = nil
        guard let url else { artworkTask = nil; return }
        let sources = attributes.artworkSources(for: url)
        // Publish artwork only after fetching and validating it. A transient network failure
        // must not poison NowPlaying's cache for an otherwise stable artwork identifier.
        artworkTask = Task { [weak self, fetchArtwork] in
            for attempt in 0 ..< 3 {
                do {
                    if attempt > 0 {
                        try await Task.sleep(for: .seconds(attempt))
                    }
                    let data = try await Self.firstArtwork(from: sources, fetch: fetchArtwork)
                    _ = try RemoteArtwork.representation(data: data, size: CGSize(width: 64, height: 64))
                    try Task.checkCancellation()
                    guard let self, artworkURL == url else { return }
                    RemoteDiagnostics.log("artwork loaded bytes=\(data.count) host=\(url.host() ?? "-")")
                    artwork = RemoteArtwork.artwork(id: url, data: data)
                    artworkTask = nil
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    RemoteActivityLog.add("download failed (\((error as NSError).code))")
                    RemoteDiagnostics.log("artwork attempt \(attempt) failed host=\(url.host() ?? "-"): \(error)")
                    if attempt == 2 {
                        Logger(subsystem: "com.lemonyclick.music-assistant-one", category: "RemoteArtwork")
                            .error(
                                "Unable to load remote artwork: \(String(describing: type(of: error)), privacy: .public)"
                            )
                    }
                }
            }
            self?.artworkTask = nil
        }
    }

    private nonisolated static func firstArtwork(
        from sources: [URL],
        fetch: @Sendable (URL) async throws -> Data
    ) async throws -> Data {
        var failure: (any Error)?
        for source in sources {
            do { return try await fetch(source) } catch {
                try Task.checkCancellation()
                failure = failure ?? error
            }
        }
        throw failure ?? URLError(.badURL)
    }

    /// Reads the server's state after each delay. A newer request replaces an older one.
    private func scheduleRefresh(after delays: [Double]) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            for delay in delays {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                // Commands report errors; this only keeps the song current.
                guard let self, !Task.isCancelled else { return }
                try? await refresh()
            }
        }
    }

    /// Without the app, nothing announces the next song. Look for it when this one should end.
    private func refreshAtEndOfSong() {
        endOfSongTask?.cancel(); endOfSongTask = nil
        let remaining = queue.duration - queue.elapsed()
        guard queue.isPlaying, queue.duration > 0, remaining > 0 else { return }
        endOfSongTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining + 2)) } catch { return }
            self?.scheduleRefresh(after: [0, 3])
        }
    }

    isolated deinit {
        artworkTask?.cancel()
        refreshTask?.cancel()
        endOfSongTask?.cancel()
    }
}

enum RemoteArtwork {
    nonisolated static func artwork(id: URL, data: Data) -> Artwork {
        Artwork(id: id.absoluteString) { @Sendable size in
            let request = "\(Int(clamping: Int64(size.width.isFinite ? size.width : 0)))"
            do {
                let result = try representation(data: data, size: size)
                RemoteActivityLog.add("size \(request) sent, \(data.count / 1024) KB")
                return result
            } catch {
                RemoteActivityLog.add("size \(request) failed")
                throw error
            }
        }
    }

    /// The system allows this process very little memory: another app measured about 2 MB to spare.
    /// Decoding a cover at the Lock Screen's enlarged size exceeds that and ends the process without
    /// an error, so JPEG data goes to the system as it is. The app and the server both supply it.
    nonisolated static func representation(
        data: Data,
        size: CGSize,
        availableMemory: Int = RemoteArtwork.availableMemory
    ) throws -> ArtworkRepresentation {
        if data.starts(with: [0xFF, 0xD8, 0xFF]), data.count <= largestPassedThrough {
            return try ArtworkRepresentation(data: data)
        }
        // Other images, such as a station's PNG logo, need converting: NowPlaying accepts only JPEG.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              // Missing artwork is better than ending the process, which also handles the controls.
              width.multipliedReportingOverflow(by: height).overflow == false,
              width * height < availableMemory / 8
        else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
        let requested = max(size.width, size.height)
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: requested.isFinite && requested > 0 ? min(requested, 512) : 512,
        ] as CFDictionary) else {
            throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
        }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil)
        else {
            throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
        }
        return try ArtworkRepresentation(data: encoded as Data)
    }

    private static let largestPassedThrough = 400_000

    nonisolated static var availableMemory: Int {
        #if targetEnvironment(simulator)
            .max
        #else
            os_proc_available_memory()
        #endif
    }

    nonisolated static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // To disk first, so an oversized image never reaches memory.
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let response = response as? HTTPURLResponse, (200 ..< 300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= 1_000_000 else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        return try Data(contentsOf: file)
    }
}
