import MusicAssistantCore
import Testing

private func song(_ name: String, position: Int? = nil) -> MediaItem {
    MediaItem(.object([
        "uri": .string("library://track/\(name)"), "name": .string(name), "media_type": .string("track"),
        "position": position.map { .number(Double($0)) } ?? .null,
    ]))
}

private func layout(_ playlist: PlaylistSongs) -> [String] {
    playlist.entries.map { "\($0.song.name)\($0.position)" }
}

@Test func removingSongsRenumbersTheRest() {
    var playlist = PlaylistSongs([song("a", position: 1), song("b", position: 2), song("c", position: 3)])
    let removal = playlist.remove([playlist.entries[1].id])
    #expect(removal == .init(positions: [2], uris: ["library://track/b"]))
    #expect(layout(playlist) == ["a1", "c2"])
    #expect(playlist.remove(["missing"]) == nil)
}

@Test func aRepeatedSongIsRemovedOnce() {
    var playlist = PlaylistSongs([song("a"), song("b"), song("a")])
    #expect(Set(playlist.entries.map(\.id)).count == 3)
    #expect(playlist.remove([playlist.entries[2].id])?.positions == [3])
    #expect(layout(playlist) == ["a1", "b2"])
}

@Test func movingASongGivesItsFinalPosition() {
    var playlist = PlaylistSongs(["a", "b", "c", "d"].map { song($0) })
    // Dropped after "c".
    #expect(playlist.move(from: 0, to: 3) == .init(from: 1, to: 3, uri: "library://track/a"))
    #expect(layout(playlist) == ["b1", "c2", "a3", "d4"])
    #expect(playlist.move(from: 3, to: 0) == .init(from: 4, to: 1, uri: "library://track/d"))
    #expect(layout(playlist) == ["d1", "b2", "c3", "a4"])
    #expect(playlist.move(from: 1, to: 2) == nil)
    #expect(playlist.move(from: 1, to: 1) == nil)
    #expect(playlist.move(from: 9, to: 0) == nil)
}

@Test func songsTheServerCouldNotListKeepTheirPositions() {
    // Position 2 is unavailable, so the server left it out.
    var playlist = PlaylistSongs([song("a", position: 1), song("c", position: 3), song("d", position: 4)])
    #expect(playlist.move(from: 0, to: 2) == .init(from: 1, to: 3, uri: "library://track/a"))
    #expect(layout(playlist) == ["c2", "a3", "d4"])
    #expect(playlist.remove([playlist.entries[0].id])?.positions == [2])
    #expect(layout(playlist) == ["a2", "d3"])
}
