import MusicAssistantCore
import SwiftUI

struct CollectionDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.playlistRequest) private var playlistRequest
    @Environment(\.dismiss) private var dismiss
    let reference: MediaItem
    @State private var loaded: MediaItem?
    @State private var list = PlaylistSongs()
    @State private var related: [MediaItem] = []
    @State private var loading = true
    @State private var error: String?
    @State private var headerTitleVisible = true
    @State private var editError: String?
    @State private var addingSongs = false
    @State private var editing = false

    init(item: MediaItem) {
        reference = item
    }

    /// The full item replaces a lightweight reference, such as one from Recently Played.
    private var item: MediaItem {
        model.resolvedMedia(loaded ?? reference)
    }

    private var songs: [MediaItem] {
        list.songs
    }

    /// Songs the server has yet to add.
    private var adding: Int {
        model.playlistAdditions[item.uri] ?? 0
    }

    private var canEdit: Bool {
        item.isEditablePlaylist && model.connection == .connected
    }

    private var isAlbum: Bool {
        item.kind == "album"
    }

    private var details: String {
        let kind = switch item.albumType {
        case _ where !isAlbum: "Playlist"
        case "single": "Single"
        case "ep": "EP"
        case "compilation": "Compilation"
        default: "Album"
        }
        return [kind, item.year.map(String.init)].compactMap(\.self).joined(separator: " · ")
    }

    var body: some View {
        List {
            header
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            Section {
                if loading, songs.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                } else if let error {
                    VStack(spacing: 8) {
                        Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try Again") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                } else if songs.isEmpty, adding == 0 {
                    VStack(spacing: 12) {
                        Text("No Songs").foregroundStyle(.secondary)
                        if canEdit {
                            Button("Add Songs", systemImage: "plus") { addingSongs = true }.buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                }
                // A playlist can intentionally contain the same song more than once.
                ForEach(Array(list.entries.enumerated()), id: \.element.id) { index, entry in
                    let song = entry.song
                    if isAlbum {
                        MediaRow(
                            item: song,
                            trackNumber: song.raw["track_number"].double.map(Int.init) ?? index + 1,
                            showsSubtitle: song.subtitle != item.subtitle
                        ) { await model.play(songs, at: index, in: item) }
                    } else {
                        playlistRow(entry, at: index)
                    }
                }
                .onMove(perform: canEdit ? { move(from: $0, to: $1) } : nil)
                .onDelete(perform: canEdit ? { indexes in
                    remove(Set(indexes.map { list.entries[$0].id }))
                } : nil)
                if adding > 0 {
                    HStack(spacing: 12) {
                        ProgressView().id(adding).frame(width: 48)
                        Text(adding == 1 ? "Adding 1 song…" : "Adding \(adding) songs…").foregroundStyle(.secondary)
                    }
                    .listRowSeparator(.hidden)
                }
            } footer: {
                if !songs.isEmpty {
                    Text(collectionSummary(count: songs.count, seconds: songs.reduce(0) { $0 + $1.duration }))
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
            if !related.isEmpty, let artist = item.primaryArtist {
                Shelf(title: "More by \(artist.name)", items: related, seeAll: .artist(artist))
                    .listRowInsets(EdgeInsets(top: 24, leading: 0, bottom: 24, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .navigationTitle(item.name)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // The header shows the title; the bar takes over once it scrolls away.
                ToolbarItem(placement: .principal) {
                    Text(item.name).font(.headline).lineLimit(1).opacity(headerTitleVisible ? 0 : 1)
                        .accessibilityHidden(headerTitleVisible)
                }
            }
        #endif
            .toolbar {
                if editing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") { withAnimation { editing = false } }
                    }
                } else {
                    ToolbarItemGroup(placement: .primaryAction) {
                        DownloadStatusButton(item: item, songs: songs)
                        Menu { menu } label: { Label("More", systemImage: "ellipsis") }
                            .accessibilityLabel("More options for \(item.name)")
                    }
                }
            }
        #if os(iOS)
            .environment(\.editMode, Binding<EditMode>.constant(editing ? .active : .inactive))
        #endif
            .environment(\.currentPage, item.uri)
            .sheet(isPresented: $addingSongs) { AddSongsView(playlist: item, songs: songs) }
            .alert("Couldn’t Change the Playlist", isPresented: Binding { editError != nil } set: {
                if !$0 {
                    editError = nil
                }
            }, presenting: editError) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
            .task(id: model.playlistChanges.revisions[item.uri]) { await reloadChangedSongs() }
            .onChange(of: model.playlistChanges.deleted.contains(item.uri)) { _, deleted in
                if deleted {
                    dismiss()
                }
            }
            .onChange(of: canEdit) { _, canEdit in
                if !canEdit {
                    editing = false
                }
            }
            .animation(.easeInOut(duration: 0.2), value: headerTitleVisible)
            .task(id: reference.uri) { await load() }
            .refreshable { await load() }
    }

    private var header: some View {
        VStack(spacing: 16) {
            ArtworkView(item: item, cornerRadius: 10)
                .frame(maxWidth: 260)
                .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
                .contextMenu { MediaActions(item: item) }
            VStack(spacing: 4) {
                Text(item.name).font(.title2.bold())
                    .accessibilityIdentifier("collectionTitle")
                    .onScrollVisibilityChange(threshold: 0.2) { headerTitleVisible = $0 }
                if let artist = item.primaryArtist, isAlbum {
                    Button(item.subtitle) { model.open(.artist(artist)) }
                        .buttonStyle(.borderless)
                        .font(.title3)
                        .accessibilityHint("Opens the artist")
                } else {
                    Text(item.subtitle).font(.title3).foregroundStyle(.tint)
                }
                Text(details).font(.footnote).foregroundStyle(.secondary).padding(.top, 2)
            }
            .multilineTextAlignment(.center)
            PlayShuffleButtons {
                await model.play(item, shuffled: false)
            } shuffle: {
                await model.play(item, shuffled: true)
            }
            .disabled(!model.canPlay(item))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var menu: some View {
        if canEdit {
            Section {
                Button("Add Songs…", systemImage: "plus") { addingSongs = true }
                #if os(iOS)
                    Button("Edit Songs", systemImage: "line.3.horizontal") { withAnimation { editing = true } }
                        .disabled(songs.isEmpty)
                #endif
            }
        }
        MediaActions(item: item)
    }

    @ViewBuilder private func playlistRow(_ entry: PlaylistSongs.Entry, at index: Int) -> some View {
        let row = MediaRow(item: entry.song) { await model.play(songs, at: index, in: item) }
        if canEdit {
            row
                .environment(\.removeFromPlaylist) { _ in remove([entry.id]) }
            #if os(iOS)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Remove", systemImage: "trash", role: .destructive) { remove([entry.id]) }
                }
            #endif
                .accessibilityAction(named: "Move Up") { move(from: [index], to: index - 1) }
                .accessibilityAction(named: "Move Down") { move(from: [index], to: index + 2) }
        } else {
            row
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        guard source.count == 1, let index = source.first, let move = list.move(from: index, to: destination)
        else { return }
        send(.move(move))
    }

    private func remove(_ ids: Set<PlaylistSongs.Entry.ID>) {
        var edited = list
        guard let removal = edited.remove(ids) else { return }
        withAnimation { list = edited }
        send(.remove(removal))
    }

    /// The list already shows the edit. If the server refuses it, show what the server has.
    private func send(_ change: AppModel.PlaylistEdit.Change) {
        let edit = AppModel.PlaylistEdit(change: change, songs: list)
        Task {
            do { try await model.editPlaylist(item, edit) }
            catch is CancellationError {}
            catch { editError = error.localizedDescription }
        }
    }

    private func reloadChangedSongs() async {
        guard item.isEditablePlaylist, !loading else { return }
        // Adding several songs reports several changes.
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard let latest = try? await latestSongs(), !Task.isCancelled else { return }
        withAnimation { list = latest }
    }

    /// The server's songs, or the edited ones while it still works on the edits.
    private func latestSongs() async throws -> PlaylistSongs {
        if let draft = model.playlistDrafts[item.uri] {
            return draft
        }
        let songs = try await model.collectionTracks(item)
        return model.playlistDrafts[item.uri] ?? PlaylistSongs(songs)
    }

    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        async let full = model.fullItem(reference)
        do {
            // A change that arrives while the songs load may or may not be in them.
            var revision: Int?
            repeat {
                revision = model.playlistChanges.revisions[reference.uri]
                list = try await latestSongs()
            } while revision != model.playlistChanges.revisions[reference.uri]
        } catch is CancellationError {}
        catch { self.error = error.localizedDescription }
        loaded = await full
        if isAlbum, let artist = item.primaryArtist, model.connection == .connected,
           let content = try? await model.artistContent(artist)
        {
            related = content.albums.filter { $0.uri != item.uri && $0.name != item.name }
        }
    }
}

/// Toolbar control reflecting a collection's download state.
private struct DownloadStatusButton: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem
    let songs: [MediaItem]

    private var jobs: [AudioDownload] {
        songs.compactMap { model.downloads.job(for: $0) }
    }

    private var fraction: Double {
        guard !songs.isEmpty else { return 0 }
        let done = songs.reduce(0.0) { total, song in
            if model.downloads.isDownloaded(song) {
                return total + 1
            }
            return total + (model.downloads.job(for: song).flatMap { model.downloads.progress[$0.id] } ?? 0)
        }
        return done / Double(songs.count)
    }

    var body: some View {
        if model.isDownloaded(item) {
            Menu {
                Button("Remove Download", systemImage: "trash", role: .destructive) {
                    Task { await model.removeDownload(item) }
                }
            } label: {
                Label("Downloaded", systemImage: "arrow.down.circle.fill")
            }
        } else if !jobs.isEmpty {
            Button {
                jobs.forEach(model.downloads.cancel)
            } label: {
                DownloadProgressRing(fraction: fraction)
            }
            .accessibilityLabel("Cancel Download")
            .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
            .help("Cancel Download")
        } else {
            Button("Download", systemImage: "arrow.down.circle") { Task { await model.download(item) } }
                .disabled(model.connection != .connected || model.isDemo)
                .help("Download")
        }
    }
}

/// A determinate ring with a stop glyph, matching system download controls.
struct DownloadProgressRing: View {
    var fraction: Double
    var paused = false
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, fraction)))
                .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.2), value: fraction)
            Image(systemName: paused ? "arrow.down" : "stop.fill")
                .font(.system(size: paused ? 10 : 7, weight: .bold))
                .foregroundStyle(.tint)
        }
        .frame(width: 22, height: 22)
    }
}
