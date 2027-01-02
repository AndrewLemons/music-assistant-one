import Foundation

public struct MediaItem: Identifiable, Sendable, Equatable {
    public let raw: JSONValue
    public init(_ raw: JSONValue) {
        self.raw = raw
    }

    public var id: String {
        uri
    }

    public var uri: String {
        raw["uri"].string ?? "\(raw["provider"].string ?? "library")://\(kind)/\(raw["item_id"].string ?? "")"
    }

    public var name: String {
        raw["name"].string ?? "Untitled"
    }

    public var kind: String {
        raw["media_type"].string ?? "track"
    }

    public var isCollection: Bool {
        kind == "album" || kind == "playlist"
    }

    public var itemID: String {
        raw["item_id"].string ?? String(uri.split(separator: "/").last ?? "")
    }

    public var provider: String {
        raw["provider"].string ?? String(uri.split(separator: ":").first ?? "library")
    }

    public var isFavorite: Bool {
        raw["favorite"].bool == true
    }

    /// Playing from outside Music Assistant, so there is nothing to open, save, or download.
    public var isExternal: Bool {
        raw["external"].bool == true
    }

    public var isEditablePlaylist: Bool {
        kind == "playlist" && provider == "library" && raw["is_editable"].bool == true
    }

    /// The music service a playlist lives on, or nil for Music Assistant's own.
    public var musicService: String? {
        raw["provider_mappings"].array.compactMap { $0["provider_domain"].string }.first { $0 != "builtin" }
    }

    public var subtitle: String {
        let artists = raw["artists"].array.compactMap { $0["name"].string }.joined(separator: ", ")
        if !artists.isEmpty {
            return artists
        }
        if let owner = raw["owner"].string, !owner.isEmpty {
            return owner
        }
        // Play history references carry no credits; describe the kind instead.
        return switch kind {
        case "track": "Song"
        case "radio": "Radio Station"
        default: kind.capitalized
        }
    }

    public var duration: Double {
        raw["duration"].double ?? 0
    }

    /// The image proxy's sizes; artwork is requested at the first one covering the display.
    public static func thumbnailSize(_ pixels: Int) -> Int {
        [80, 160, 256, 512, 1024].first { $0 >= pixels } ?? 1024
    }

    public var year: Int? {
        raw["year"].double.flatMap { $0 > 0 ? Int($0) : nil }
    }

    /// Album, single, EP, or compilation, as Music Assistant reports it.
    public var albumType: String {
        raw["album_type"].string ?? "album"
    }

    /// The first credited artist, for links from songs and albums to an artist page.
    public var primaryArtist: MediaItem? {
        guard let artist = raw["artists"].array.first, artist["item_id"].string != nil || artist["uri"].string != nil
        else { return nil }
        return MediaItem(artist.merging(["media_type": .string("artist")]))
    }

    /// The album a song belongs to, when the server includes it.
    public var album: MediaItem? {
        let album = raw["album"]
        guard album != .null, album["item_id"].string != nil || album["uri"].string != nil else { return nil }
        return MediaItem(album.merging(["media_type": .string("album")]))
    }

    public var image: JSONValue {
        images.first ?? .null
    }

    /// Every image that can represent this item, best first. A song can name an image only its
    /// provider can read while its album has one the server can send.
    private var images: [JSONValue] {
        func ordered(_ images: [JSONValue]) -> [JSONValue] {
            images.filter { $0["type"].string == "thumb" } + images.filter { $0["type"].string != "thumb" }
        }
        let own = raw["image"] == .null ? [] : [raw["image"]]
        let albumImage = raw["album"]["image"] == .null ? [] : [raw["album"]["image"]]
        return own + ordered(raw["metadata"]["images"].array) + albumImage +
            ordered(raw["album"]["metadata"]["images"].array) + ordered(raw["track_album"]["images"].array)
    }

    /// `pixels` requests a server-side thumbnail, rounded up to a size the image proxy accepts.
    public func artworkURL(server: ServerAddress?, pixels: Int = 0) -> URL? {
        images.lazy.compactMap { Self.url(of: $0, server: server, pixels: pixels) }.first
    }

    private static func url(of image: JSONValue, server: ServerAddress?, pixels: Int) -> URL? {
        if let proxy = image["proxy_id"].string, !proxy.isEmpty, let server {
            return proxied(proxy, server: server, pixels: pixels)
        }
        guard let path = image["path"].string, let url = URL(string: path),
              ["http", "https"].contains(url.scheme) else { return nil }
        // Players report artwork at the server's own address, such as its address inside Docker.
        // Ask for the same image at the address this device uses.
        let parts = url.pathComponents
        if let server, let index = parts.lastIndex(of: "imageproxy"), parts.indices.contains(index + 1),
           parts[index + 1].count == 64, parts[index + 1].allSatisfy(\.isHexDigit)
        {
            return proxied(parts[index + 1], server: server, pixels: pixels)
        }
        return url
    }

