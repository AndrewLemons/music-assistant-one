#if os(iOS)
    import Foundation
    import MusicAssistantCore
    import NowPlaying

    /// Public playback metadata only. Credentials stay in the shared Keychain.
    @available(iOS 27, *)
    struct RemotePlaybackAttributes: RemoteMediaSessionAttributes, Sendable {
        let id: String
        /// The usual address. It identifies the session and its artwork.
        let serverURL: URL
        /// Every address to try, those that work outside the home network first.
        private(set) var serverURLs: [URL]?
        private(set) var serverID: String?
        /// The artwork the app has shared with the extension; see `SharedArtwork`.
        var sharedArtworkID: String?
        let playerID: String
        let playerName: String
        var player: JSONValue
        var queue: JSONValue
        var timestamp: Date

        init(
            server: ServerAddress,
            addresses: [ServerAddress] = [],
            serverID: String? = nil,
            player: Player,
            queue: PlayerQueue,
            timestamp: Date = .now
        ) {
            let all = addresses.contains(server) ? addresses : [server] + addresses
            serverURLs = (all.filter { !$0.isLocalNetwork } + all.filter(\.isLocalNetwork)).map(\.baseURL)
            self.serverID = serverID
            id = server.baseURL.absoluteString + "|" + player.id
            serverURL = server.baseURL
            playerID = player.id
            playerName = player.name
            self.player = .null
            self.queue = .null
            self.timestamp = timestamp
            updateQueue(queue, at: timestamp)
            updatePlayer(player)
        }

        /// Whether these only report the progress that `previous` already implies. Publishing them
        /// anyway makes the system reload the song, which can interrupt artwork it is loading.
        func continues(_ previous: Self) -> Bool {
            func fixed(_ value: Self) -> JSONValue {
                value.queue.merging(["elapsed_time": .null, "elapsed_time_last_updated": .null])
            }
            guard id == previous.id, serverURLs == previous.serverURLs, serverID == previous.serverID,
                  sharedArtworkID == previous.sharedArtworkID, player == previous.player,
                  fixed(self) == fixed(previous) else { return false }
            let expected = PlayerQueue(previous.queue, receivedAt: previous.timestamp).elapsed(at: timestamp)
            return abs(PlayerQueue(queue, receivedAt: timestamp).elapsed(at: timestamp) - expected) < 1.5
        }

        var addresses: [ServerAddress] {
            (serverURLs ?? [serverURL]).compactMap { try? ServerAddress($0.absoluteString) }
        }

        /// What the extension asks the server for. The system allows it little memory, so this is
        /// smaller than what the app prepares; see `SharedArtwork`.
        static let artworkPixels = SharedArtwork.idPixels

        /// Identifies the current song's artwork, and is its address on the server.
        var artworkURL: URL? {
            PlayerQueue(queue).current?.artworkURL(
                server: try? ServerAddress(serverURL.absoluteString),
                pixels: Self.artworkPixels
            )
        }

        /// Where to fetch artwork, best first. Artwork on the server is at each of its addresses.
        func artworkSources(for url: URL) -> [URL] {
            let base = serverURL.absoluteString + "/"
            guard url.absoluteString.hasPrefix(base) else { return [url] }
            let path = url.absoluteString.dropFirst(base.count)
            // JPEG needs no decoding in the extension, which has little memory.
            return addresses.compactMap { address in
                URL(string: address.baseURL.absoluteString + "/" + path)?
                    .appending(queryItems: [URLQueryItem(name: "fmt", value: "jpeg")])
            }
        }

        mutating func updatePlayer(_ player: Player) {
            let fields = [
                "player_id",
                "name",
                "available",
                "type",
                "supported_features",
                "active_source",
                "volume_control",
                "volume_level",
                "group_volume",
                "synced_to",
                "group_members",
            ]
            var value = Dictionary(uniqueKeysWithValues: fields.map { ($0, player.raw[$0]) })
            value["source_list"] = .array(player.raw["source_list"].array.map { source in
                .object(Dictionary(
                    uniqueKeysWithValues: [
                        "id",
                        "can_play_pause",
                        "can_seek",
                        "can_next_previous",
                        "can_shuffle",
                        "can_repeat",
                    ]
                    .map { ($0, source[$0]) }
                ))
            })
            self.player = .object(value)
        }

        mutating func updateQueue(_ queue: PlayerQueue, at date: Date = .now) {
            let server = try? ServerAddress(serverURL.absoluteString)
            let item: JSONValue = queue.current.map { media in
                var value: [String: JSONValue] = [
                    "uri": .string(media.id), "name": .string(media.name),
                    "artists": .array([.object(["name": .string(media.subtitle)])]),
                    "duration": .number(queue.duration),
                ]
                if let url = media.artworkURL(server: server, pixels: Self.artworkPixels) {
                    value["image"] = .object(["path": .string(url.absoluteString)])
                }
                return .object(value)
            } ?? .null
            // Whitelist display fields: stream details and provider-specific data never
            // leave the app/server connection through the system's session attributes.
            self.queue = .object([
                "queue_id": .string(queue.id), "state": queue.raw["state"],
                "elapsed_time": .number(queue.elapsed(at: date)),
                "elapsed_time_last_updated": .number(date.timeIntervalSince1970),
                // A zero speed is the app's held optimistic start, not the speaker's rate.
                "playback_speed": (queue.raw["playback_speed"].double ?? 1) > 0 ? queue.raw["playback_speed"] : .null,
                "ended": queue.raw["ended"],
                "active": queue.raw["active"], "is_dynamic": queue.raw["is_dynamic"],
                "current_item": item,
            ])
            timestamp = date
        }
    }
#endif
