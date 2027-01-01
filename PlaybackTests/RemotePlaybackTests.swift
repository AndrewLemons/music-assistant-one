import Foundation
import MusicAssistantCore
import NowPlaying
import Testing
import UIKit

private actor PlaybackAPI: RemotePlaybackAPI {
    nonisolated let events: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    var commands: [(String, [String: JSONValue])] = []
    var connections = 0
    var activeQueue: JSONValue
    var players: [JSONValue]
    private var failingConnections = 0
    private var failingCommands = 0

    func fail(connections: Int = 0, commands: Int = 0) {
        failingConnections = connections
        failingCommands = commands
    }

    init(queue: JSONValue, players: [JSONValue] = [remotePlayer]) {
        self.players = players
        activeQueue = queue
        (events, continuation) = AsyncStream.makeStream()
    }

    func connect(server _: ServerAddress, token: String, serverID _: String?) async throws -> JSONValue {
        #expect(token == "test-token")
        connections += 1
        if failingConnections > 0 {
            failingConnections -= 1
            throw URLError(.cannotConnectToHost)
        }
        return .null
    }

    func command(_ name: String, args: [String: JSONValue]) async throws -> JSONValue {
        if failingCommands > 0 {
            failingCommands -= 1
            throw URLError(.networkConnectionLost)
        }
        commands.append((name, args))
        switch name {
        case "players/all": return .array(players)
        case "player_queues/get_active_queue":
            // MA also resolves protocol_parent_id here; the queue remains owned
            // by its playable parent or group, never by the protocol child.
            guard players.contains(where: { $0["player_id"] == args["player_id"] }) else { return .null }
            return activeQueue
        default: return .null
        }
    }

    func disconnect() async {
        continuation.finish()
    }
}

/// MA 2.10.9: Sendspin supplies play_media/set_members, while MA's queue supplies
/// pause, skip and seek. Hardware speakers may be wrapped by a universal player.
private let remotePlayer: JSONValue = .object([
    "player_id": .string("selected-speaker"), "name": .string("Kitchen"),
    "type": .string("player"), "provider": .string("universal_player"), "available": .bool(true),
    "supported_features": .array([.string("play_media"), .string("set_members")]),
    "active_source": .string("group-leader"), "volume_control": .string("none"),
    "volume_level": .number(100), "group_volume": .null,
    "output_protocols": .array([.object(["output_protocol_id": .string("sendspin-speaker")])]),
])

private func attributes(
    state: String = "playing",
    resume: Double = 0,
    timestamp: Date = .now
) throws -> RemotePlaybackAttributes {
    try RemotePlaybackAttributes(
        server: ServerAddress("http://127.0.0.1:8095"),
        player: Player(remotePlayer),
        queue: PlayerQueue(.object([
            "queue_id": .string("group-leader"), "state": .string(state), "active": .bool(true),
            "elapsed_time": .number(0),
            "elapsed_time_last_updated": .number(timestamp.timeIntervalSince1970),
            "resume_pos": .number(resume),
            "current_item": .object(["duration": .number(200), "name": .string("Track")]),
        ])),
        timestamp: timestamp
    )
}

@MainActor @Test func remoteCommandsTargetSelectedPlayerAndSeekUsesCurrentGroup() async throws {
    let initial = try attributes()
    let activeQueue: JSONValue = .object([
        "queue_id": .string("new-group"), "state": .string("paused"), "active": .bool(true),
        "current_item": .object(["duration": .number(100), "name": .string("New Track")]),
    ])
    let api = PlaybackAPI(queue: activeQueue)
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in "test-token" })
    try await session.playback("pause")
    try await session.seek(to: 120)
    let commands = await api.commands
    #expect(commands.contains { $0.0 == "players/cmd/pause" && $0.1["player_id"] == .string("selected-speaker") })
    #expect(commands
        .contains {
            $0.0 == "player_queues/seek" && $0.1["queue_id"] == .string("new-group") && $0.1["position"] == .number(100)
        })
    #expect(await api.connections == 1)
}

@MainActor @Test func remoteCommandsRequireKeychainCredentials() async throws {
    let initial = try attributes()
    let api = PlaybackAPI(queue: initial.queue)
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in nil })
    await #expect(throws: (any Error).self) { try await session.playback("play") }
    #expect(await api.connections == 0)
    #expect(await api.commands.isEmpty)
}