    private static func proxied(_ id: String, server: ServerAddress, pixels: Int) -> URL {
        let url = server.endpoint("imageproxy/\(id)")
        guard pixels > 0, var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        components.queryItems = [URLQueryItem(name: "size", value: String(thumbnailSize(pixels)))]
        return components.url ?? url
    }
}

public enum PlayerFeature: String, Sendable, CaseIterable {
    case volumeSet = "volume_set", volumeMute = "volume_mute", pause
    case setMembers = "set_members", seek, nextPrevious = "next_previous", playMedia = "play_media"
    case power, multiDeviceDSP = "multi_device_dsp", playAnnouncement = "play_announcement", enqueue
    case selectSoundMode = "select_sound_mode", selectSource = "select_source", options
    case gaplessPlayback = "gapless_playback", gaplessDifferentSampleRate = "gapless_different_samplerate"
}

public struct Player: Identifiable, Sendable, Equatable {
    public let raw: JSONValue
    public init(_ raw: JSONValue) {
        self.raw = raw
    }

    public var id: String {
        raw["player_id"].string ?? ""
    }

    public var name: String {
        let name = raw["name"].string ?? raw["display_name"].string ?? "Player"
        // Other apps need to know what this player is. Here, the device's own name is enough.
        return isSharedDevice && name.hasSuffix(Self.nameSuffix) ? String(name.dropLast(Self.nameSuffix.count)) : name
    }

    public var provider: String {
        raw["provider"].string ?? ""
    }

    public var available: Bool {
        raw["available"].bool ?? false
    }

    public var visible: Bool {
        raw["enabled"].bool != false && raw["hide_in_ui"].bool != true
    }

    public var isPrivate: Bool {
        raw["private"].bool == true
    }

    /// The server enforces account access. `private` describes a device-local
    /// player, not an unconditional ban once its owner has made it visible.
    public func isVisiblePlaybackTarget(localPlayerID: String?) -> Bool {
        guard raw["enabled"].bool != false,
              raw["type"].string != "source", raw["type"].string != "protocol" else { return false }
        if represents(localPlayerID: localPlayerID) {
            return true
        }
        return raw["hide_in_ui"].bool != true || isSharedDevice
    }

    /// Another device running this app, made available in its settings. The server hides every
    /// app's player by default, because most apps only play for themselves.
    public var isSharedDevice: Bool {
        isPrivate && raw["device_info"]["manufacturer"].string == Self.manufacturer
    }

    /// How this app describes itself when it registers as a player.
    public static let manufacturer = "Music Assistant One"
    /// Follows the device's name when it registers.
    public static let nameSuffix = " · Music Assistant One"

    public func represents(localPlayerID: String?) -> Bool {
        guard let localPlayerID else { return false }
        return id == localPlayerID || raw["output_protocols"].array.contains {
            $0["output_protocol_id"].string == localPlayerID
        }
    }

    /// Protocol IDs are not queue owners. Linking can replace their playable parent.
    public func playbackTarget(in players: [Player]) -> Player? {
        if let parent = players.first(where: {
            $0.id != id && $0.raw["type"].string != "protocol" && $0.raw["type"].string != "source" &&
                $0.represents(localPlayerID: id)
        }) {
            return parent
        }
        return players.first { $0.id == id && $0.raw["type"].string != "protocol" && $0.raw["type"].string != "source" }
    }

    public var state: String {
        raw["playback_state"].string ?? raw["state"].string ?? "idle"
    }

    /// What a speaker plays without a Music Assistant queue, such as AirPlay or Spotify Connect.
    public var externalPlayback: PlayerQueue? {
        let media = raw["current_media"]
        guard ["playing", "paused"].contains(state), let title = media["title"].string, !title.isEmpty
        else { return nil }
        var item: [String: JSONValue] = [
            "uri": .string(media["uri"].string ?? title), "name": .string(title),
            "media_type": media["media_type"], "duration": media["duration"], "external": .bool(true),
        ]
        if let artist = media["artist"].string, !artist.isEmpty {
            item["artists"] = .array([.object(["name": .string(artist)])])
        }
        if let image = media["image_url"].string {
            item["image"] = .object(["type": .string("thumb"), "path": .string(image)])
        }
        return PlayerQueue(.object([
            "queue_id": .string(id), "active": .bool(false), "external": .bool(true), "state": .string(state),
            "current_item": .object(item), "elapsed_time": media["elapsed_time"],
            "elapsed_time_last_updated": media["elapsed_time_last_updated"],
        ]))
    }

