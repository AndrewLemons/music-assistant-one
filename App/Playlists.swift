import Foundation
import MusicAssistantCore

/// What changed in the library's playlists, here or elsewhere, so open pages load again.
struct PlaylistChanges {
    /// Counts changes to any playlist.
    private(set) var revision = 0
    /// Counts changes per playlist address.
    private(set) var revisions: [String: Int] = [:]
    private(set) var deleted: Set<String> = []

    mutating func changed(_ uri: String) {
        revision += 1
        revisions[uri, default: 0] += 1
    }

    mutating func delete(_ uri: String) {
        changed(uri)
        deleted.insert(uri)
    }
}

/// Creating, changing, and deleting playlists. The server owns every playlist; the preview keeps
/// its own in memory.
extension AppModel {
    /// Creates a playlist, with a song or the songs of an album or playlist if given.
    func createPlaylist(named name: String, adding item: MediaItem? = nil) async throws -> MediaItem {
        let name = try Self.playlistName(name)
        // Loaded first, so a failure doesn't leave an empty playlist behind.
        let songs: [MediaItem] = if let item { try await songsToAdd(item) } else { [] }
        let playlist: MediaItem
        if isDemo {
            playlist = Self.previewPlaylist(name)
            playlists.append(playlist)
            previewPlaylistSongs[playlist.uri] = []
            playlistChanges.changed(playlist.uri)
        } else {
            playlist = try await MediaItem(api.command(
                "music/playlists/create_playlist", args: ["name": .string(name)]
            ))
        }
        if !songs.isEmpty {
            try await add(songs, to: playlist)
        }
        return playlist
    }

    /// Adds a song, or the songs of an album or playlist. The server skips those already there.
    func addToPlaylist(_ item: MediaItem, playlist: MediaItem) async throws {
        try await add(songsToAdd(item), to: playlist)
    }

    func renamePlaylist(_ playlist: MediaItem, to name: String) async throws {
        let name = try Self.playlistName(name)
        guard name != playlist.name else { return }
        if isDemo {
            guard let index = playlists.firstIndex(where: { $0.uri == playlist.uri }) else { return }
            playlists[index] = MediaItem(playlists[index].raw.merging(["name": .string(name)]))
            mediaOverrides[playlist.uri] = playlists[index]
        } else {
            // The server replaces the whole record, so start from its latest.
            let current = try await api.command("music/item_by_uri", args: ["uri": .string(playlist.uri)])
            guard MediaItem(current).isEditablePlaylist else {
                throw MAError.message("This playlist can’t be changed.")
            }
            let updated = try await api.command("music/playlists/update", args: [
                "item_id": .string(playlist.itemID),
                "update": current.merging(["name": .string(name), "sort_name": .null]),
                "overwrite": .bool(true),
            ])
            mediaOverrides[playlist.uri] = MediaItem(updated)
        }
        playlistChanges.changed(playlist.uri)
    }

    func deletePlaylist(_ playlist: MediaItem) async throws {
        if !isDemo {
            _ = try await api.command("music/library/remove_item", args: [
                "media_type": .string("playlist"), "library_item_id": .string(playlist.itemID),
            ])
        }
        forgetPlaylist(playlist.uri)
    }

    /// Runs edits one at a time: each position counts on the edit before it.
    func editPlaylist(_ playlist: MediaItem, _ edit: PlaylistEdit) async throws {
        if isDemo {
            previewPlaylistSongs[playlist.uri] = edit.songs.songs
            return
        }
        playlistDrafts[playlist.uri] = edit.songs
        let previous = playlistEdit
        let task = Task {
            if case .failure = await previous?.result {
                throw CancellationError()
            }
            try await send(edit, to: playlist)
        }
        playlistEdit = task
        let result = await task.result
        // After the last edit, or the first one refused, the server's list is the right one.
        if playlistEdit == task {
            playlistEdit = nil
            let edited = playlistDrafts.keys
            playlistDrafts = [:]
            edited.forEach { playlistChanges.changed($0) }
        }
        try result.get()
    }

    struct PlaylistEdit {
        enum Change {
            case remove(PlaylistSongs.Removal)
            case move(PlaylistSongs.Move)
        }

        let change: Change
        /// The playlist after the edit.
        let songs: PlaylistSongs
    }

    private func send(_ edit: PlaylistEdit, to playlist: MediaItem) async throws {
        // The server refuses an edit if the songs at these positions are no longer the ones shown.
        switch edit.change {
        case let .move(move):
            _ = try await api.command("music/playlists/move_playlist_track", args: [
                "db_playlist_id": .string(playlist.itemID), "from_position": .number(Double(move.from)),
                "to_position": .number(Double(move.to)), "uri": .string(move.uri),
            ])
        case let .remove(removal):
            let job = try await api.command("music/playlists/remove_playlist_tracks", args: [
                "db_playlist_id": .string(playlist.itemID),
                "positions_to_remove": .array(removal.positions.map { .number(Double($0)) }),
                "uris": .array(removal.uris.map { .string($0) }),
            ])
            // The server refuses other edits until this one is done.
            _ = try await finish(job)
        }
    }