@MainActor @Test func remoteSeekRejectsInvalidPositions() async throws {
    let initial = try attributes()
    let api = PlaybackAPI(queue: initial.queue)
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in "test-token" })
    for position in [Double.nan, .infinity, -1] {
        await #expect(throws: (any Error).self) { try await session.seek(to: position) }
    }
    #expect(await api.commands.allSatisfy { $0.0 != "player_queues/seek" })
}

@MainActor @Test func remoteAttributesRejectStaleAndDifferentSessions() throws {
    let initial = try attributes(state: "paused", resume: 67, timestamp: Date(timeIntervalSince1970: 100))
    let api = PlaybackAPI(queue: initial.queue)
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in nil })
    try session.update(attributes(timestamp: Date(timeIntervalSince1970: 90)))
    #expect(session.attributes.timestamp == initial.timestamp)
    #expect(!PlayerQueue(session.attributes.queue).isPlaying)
    let other = try RemotePlaybackAttributes(
        server: ServerAddress("http://other.local:8095"),
        player: Player(.object(["player_id": .string("another-speaker")])),
        queue: PlayerQueue(initial.queue)
    )
    session.update(other)
    #expect(session.attributes.id == initial.id)
    #expect(session.devices.first?.id == "selected-speaker")
    // Encoding the donated state must not expose authentication material.
    let data = try JSONEncoder().encode(initial)
    let decoded = try JSONDecoder().decode(RemotePlaybackAttributes.self, from: data)
    #expect(decoded.id == initial.id)
    #expect(PlayerQueue(decoded.queue).elapsed() == 67)
    #expect(!String(decoding: data, as: UTF8.self).contains("token"))
}

@Test func remoteAttributesDonateOnlyDisplayMetadata() throws {
    let raw: JSONValue = .object([
        "queue_id": .string("room"), "state": .string("playing"),
        "extra_attributes": .object(["token": .string("private-secret")]),
        "current_item": .object([
            "name": .string("Music"), "duration": .number(120),
            "streamdetails": .object(["path": .string("https://private-secret")]),
        ]),
    ])
    let value = try RemotePlaybackAttributes(
        server: ServerAddress("http://127.0.0.1:8095"),
        player: Player(.object(["player_id": .string("room")])),
        queue: PlayerQueue(raw)
    )
    let encoded = try String(decoding: JSONEncoder().encode(value), as: UTF8.self)
    #expect(!encoded.contains("private-secret"))
    #expect(PlayerQueue(value.queue).current?.name == "Music")
}

@Test(arguments: [false, true])
func remoteArtworkAcceptsPNGWithAndWithoutTransparency(opaque: Bool) throws {
    let format = UIGraphicsImageRendererFormat()
    format.opaque = opaque
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
    let data = renderer.pngData { context in
        context.cgContext.setFillColor(UIColor.red.cgColor)
        context.cgContext.fill(CGRect(x: 8, y: 8, width: 48, height: 48))
    }
    for size in [CGSize(width: 32, height: 32), .zero, CGSize(width: 4096, height: 4096)] {
        _ = try RemoteArtwork.representation(data: data, size: size)
    }
}

/// The extension has about 2 MB to spare. Decoding an enlarged cover there ended it without an error.
@Test func preparedArtworkNeedsNoMemory() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let side = CGFloat(SharedArtwork.pixels)
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
    let draw: (UIGraphicsImageRendererContext) -> Void = { context in
        UIColor.red.setFill()
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    }
    let enlarged = CGSize(width: 1200, height: 1200)
    let jpeg = renderer.jpegData(withCompressionQuality: 0.8, actions: draw)
    _ = try RemoteArtwork.representation(data: jpeg, size: enlarged, availableMemory: 0)
    let png = renderer.pngData(actions: draw)
    #expect(throws: ArtworkRepresentation.ArtworkRepresentationError.self) {
        try RemoteArtwork.representation(data: png, size: enlarged, availableMemory: 2_000_000)
    }
    _ = try RemoteArtwork.representation(data: png, size: enlarged, availableMemory: 50_000_000)
}

@Test func remoteArtworkRejectsInvalidImageData() {
    #expect(throws: ArtworkRepresentation.ArtworkRepresentationError.self) {
        try RemoteArtwork.representation(data: Data("not an image".utf8), size: CGSize(width: 64, height: 64))
    }
}