    public var volume: Double? {
        // A null group_volume explicitly means that no powered member is controllable.
        // volume_level is still reported by clients without a volume command.
        if case let .object(fields) = raw, fields["group_volume"] != nil {
            return raw["group_volume"].double
        }
        return canSetVolume ? raw["volume_level"].double : nil
    }

    public var supportedFeatures: Set<PlayerFeature> {
        Set(raw["supported_features"].array.compactMap { $0.string.flatMap(PlayerFeature.init(rawValue:)) })
    }

    public var canSetVolume: Bool {
        raw["volume_control"].string != "none" && supportedFeatures.contains(.volumeSet)
    }

    /// MA's group_volume command follows synced_to, even when addressed to a member.
    public func volumeTarget(in players: [Player]) -> Player? {
        var target = self
        var visited: Set<String> = []
        while target.members.isEmpty, target.raw["type"].string != "group",
              let leader = target.raw["synced_to"].string, leader != target.id
        {
            guard visited.insert(target.id).inserted,
                  let parent = players.first(where: { $0.id == leader }) else { return nil }
            target = parent
        }
        guard target.available, target.volume != nil else { return nil }
        return !target.members.isEmpty || target.raw["type"].string == "group" || target.canSetVolume ? target : nil
    }

    public var volumeCommand: String {
        !members.isEmpty || raw["type"].string == "group" ? "group_volume" : "volume_set"
    }

    /// Native features describe the renderer, not MA's queue operations. Sendspin has
    /// no native seek/skip/pause but MA implements those by rebuilding its stream.
    public func supports(_ command: String, queue: PlayerQueue?) -> Bool {
        let source = raw["source_list"].array.first { $0["id"].string == raw["active_source"].string }
        let ownsQueue = queue.map {
            !$0.id.isEmpty && ($0.raw["active"].bool == true || raw["active_source"].string == $0.id)
        } ?? false
        // These commands address a queue, which an outside source doesn't have.
        if queue?.isExternal == true, ["seek", "shuffle", "repeat"].contains(command) {
            return false
        }
        switch command {
        case "play", "pause":
            return source?["can_play_pause"].bool ?? (ownsQueue || supportedFeatures.contains(.pause))
        case "next", "previous":
            return source?["can_next_previous"].bool ?? (ownsQueue || supportedFeatures.contains(.nextPrevious))
        case "seek":
            return (queue?.duration ?? 0) > 0 &&
                (source?["can_seek"].bool ?? (ownsQueue || supportedFeatures.contains(.seek)))
        case "shuffle": return ownsQueue ? queue?.raw["is_dynamic"].bool != true : source?["can_shuffle"].bool == true
        case "repeat": return ownsQueue || source?["can_repeat"].bool == true
        case "stop": return true
        default: return false
        }
    }

    public var leader: String? {
        raw["synced_to"].string ?? raw["active_group"].string
    }

    public var members: [String] {
        (raw["group_members"] == .null ? raw["group_childs"] : raw["group_members"]).array.compactMap(\.string)
    }

    public var canLeave: Bool {
        leader != nil && !raw["static_group_members"].array.compactMap(\.string).contains(id)
    }

    public func canLeave(in players: [Player]) -> Bool {
        guard let leader, let parent = players.first(where: { $0.id == leader }), parent.available,
              !parent.raw["static_group_members"].array.compactMap(\.string).contains(id) else { return false }
        return parent.supportedFeatures.contains(.setMembers)
    }

    public func canJoin(_ target: Player) -> Bool {
        guard available, target.available, id != target.id, target.leader == nil,
              target.supportedFeatures.contains(.setMembers) else { return false }
        let compatible = raw["can_group_with"].array.compactMap(\.string)
        return compatible.contains(target.id) || compatible.contains(target.provider)
    }
}

public struct PlayerQueue: Sendable, Equatable {
    public let raw: JSONValue
    /// The server wall clock is never compared with the device wall clock.
    public let receivedAt: Date
    public private(set) var positionChange: Date?

    public init(_ raw: JSONValue, receivedAt: Date = .now, positionChange: Date? = nil) {
        self.raw = raw
        self.receivedAt = receivedAt
        self.positionChange = positionChange
    }

    public var itemID: String? {
        raw["current_item"]["queue_item_id"].string ?? current?.uri
    }

