/// The songs of a playlist, edited by the server's 1-based positions.
///
/// The server numbers every entry, including songs it couldn't list, so a row's index isn't
/// its position. Edits here anticipate the server's, and each returns what to ask of it.
public struct PlaylistSongs: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        /// Stays the same when other songs move, unlike an index. A playlist can repeat a song.
        public let id: String
        public let song: MediaItem
        public internal(set) var position: Int
    }

    public struct Removal: Sendable, Equatable {
        public let positions: [Int]
        public let uris: [String]

        public init(positions: [Int], uris: [String]) {
            self.positions = positions; self.uris = uris
        }
    }

    public struct Move: Sendable, Equatable {
        public let from: Int
        public let to: Int
        public let uri: String

        public init(from: Int, to: Int, uri: String) {
            self.from = from; self.to = to; self.uri = uri
        }
    }

    public private(set) var entries: [Entry] = []

    public init(_ songs: [MediaItem] = []) {
        var seen: [String: Int] = [:]
        entries = songs.enumerated().map { index, song in
            let repeats = seen[song.uri, default: 0]
            seen[song.uri] = repeats + 1
            let position = song.raw["position"].double.map(Int.init) ?? 0
            return Entry(id: "\(song.uri)#\(repeats)", song: song, position: position > 0 ? position : index + 1)
        }
    }

    public var songs: [MediaItem] {
        entries.map(\.song)
    }

    public mutating func remove(_ ids: Set<Entry.ID>) -> Removal? {
        let removed = entries.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return nil }
        entries.removeAll { ids.contains($0.id) }
        for index in entries.indices {
            entries[index].position -= removed.count { $0.position < entries[index].position }
        }
        return Removal(positions: removed.map(\.position), uris: removed.map(\.song.uri))
    }

    /// `destination` is an offset into the list before the move, as SwiftUI's `onMove` gives it.
    public mutating func move(from source: Int, to destination: Int) -> Move? {
        guard entries.indices.contains(source), (0 ... entries.count).contains(destination) else { return nil }
        let target = destination > source ? destination - 1 : destination
        guard target != source else { return nil }
        // It takes the position of the song now in that place; those between shift by one.
        let from = entries[source].position
        let to = entries[target].position
        var moved = entries.remove(at: source)
        for index in entries.indices {
            let position = entries[index].position
            if from < to, (from + 1 ... to).contains(position) {
                entries[index].position -= 1
            } else if to < from, (to ..< from).contains(position) {
                entries[index].position += 1
            }
        }
        moved.position = to
        entries.insert(moved, at: target)
        return Move(from: from, to: to, uri: moved.song.uri)
    }
}