@Test func remoteArtworkAcceptsWebP() throws {
    // A generated 2 × 2 lossless WebP, embedded to avoid network-dependent tests.
    let data = try #require(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA4AAAAvAUAAAAcQEf0PRET/Aw=="))
    _ = try RemoteArtwork.representation(data: data, size: CGSize(width: 64, height: 64))
}

@Test func remoteArtworkURLSurvivesDonationAndRefresh() throws {
    let server = try ServerAddress("https://music.example.com/assistant")
    let queue = PlayerQueue(.object([
        "queue_id": .string("room"),
        "current_item": .object(["media_item": .object([
            "uri": .string("library://track/1"), "name": .string("Track"),
            "metadata": .object(["images": .array([.object([
                "type": .string("thumb"), "proxy_id": .string("album-art"),
            ])])]),
        ])]),
    ]))
    let initial = RemotePlaybackAttributes(
        server: server,
        player: Player(.object(["player_id": .string("room")])),
        queue: queue
    )
    var decoded = try JSONDecoder().decode(RemotePlaybackAttributes.self, from: JSONEncoder().encode(initial))
    let expected = URL(string: "https://music.example.com/assistant/imageproxy/album-art?size=512")
    #expect(PlayerQueue(decoded.queue).current?.artworkURL(server: server, pixels: 512) == expected)
    decoded.updateQueue(queue)
    #expect(PlayerQueue(decoded.queue).current?.artworkURL(server: server, pixels: 512) == expected)
}

@Test func queueLevelArtworkSurvivesDonationAndRefresh() throws {
    let server = try ServerAddress("https://music.example.com/assistant")
    let queue = PlayerQueue(.object([
        "queue_id": .string("room"),
        "current_item": .object([
            "image": .object(["proxy_id": .string("album-art")]),
            "media_item": .object(["uri": .string("library://track/1"), "name": .string("Track")]),
        ]),
    ]))
    var value = RemotePlaybackAttributes(
        server: server,
        player: Player(.object(["player_id": .string("room")])),
        queue: queue
    )
    value = try JSONDecoder().decode(RemotePlaybackAttributes.self, from: JSONEncoder().encode(value))
    #expect(PlayerQueue(value.queue).current?
        .artworkURL(server: server, pixels: 512) ==
        URL(string: "https://music.example.com/assistant/imageproxy/album-art?size=512"))
    value.updateQueue(queue)
    #expect(PlayerQueue(value.queue).current?
        .artworkURL(server: server, pixels: 512) ==
        URL(string: "https://music.example.com/assistant/imageproxy/album-art?size=512"))
}

/// iOS keeps the extension off the local network, so the app shares the artwork it fetched.
@MainActor @Test func remoteArtworkSharedByTheAppNeedsNoNetwork() throws {
    var initial = try attributes()
    initial.queue = initial.queue.merging([
        "current_item": .object([
            "uri": .string("track://1"), "image": .object(["path": .string("https://example.com/art")]),
        ]),
    ])
    let image = try #require(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA4AAAAvAUAAAAcQEf0PRET/Aw=="))
    var shared = false
    let session = RemotePlaybackSession(
        attributes: initial,
        api: PlaybackAPI(queue: initial.queue),
        readToken: { _ in nil },
        fetchArtwork: { _ in throw URLError(.notConnectedToInternet) },
        sharedArtwork: { shared && $0 == "https://example.com/art" ? image : nil }
    )
    #expect(session.content?.artwork == nil)
    shared = true
    initial.sharedArtworkID = "https://example.com/art"
    initial.timestamp = .now
    session.update(initial)
    #expect(session.content?.artwork?.id == "https://example.com/art")
}

/// Artwork prepared ahead shows with the new song, before the app publishes anything about it.
@MainActor @Test func artworkPreparedForTheNextSongShowsAtOnce() throws {
    func playing(_ song: String) throws -> RemotePlaybackAttributes {
        var value = try attributes()
        value.queue = value.queue.merging(["current_item": .object([
            "uri": .string("track://\(song)"), "image": .object(["path": .string("https://example.com/\(song)")]),
        ])])
        return value
    }
    let image = try #require(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA4AAAAvAUAAAAcQEf0PRET/Aw=="))
    let first = try playing("1")
    let session = RemotePlaybackSession(
        attributes: first,
        api: PlaybackAPI(queue: first.queue),
        readToken: { _ in nil },
        fetchArtwork: { _ in throw URLError(.notConnectedToInternet) },
        sharedArtwork: { ["https://example.com/1", "https://example.com/2"].contains($0) ? image : nil }
    )
    #expect(session.content?.artwork?.id == "https://example.com/1")
    try session.update(playing("2"))
    #expect(session.content?.artwork?.id == "https://example.com/2")
}