    /// Repeated reads of an unchanged server anchor must not restart interpolation.
    public func receiving(_ value: JSONValue, at date: Date = .now) -> PlayerQueue {
        var next = PlayerQueue(value, receivedAt: date)
        guard next.id == id else { return next }
        if next.itemID == itemID {
            next.positionChange = positionChange
            if value["elapsed_time"] == raw["elapsed_time"],
               value["elapsed_time_last_updated"] == raw["elapsed_time_last_updated"],
               value["state"] == raw["state"]
            {
                next = PlayerQueue(value, receivedAt: receivedAt)
                next.positionChange = positionChange
            }
        } else if value["elapsed_time_last_updated"] == raw["elapsed_time_last_updated"] {
            // Metadata can arrive before the new item's clock. Never reuse the old time.
            next = next.predicting(["elapsed_time": .number(0)], at: date)
        }
        return next
    }

    /// MA's numeric event payload is already track-relative, including flow mode and seeks.
    public func receivingTime(_ position: Double, at date: Date = .now) -> PlayerQueue {
        predicting(["elapsed_time": .number(position)], at: date)
    }

    public func applying(_ event: JSONValue, at date: Date = .now) -> PlayerQueue? {
        guard event["object_id"].string == id, !isExternal else { return nil }
        switch event["event"].string {
        case "queue_updated":
            guard event["data"]["queue_id"].string == id else { return nil }
            return receiving(event["data"], at: date)
        case "queue_time_updated":
            guard let position = event["data"].double, position.isFinite else { return nil }
            return receivingTime(position, at: date)
        default: return nil
        }
    }

    public var id: String {
        raw["queue_id"].string ?? ""
    }

    /// Playback that the server reports but doesn't manage.
    public var isExternal: Bool {
        raw["external"].bool == true
    }

    public var isPlaying: Bool {
        raw["state"].string == "playing"
    }

    public var current: MediaItem? {
        let item = raw["current_item"]
        guard item != .null else { return nil }
        guard item["media_item"] != .null else { return MediaItem(item) }
        // Queue artwork includes album/radio fallbacks absent from the nested track.
        let media = item["media_item"]
        return MediaItem(item["image"] == .null ? media : media.merging(["image": item["image"]]))
    }

    public var duration: Double {
        raw["current_item"]["duration"].double ?? current?.duration ?? 0
    }

    public func elapsed(at date: Date = .now) -> Double {
        var elapsed = raw["elapsed_time"].double ?? 0
        // Some players reset their clock on pause/stop. MA retains the resume
        // position separately, including after its automatic pause-to-idle timeout.
        if !isPlaying, elapsed == 0, current != nil, raw["ended"].bool != true {
            elapsed = raw["resume_pos"].double ?? 0
        }
        let delta = isPlaying ? max(0, date.timeIntervalSince(receivedAt)) * (raw["playback_speed"].double ?? 1) : 0
        return max(0, min(duration > 0 ? duration : .greatestFiniteMagnitude, elapsed + delta))
    }

    /// Freeze the interpolated clock when predicting transport changes, including seek-to-zero.
    public func predicting(_ fields: [String: JSONValue], at date: Date = .now) -> PlayerQueue {
        var patch = fields
        if fields["state"] != nil || fields["elapsed_time"] != nil {
            let position = fields["elapsed_time"]?.double ?? elapsed(at: date)
            patch["elapsed_time"] = .number(position)
            patch["resume_pos"] = .number(position)
            patch["elapsed_time_last_updated"] = .number(date.timeIntervalSince1970)
        }
        var result = PlayerQueue(
            raw.merging(patch),
            receivedAt: fields["state"] != nil || fields["elapsed_time"] != nil ? date : receivedAt
        )
        result.positionChange = fields["elapsed_time"] != nil ? date : positionChange
        return result
    }

    public var shuffle: Bool {
        raw["shuffle_enabled"].bool ?? false
    }

    public var repeatMode: String {
        raw["repeat_mode"].string ?? "off"
    }
}

public struct QueueEntry: Identifiable, Sendable {
    public let raw: JSONValue
    public init(_ raw: JSONValue) {
        self.raw = raw
    }

    public var id: String {
        raw["queue_item_id"].string ?? ""
    }

    public var media: MediaItem {
        guard raw["media_item"] != .null else { return MediaItem(raw) }
        // As for the current song, the queue's artwork covers songs without their own.
        let media = raw["media_item"]
        return MediaItem(raw["image"] == .null ? media : media.merging(["image": raw["image"]]))
    }
}
