import MusicAssistantCore
import SwiftUI

/// What a menu can ask of the surface it is on, which presents the sheet or alert.
enum PlaylistRequest {
    case add(MediaItem)
    case create
    case rename(MediaItem)
    case delete(MediaItem)
}

extension EnvironmentValues {
    @Entry var playlistRequest: (PlaylistRequest) -> Void = { _ in }
    /// Set on a playlist's page for its songs.
    @Entry var removeFromPlaylist: ((MediaItem) -> Void)?
}

/// Each presentation surface owns its playlist sheets and alerts, including sheets such as
/// Playing Next, which would otherwise cover them.
struct PlaylistPresentation: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var adding: MediaItem?
    @State private var creating = false
    @State private var renaming: MediaItem?
    @State private var deleting: MediaItem?
    @State private var name = ""
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .environment(\.playlistRequest) { request in
                switch request {
                case let .add(item): adding = item
                case .create: name = ""; creating = true
                case let .rename(playlist): name = playlist.name; renaming = playlist
                case let .delete(playlist): deleting = playlist
                }
            }
            .sheet(item: $adding) { PlaylistPicker(item: $0) }
            .alert("New Playlist", isPresented: $creating) {
                nameField
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    perform { try await model.open(.collection(model.createPlaylist(named: name))) }
                }
                .disabled(isNameEmpty)
            }
            .alert("Rename Playlist", isPresented: isPresented($renaming), presenting: renaming) { playlist in
                nameField
                Button("Cancel", role: .cancel) {}
                Button("Rename") { perform { try await model.renamePlaylist(playlist, to: name) } }
                    .disabled(isNameEmpty)
            }
            .alert(
                "Delete “\(deleting?.name ?? "")”?", isPresented: isPresented($deleting), presenting: deleting
            ) { playlist in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { perform { try await model.deletePlaylist(playlist) } }
            } message: { playlist in
                Text(
                    playlist.musicService == nil
                        ? "Its songs stay in your library. This can’t be undone."
                        : "It may also be removed from the music service it came from. This can’t be undone."
                )
            }
            .alert("Couldn’t Change the Playlist", isPresented: isPresented($error), presenting: error) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
    }

    private var nameField: some View {
        TextField("Name", text: $name)
            .accessibilityIdentifier("playlistName")
    }

    private var isNameEmpty: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isPresented(_ value: Binding<(some Any)?>) -> Binding<Bool> {
        Binding { value.wrappedValue != nil } set: {
            if !$0 {
                value.wrappedValue = nil
            }
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }
}

/// Finds songs for one playlist. It stays open, so several can be added in a row.
struct AddSongsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let playlist: MediaItem
    let songs: [MediaItem]
    @State private var page = MediaPager()
    @State private var filter = ""
    @State private var waitingForQuery = false
    @State private var added: Set<String> = []
    @State private var error: String?

    private var query: String {
        filter.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The library's songs until something is typed, then everything the server can find.
    private var request: MediaPageRequest {
        query.isEmpty ? .library(collection: "tracks", search: "", order: "sort_name")
            : .search(query: query, kind: "track")
    }

    private var canLoad: Bool {
        model.connection == .connected && !model.isDemo && !waitingForQuery
    }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                ForEach(page.items) { song in row(song) }
                if !page.items.isEmpty || page.error != nil {
                    PaginationFooter(page: page, enabled: canLoad) { await loadNext() }
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .overlay {
                if page.items.isEmpty, page.error == nil {
                    if waitingForQuery || page.isLoading || page.hasMore {
                        ProgressView()
                    } else if query.isEmpty {
                        ContentUnavailableView(
                            "No Songs", systemImage: "music.note", description: Text("Search to find music.")
                        )
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .navigationTitle("Add Songs")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .searchable(
                    text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find songs"
                )
            #else
                .searchable(text: $filter, prompt: "Find songs")
            #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") { dismiss() }
                    }
                }
                .task(id: request) { await reload() }
                .onDisappear { page.suspend() }
        }
        #if os(macOS)
        .frame(width: 460, height: 540)
        #endif
    }

    private func row(_ song: MediaItem) -> some View {
        let isAdded = added.contains(song.uri) || songs.contains { $0.uri == song.uri }
        return Button { add(song) } label: {
            HStack(spacing: 12) {
                ArtworkView(item: song, cornerRadius: 6).frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.name).foregroundStyle(.primary)
                    Text(song.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: isAdded ? "checkmark" : "plus.circle").font(.title3)
                    .foregroundStyle(isAdded ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isAdded)
        .accessibilityLabel("Add \(song.name), \(song.subtitle)")
        .accessibilityValue(isAdded ? "Added" : "")
        .accessibilityIdentifier("add-\(song.name)")
    }

    private func add(_ song: MediaItem) {
        added.insert(song.uri); error = nil
        Task {
            do { try await model.addToPlaylist(song, playlist: playlist) }
            catch {
                added.remove(song.uri)
                self.error = error.localizedDescription
            }
        }
    }

    private func reload() async {
        let request = request
        waitingForQuery = true
        if model.isDemo {
            page.reset(cached: model.tracks.filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
            })
            waitingForQuery = false
            return
        }
        page.reset(request)
        // Typing cancels this task; the next one takes over.
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        waitingForQuery = false
        await loadNext()
    }

    private func loadNext() async {
        guard canLoad else { return }
        await page.loadNext { request, offset, limit in
            try await model.fetchMediaPage(request, offset: offset, limit: limit)
        }
    }
}