@Test func sharedArtworkKeepsOnlyNearbySongs() {
    defer { RemoteSharedValue.eraseAll() }
    // Keychain access needs a signed test host.
    guard SharedArtwork.save(Data("a".utf8), id: "a") else { return }
    #expect(SharedArtwork.save(Data("b".utf8), id: "b"))
    SharedArtwork.keepOnly(["b"])
    #expect(SharedArtwork.load(id: "a") == nil)
    #expect(SharedArtwork.load(id: "b") == Data("b".utf8))
}

@Test func artworkIsFetchedFromEveryAddress() throws {
    let base = try attributes()
    let value = try RemotePlaybackAttributes(
        server: ServerAddress("http://192.168.1.10:8095"),
        addresses: [ServerAddress("http://192.168.1.10:8095"), ServerAddress("https://music.example.com/ma")],
        player: Player(remotePlayer), queue: PlayerQueue(base.queue)
    )
    let onServer = try #require(URL(string: "http://192.168.1.10:8095/imageproxy/art?size=512"))
    #expect(value.artworkSources(for: onServer).map(\.absoluteString) == [
        "https://music.example.com/ma/imageproxy/art?size=512&fmt=jpeg",
        "http://192.168.1.10:8095/imageproxy/art?size=512&fmt=jpeg",
    ])
    let elsewhere = try #require(URL(string: "https://images.example.com/art"))
    #expect(value.artworkSources(for: elsewhere) == [elsewhere])
}

@MainActor @Test func lostRemoteUpdatesAreSentAgain() async throws {
    let initial = try attributes()
    let publication = Publication(id: initial.id)
    publication.failPrimary = false
    let publisher = RemotePlaybackPublisher(
        recover: { [] }, start: { _ in publication }, isForeground: { false }, retryDelay: .milliseconds(10)
    )
    publication.failingUpdates = 1
    publisher.update(initial)
    try await Task.sleep(for: .milliseconds(50))
    try publisher.update(attributes(state: "paused"))
    try await waitForPublication { publication.updates == 1 }
    #expect(publication.failingUpdates == 0)
}

/// The server reports the position constantly. Publishing that interrupted artwork loading.
@MainActor @Test func steadyProgressIsNotPublished() async throws {
    let start = Date.now
    func progress(_ elapsed: Double, after seconds: Double, state: String = "playing") throws
        -> RemotePlaybackAttributes
    {
        var value = try attributes(state: state, timestamp: start + seconds)
        value.queue = value.queue.merging(["elapsed_time": .number(elapsed)])
        return value
    }
    let first = try progress(10, after: 0)
    #expect(try progress(15.4, after: 5).continues(first))
    #expect(try !progress(60, after: 5).continues(first))
    #expect(try !progress(15, after: 5, state: "paused").continues(first))
    var artworkArrived = try progress(15, after: 5)
    artworkArrived.sharedArtworkID = "https://example.com/art"
    #expect(!artworkArrived.continues(first))

    let publication = Publication(id: first.id)
    publication.failPrimary = false
    let publisher = RemotePlaybackPublisher(recover: { [] }, start: { _ in publication }, isForeground: { true })
    publisher.update(first)
    try await waitForPublication { publication.primaryRequests == 1 }
    for second in 1 ... 5 {
        try publisher.update(progress(10 + Double(second), after: Double(second)))
        try await Task.sleep(for: .milliseconds(5))
    }
    try publisher.update(progress(60, after: 6))
    try await waitForPublication { publication.updates == 1 }
}

@MainActor @Test func commandsForAHomeServerRunInTheApp() async throws {
    let initial = try attributes()
    let api = PlaybackAPI(queue: initial.queue)
    var relayed: [RemoteCommand.Action] = []
    let session = RemotePlaybackSession(
        attributes: initial,
        api: api,
        readToken: { _ in "test-token" },
        relay: { relayed.append($0.action); return true }
    )
    try await session.playback("next")
    try await session.togglePlayback()
    try await session.seek(to: 30)
    #expect(relayed == [.playback("next"), .playback("toggle"), .seek(30)])
    #expect(await api.commands.allSatisfy { !$0.0.hasPrefix("players/cmd/") && $0.0 != "player_queues/seek" })
}