    /// Waits for a job the server queued. It runs few at once, so a library scan can hold one up
    /// for minutes.
    private func finish(_ job: JSONValue) async throws -> JSONValue {
        guard let id = job["id"].string else { return job }
        var job = job
        var delay = 0.1
        while ["pending", "running"].contains(job["status"].string) {
            try await Task.sleep(for: .seconds(delay))
            delay = min(2, delay * 1.5)
            job = try await api.command("tasks/get", args: ["task_id": .string(id)])
        }
        guard !["failed", "cancelled"].contains(job["status"].string) else {
            throw MAError.message(job["last_error"].string ?? "The server couldn’t change this playlist.")
        }
        return job
    }

    /// Follows playlist changes made here, in another app, or by a music service.
    func playlistEvent(_ name: String, _ event: JSONValue) {
        guard name.hasPrefix("media_item_"), name != "media_item_played", let uri = event["object_id"].string,
              event["data"]["media_type"].string == "playlist" || uri.contains("://playlist/") else { return }
        if name == "media_item_deleted" {
            forgetPlaylist(uri)
        } else {
            if mediaOverrides[uri] != nil {
                mediaOverrides[uri] = MediaItem(event["data"])
            }
            playlistChanges.changed(uri)
        }
        playlistRefresh?.cancel()
        playlistRefresh = Task { [weak self] in
            // A sync reports many playlists at once.
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            await self?.refreshPlaylists()
        }
    }

    private func refreshPlaylists() async {
        guard connection == .connected, !isDemo else { return }
        let epoch = generation
        guard let result = try? await api.command("music/playlists/library_items", args: ["limit": .number(100)]),
              epoch == generation else { return }
        playlists = Self.items(result)
        saveLibrary()
    }

    private func forgetPlaylist(_ uri: String) {
        playlists.removeAll { $0.uri == uri }
        librarySnapshots["playlists"]?.removeAll { $0.uri == uri }
        mediaOverrides[uri] = nil
        previewPlaylistSongs[uri] = nil
        homeShelves = homeShelves.map { shelf in
            HomeShelf(id: shelf.id, title: shelf.title, items: shelf.items.filter { $0.uri != uri })
        }.filter { !$0.items.isEmpty }
        if !playlistChanges.deleted.contains(uri) {
            playlistChanges.delete(uri)
        }
        if !isDemo {
            saveLibrary()
        }
    }

    private func songsToAdd(_ item: MediaItem) async throws -> [MediaItem] {
        let epoch = generation
        let songs = item.isCollection ? try await collectionTracks(item) : [item]
        guard epoch == generation else { throw CancellationError() }
        guard !songs.isEmpty else { throw MAError.message("There are no songs to add.") }
        return songs
    }

    private func add(_ songs: [MediaItem], to playlist: MediaItem) async throws {
        if isDemo {
            let current = previewPlaylistSongs[playlist.uri] ?? tracks
            previewPlaylistSongs[playlist.uri] = current + songs.filter { song in
                !current.contains { $0.uri == song.uri }
            }
            playlistChanges.changed(playlist.uri)
            return
        }
        let epoch = generation
        let job = try await api.command("music/playlists/add_playlist_tracks", args: [
            "db_playlist_id": .string(playlist.itemID), "uris": .array(songs.map { .string($0.uri) }),
        ])
        // The server has the request, so the listener needn't wait for it.
        playlistAdditions[playlist.uri, default: 0] += songs.count
        Task {
            let result: Result<JSONValue, any Error>
            do { result = try await .success(finish(job)) } catch { result = .failure(error) }
            guard epoch == generation else { return }
            playlistAdditions[playlist.uri, default: 0] -= songs.count
            playlistChanges.changed(playlist.uri)
            switch result {
            case let .success(job) where job["status"].string == "partial_success":
                showNotice("Some songs couldn’t be added to \(playlist.name)")
            case .failure where connection == .connected:
                showNotice("Couldn’t add to \(playlist.name)")
            default: break
            }
        }
    }

    private static func playlistName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MAError.message("Enter a name for the playlist.") }
        return name
    }

    static func previewPlaylist(_ name: String) -> MediaItem {
        MediaItem(.object([
            "uri": .string("library://playlist/\(name)"), "item_id": .string(name), "provider": .string("library"),
            "name": .string(name), "media_type": .string("playlist"), "owner": .string("Your library"),
            "is_editable": .bool(true),
        ]))
    }
}