@MainActor @Test func commandsGoStraightToAServerThatWorksAwayFromHome() async throws {
    let base = try attributes()
    let initial = try RemotePlaybackAttributes(
        server: ServerAddress("http://192.168.1.10:8095"),
        addresses: [ServerAddress("http://192.168.1.10:8095"), ServerAddress("https://music.example.com")],
        serverID: "home",
        player: Player(remotePlayer),
        queue: PlayerQueue(base.queue)
    )
    #expect(initial.addresses.map(\.isLocalNetwork) == [false, true])
    let api = PlaybackAPI(queue: base.queue)
    let session = RemotePlaybackSession(
        attributes: initial,
        api: api,
        readToken: { _ in "test-token" },
        relay: { _ in false },
        report: { _ in }
    )
    try await session.playback("pause")
    #expect(await api.commands.contains { $0.0 == "players/cmd/pause" })
}

/// A public name can still lead to the home network, where only the app may go.
@MainActor @Test func theRunningAppTakesCommandsForAnyAddress() async throws {
    let base = try attributes()
    let initial = try RemotePlaybackAttributes(
        server: ServerAddress("https://music.example.com"), player: Player(remotePlayer), queue: PlayerQueue(base.queue)
    )
    let api = PlaybackAPI(queue: base.queue)
    var outcomes: [RemoteControlReport.Outcome] = []
    let session = RemotePlaybackSession(
        attributes: initial, api: api, readToken: { _ in "test-token" },
        relay: { _ in true }, report: { outcomes.append($0) }
    )
    try await session.playback("next")
    #expect(outcomes == [.app])
    #expect(await api.commands.allSatisfy { !$0.0.hasPrefix("players/cmd/") })
}

@MainActor @Test(arguments: [true, false])
func failedRemoteCommandsSayWhy(denied: Bool) async throws {
    let initial = try attributes()
    let api = PlaybackAPI(queue: initial.queue)
    await api.fail(connections: .max)
    var outcomes: [RemoteControlReport.Outcome] = []
    let session = RemotePlaybackSession(
        attributes: initial, api: api, readToken: { _ in "test-token" }, relay: { _ in false },
        report: { outcomes.append($0) }, localNetworkDenied: { _ in denied }
    )
    await #expect(throws: URLError.self) { try await session.playback("pause") }
    #expect(outcomes.last == (denied ? .localNetworkDenied : .unreachable))
}

/// The system suspends the extension, which can leave a dead connection that looks open.
@MainActor @Test func aDeadConnectionIsReplacedWithoutRepeatingTheCommand() async throws {
    let initial = try attributes()
    let api = PlaybackAPI(queue: initial.queue)
    var outcomes: [RemoteControlReport.Outcome] = []
    let session = RemotePlaybackSession(
        attributes: initial, api: api, readToken: { _ in "test-token" }, relay: { _ in false },
        report: { outcomes.append($0) }
    )
    try await session.playback("pause")
    await api.fail(commands: 1)
    try await session.playback("next")
    #expect(await api.connections == 2)
    #expect(await api.commands.filter { $0.0 == "players/cmd/next" }.count == 1)
    #expect(outcomes == [.server, .server])
}

@Test func lateRemoteCommandsAreIgnored() throws {
    let command = RemoteCommand(action: .playback("pause"), playerID: "kitchen")
    #expect(command.isCurrent(at: command.sent + 1))
    // A suspended app receives the signal long after the tap.
    #expect(!command.isCurrent(at: command.sent + 60))
    #expect(try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(command)).id == command.id)
}

private actor ArtworkFetcher {
    var attempts = 0
    let data: Data
    init(data: Data) {
        self.data = data
    }

    func fetch(_: URL) throws -> Data {
        attempts += 1
        if attempts == 1 {
            throw URLError(.networkConnectionLost)
        }
        return data
    }
}

@MainActor @Test func remoteArtworkRetriesBeforePublishingStableIdentity() async throws {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
    let data = renderer.pngData { $0.cgContext.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
    let fetcher = ArtworkFetcher(data: data)
    var initial = try attributes()
    initial.queue = initial.queue.merging([
        "current_item": .object([
            "uri": .string("track://1"), "image": .object(["path": .string("https://example.com/art")]),
        ]),
    ])
    let api = PlaybackAPI(queue: initial.queue)
    let session = RemotePlaybackSession(
        attributes: initial,
        api: api,
        readToken: { _ in "test-token" },
        fetchArtwork: { try await fetcher.fetch($0) }
    )
    #expect(session.content?.artwork == nil)
    for _ in 0 ..< 40 {
        if session.content?.artwork != nil {
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(session.content?.artwork?.id == "https://example.com/art")
    #expect(await fetcher.attempts == 2)
}

@MainActor @Test func remoteSendspinProtocolUsesPlayableParentAndCurrentQueue() async throws {
    let initial = try RemotePlaybackAttributes(
        server: ServerAddress("http://127.0.0.1:8095"),
        player: Player(remotePlayer.merging(["player_id": .string("sendspin-speaker"), "type": .string("protocol")])),
        queue: PlayerQueue(attributes().queue)
    )
    let api = PlaybackAPI(queue: initial.queue, players: [remotePlayer, .object([
        "player_id": .string("sendspin-speaker"), "type": .string("protocol"),
        "protocol_parent_id": .string("selected-speaker"), "available": .bool(true),
    ])])
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in "test-token" })
    for command in ["pause", "play", "next", "previous"] {
        try await session.playback(command)
    }
    try await session.seek(to: 42)
    let commands = await api.commands
    #expect(commands.filter { $0.0.hasPrefix("players/cmd/") }.allSatisfy {
        $0.1["player_id"] == .string("selected-speaker")
    })
    #expect(commands.contains { $0.0 == "player_queues/seek" && $0.1["queue_id"] == .string("group-leader") })
    #expect(session.devices.first?.id == "selected-speaker")
    #expect(session.attributes.id == initial.id)
}

@MainActor @Test func remoteCommandsRespectSourceCapabilities() async throws {
    let initial = try attributes()
    let unsupported = remotePlayer.merging([
        "active_source": .string("input"),
        "source_list": .array([.object([
            "id": .string("input"), "can_play_pause": .bool(false), "can_seek": .bool(false),
            "can_next_previous": .bool(false),
        ])]),
    ])
    let api = PlaybackAPI(queue: initial.queue, players: [unsupported])
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in "test-token" })
    for command in ["pause", "play", "next", "previous"] {
        await #expect(throws: (any Error).self) { try await session.playback(command) }
    }
    await #expect(throws: (any Error).self) { try await session.seek(to: 20) }
    #expect(await api.commands.allSatisfy { !$0.0.hasPrefix("players/cmd/") && $0.0 != "player_queues/seek" })
}

@MainActor private final class Publication: RemotePlaybackPublication {
    let id: String
    var updates = 0
    var ends = 0
    var primaryRequests = 0
    var failPrimary = true
    var failingUpdates = 0
    init(id: String) {
        self.id = id
    }

    func update(_: RemotePlaybackAttributes) async throws {
        if failingUpdates > 0 {
            failingUpdates -= 1
            throw RemoteMediaSessionError.internalFailure
        }
        updates += 1
    }

    func end() async throws {
        ends += 1
    }

    func requestToBecomeSystemPrimary() async throws {
        primaryRequests += 1
        if failPrimary {
            throw RemoteMediaSessionError.internalFailure
        }
    }
}

@MainActor private func waitForPublication(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !predicate(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(predicate())
}

@MainActor @Test func pausedRemoteSelectionPublishesAndFailedPrimaryRequestRetries() async throws {
    let initial = try attributes(state: "paused")
    let publication = Publication(id: initial.id)
    var starts = 0
    let publisher = RemotePlaybackPublisher(recover: { [] }, start: { _ in
        starts += 1
        return publication
    }, isForeground: { true })
    publisher.update(initial)
    try await waitForPublication { publication.primaryRequests == 1 }
    #expect(starts == 1)
    publication.failPrimary = false
    publisher.update(initial)
    try await waitForPublication { publication.primaryRequests == 2 }
    try publisher.update(attributes(state: "playing"))
    try await waitForPublication { publication.updates == 1 }
    #expect(publication.primaryRequests == 2)
    publisher.update(nil)
    try await waitForPublication { publication.ends == 1 }
}

@MainActor @Test func remoteSendspinArtworkSurvivesParentResolutionAndServerRefresh() async throws {
    let imageID = String(repeating: "a", count: 64)
    let server = try ServerAddress("http://127.0.0.1:8095")
    let queue = PlayerQueue(.object([
        "queue_id": .string("group-leader"), "state": .string("playing"), "active": .bool(true),
        "current_item": .object([
            "image": .object(["proxy_id": .string(imageID)]), "duration": .number(200),
            "media_item": .object(["uri": .string("library://track/1"), "name": .string("Sendspin Track")]),
        ]),
    ]))
    let initial = RemotePlaybackAttributes(server: server, player: Player(remotePlayer), queue: queue)
    let api = PlaybackAPI(queue: queue.raw)
    let image = try #require(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA4AAAAvAUAAAAcQEf0PRET/Aw=="))
    let expected = try #require(URL(string: "http://127.0.0.1:8095/imageproxy/\(imageID)?size=512"))
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in "test-token" }, fetchArtwork: {
        #expect($0.absoluteString == expected.absoluteString + "&fmt=jpeg")
        return image
    })
    try await session.playback("pause")
    try await waitForPublication { session.content?.artwork != nil }
    #expect(session.content?.artwork?.id == expected.absoluteString)
    #expect(PlayerQueue(session.attributes.queue).current?.name == "Sendspin Track")
    #expect(PlayerQueue(session.attributes.queue).current?.artworkURL(server: server, pixels: 512) == expected)
}

@MainActor @Test func remotePrimaryWaitsForForegroundAndPlayerChangesEndOldSession() async throws {
    let initial = try attributes()
    let next = try RemotePlaybackAttributes(
        server: ServerAddress("http://127.0.0.1:8095"),
        player: Player(remotePlayer.merging(["player_id": .string("other-room")])),
        queue: PlayerQueue(initial.queue)
    )
    let old = Publication(id: "previous-process")
    var created: [Publication] = []
    var foreground = false
    let publisher = RemotePlaybackPublisher(recover: { [old] }, start: { attributes in
        let publication = Publication(id: attributes.id)
        publication.failPrimary = false
        created.append(publication)
        return publication
    }, isForeground: { foreground })
    publisher.update(initial)
    try await waitForPublication { created.count == 1 }
    #expect(old.ends == 1)
    #expect(created[0].primaryRequests == 0)
    foreground = true
    publisher.update(initial)
    try await waitForPublication { created[0].primaryRequests == 1 }
    publisher.update(next)
    try await waitForPublication { created.count == 2 }
    #expect(created[0].ends == 1)
    #expect(created[1].primaryRequests == 1)
    publisher.update(nil)
    try await waitForPublication { created[1].ends == 1 }
}

@MainActor @Test func remoteClockUsesTheAttributesTimestampAcrossRepeatedReads() async throws {
    var initial = try attributes(timestamp: .now.addingTimeInterval(-5))
    initial.queue = initial.queue.merging(["elapsed_time": .number(20)])
    let api = PlaybackAPI(queue: initial.queue)
    let session = RemotePlaybackSession(attributes: initial, api: api, readToken: { _ in nil })
    let first = session.queue.elapsed()
    #expect(abs(first - 25) < 1)
    #expect(session.queue.receivedAt == initial.timestamp)
    try await Task.sleep(for: .milliseconds(50))
    let second = session.queue.elapsed()
    #expect(second > first)
}

/// The app holds an optimistic song start at zero by predicting playback_speed 0 while the
/// queue already reads "playing". NowPlaying traps on a playing snapshot whose rate is zero,
/// which crashed the extension on every Lock Screen read.
@MainActor @Test func remoteSnapshotSurvivesAPredictedZeroSpeed() throws {
    let server = try ServerAddress("http://127.0.0.1:8095")
    let held = PlayerQueue(.object([
        "queue_id": .string("group-leader"), "state": .string("playing"), "active": .bool(true),
        "elapsed_time": .number(0), "elapsed_time_last_updated": .number(Date.now.timeIntervalSince1970),
        "playback_speed": .number(0),
        "current_item": .object(["duration": .number(200), "name": .string("Track")]),
    ]))
    let attributes = RemotePlaybackAttributes(server: server, player: Player(remotePlayer), queue: held)
    let session = RemotePlaybackSession(attributes: attributes, api: PlaybackAPI(queue: .null), readToken: { _ in nil })
    #expect(session.playbackSnapshot != nil)
}
