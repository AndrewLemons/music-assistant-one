#if os(iOS)
    import CarPlay
    import MusicAssistantCore

    /// The CarPlay app: Home, Playlists, Library, and Downloaded. Music chosen here always plays on
    /// This Device, which is what the car's speakers are connected to.
    @MainActor
    final class CarPlayController: NSObject {
        private let model: AppModel
        private let interface: CPInterfaceController
        private let home = CPListTemplate(title: "Home", sections: [])
        private let playlists = CPListTemplate(title: "Playlists", sections: [])
        private let library = CPListTemplate(title: "Library", sections: [])
        private let downloaded = CPListTemplate(title: "Downloaded", sections: [])
        private let upNext = CPListTemplate(title: "Playing Next", sections: [])
        private var tasks: Set<Task<Void, Never>> = []
        private var playlistTask: Task<Void, Never>?
        private var connected = true

        /// Audio apps can show at most this many pages, counting the tab bar.
        private static let maximumDepth = 5
        /// The system shows fewer items while driving in some cars, and never more than this.
        private static let maximumItems = min(Int(CPListTemplate.maximumItemCount), 500)

        init(model: AppModel, interface: CPInterfaceController) {
            self.model = model
            self.interface = interface
            super.init()
            home.tabImage = UIImage(systemName: "music.note.house")
            playlists.tabImage = UIImage(systemName: "music.note.list")
            library.tabImage = UIImage(systemName: "square.stack")
            downloaded.tabImage = UIImage(systemName: "arrow.down.circle")
            interface.setRootTemplate(
                CPTabBarTemplate(templates: [home, playlists, library, downloaded]), animated: false, completion: nil
            )
            let nowPlaying = CPNowPlayingTemplate.shared
            nowPlaying.add(self)
            nowPlaying.isUpNextButtonEnabled = true
            nowPlaying.isAlbumArtistButtonEnabled = true
            observe { [weak self] in self?.showBrowsing() }
            observe { [weak self] in self?.showPlayback() }
            run { [model] in
                await model.start()
                await model.refreshAfterForeground()
            }
        }

        func disconnect() {
            connected = false
            tasks.forEach { $0.cancel() }
            playlistTask?.cancel()
            CPNowPlayingTemplate.shared.remove(self)
        }

        private func run(_ work: @escaping @MainActor () async -> Void) {
            let task = Task { await work() }
            tasks.insert(task)
            Task { [weak self] in
                await task.value
                self?.tasks.remove(task)
            }
        }

        /// Repeats `update` after anything it read has changed.
        private func observe(_ update: @escaping @MainActor () -> Void) {
            guard connected else { return }
            withObservationTracking(update) { [weak self] in
                Task { @MainActor in
                    // Changes arrive in bursts, and playback position changes constantly.
                    try? await Task.sleep(for: .milliseconds(400))
                    self?.observe(update)
                }
            }
        }

        // MARK: Tabs

        private var shownShelves: [AppModel.HomeShelf]?
        private var shownPlaylists: LoadedList?

        private struct LoadedList: Equatable {
            let connection: AppModel.Connection
            let server: URL?
            let revision: Int
        }

        private func showBrowsing() {
            let signedIn = model.hasSavedSession && !model.needsSignIn
            for template in [home, playlists, library, downloaded] {
                explainEmpty(template, signedIn: signedIn)
            }
            showHome()
            showLibrary()
            showDownloads()
            let list = LoadedList(
                connection: model.connection, server: model.saved?.address.baseURL,
                revision: model.playlistChanges.revision
            )
            if shownPlaylists != list {
                shownPlaylists = list
                playlistTask?.cancel()
                playlistTask = Task { [weak self] in
                    guard let self else { return }
                    await load("playlists", into: playlists)
                }
            }
        }

        private func explainEmpty(_ template: CPListTemplate, signedIn: Bool) {
            let online = model.connection == .connected
            let loading = signedIn && template !== downloaded &&
                (model.connection == .connecting || online && template === home && model.homeLoading)
            template.showsSpinnerWhileEmpty = loading
            let (title, detail) = if template === downloaded {
                ("No Downloads", "Songs you download on your iPhone play here without a connection.")
            } else if !signedIn {
                ("Not Signed In", "Open Music Assistant One on your iPhone to sign in.")
            } else if loading {
                ("Loading…", "")
            } else if !online {
                ("Offline", "Your server can’t be reached. Downloaded music still plays.")
            } else {
                ("Nothing Here Yet", "Music you add and play appears here.")
            }
            template.emptyViewTitleVariants = [title]
            template.emptyViewSubtitleVariants = detail.isEmpty ? [] : [detail]
        }

        private func showHome() {
            let shelves = model.homeShelves.map { shelf in
                AppModel.HomeShelf(id: shelf.id, title: shelf.title, items: shelf.items.filter(model.canPlay))
            }.filter { !$0.items.isEmpty }
            guard shelves != shownShelves else { return }
            shownShelves = shelves
            let rows = shelves.prefix(Int(CPListTemplate.maximumSectionCount)).map(row)
            home.updateSections(rows.isEmpty ? [] : [CPListSection(items: rows)])
        }

        /// A shelf of covers. Choosing the title shows the whole shelf as a list.
        private func row(for shelf: AppModel.HomeShelf) -> CPListImageRowItem {
            let items = Array(shelf.items.prefix(Int(CPMaximumNumberOfGridImages)))
            let elements = items.map { item in
                CPListImageRowItemRowElement(
                    image: Self.placeholder(for: item, size: CPListImageRowItemRowElement.maximumImageSize),
                    title: item.name,
                    subtitle: item.subtitle
                )
            }
            let row = CPListImageRowItem(text: shelf.title, elements: elements, allowsMultipleLines: false)
            row.listImageRowHandler = { [weak self] _, index, completion in
                guard let self, items.indices.contains(index) else { completion(); return }
                open(items[index], in: [items[index]], completion: completion)
            }
            row.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                let template = CPListTemplate(title: shelf.title, sections: [])
                show(shelf.items, in: template)
                push(template, completion: completion)
            }
            run { [weak self] in
                for (item, element) in zip(items, elements) {
                    let size = CPListImageRowItemRowElement.maximumImageSize
                    guard !Task.isCancelled, let image = await self?.artwork(for: item, size: size) else { continue }
                    element.image = image
                }
            }
            return row
        }

        private struct Category {
            let title: String
            let symbol: String
            let collection: String
            var order = LibrarySort.default
        }

        private static let categories = [
            Category(title: "Recently Added", symbol: "clock", collection: "albums", order: LibrarySort(.dateAdded)),
            Category(title: "Artists", symbol: "music.mic", collection: "artists"),
            Category(title: "Albums", symbol: "square.stack", collection: "albums"),
            Category(title: "Songs", symbol: "music.note", collection: "tracks"),
            Category(title: "Radio", symbol: "dot.radiowaves.left.and.right", collection: "radios"),
        ]

        private func showLibrary() {
            let available = model.hasSavedSession && !model.needsSignIn
            guard (library.itemCount > 0) != available else { return }
            let items = Self.categories.map { category in
                let item = CPListItem(
                    text: category.title,
                    detailText: nil,
                    image: UIImage(systemName: category.symbol)
                )
                item.accessoryType = .disclosureIndicator
                item.handler = { [weak self] _, completion in
                    guard let self else { completion(); return }
                    let template = CPListTemplate(title: category.title, sections: [])
                    push(template, completion: completion)
                    run { [weak self, weak template] in
                        guard let template else { return }
                        await self?.load(category.collection, order: category.order, into: template)
                    }
                }
                return item
            }
            library.updateSections(available ? [CPListSection(items: items)] : [])
        }

        private var shownDownloads: [String]?

        private func showDownloads() {
            let songs = model.downloads.downloaded.map(\.media)
            let collections = model.downloads.collections.map { MediaItem($0.metadata) }
                .filter { item in
                    model.downloads.collections.first { $0.metadata["uri"].string == item.uri }?
                        .tracks.contains { model.downloads.isDownloaded(MediaItem($0)) } == true
                }
            let ids = (collections + songs).map(\.uri)
            guard ids != shownDownloads else { return }
            shownDownloads = ids
            guard !songs.isEmpty else { downloaded.updateSections([]); return }
            let play = action("Play", symbol: "play.fill") { await $0.model.playDownloads(songs, shuffled: false) }
            let shuffle = action("Shuffle", symbol: "shuffle") { await $0.model.playDownloads(songs, shuffled: true) }
            let albums = collections.map { listItem(for: $0, in: [$0]) }
            let tracks = songs.enumerated().map { index, song in
                let item = listItem(for: song, in: songs)
                item.handler = playing { await $0.model.playDownloads(songs, start: index) }
                return item
            }
            var sections = [CPListSection(items: [play, shuffle])]
            if !albums.isEmpty {
                sections.append(CPListSection(items: albums, header: "Albums & Playlists", sectionIndexTitle: nil))
            }
            sections.append(CPListSection(items: tracks, header: "Songs", sectionIndexTitle: nil))
            downloaded.updateSections(sections)
            loadArtwork(Array(zip(collections + songs, albums + tracks)))
        }

        // MARK: Lists

        /// Shows a library list, growing it page by page up to what CarPlay can hold.
        private func load(
            _ collection: String,
            order: LibrarySort = .default,
            into template: CPListTemplate
        ) async {
            guard model.connection == .connected else {
                show(order.sorted(model.cachedLibraryItems(collection)).filter(model.canPlay), in: template)
                explainEmpty(template, signedIn: model.hasSavedSession && !model.needsSignIn)
                return
            }
            let pager = MediaPager()
            pager.reset(.library(collection: collection, search: "", order: order.orderKey(for: collection)))
            if template.itemCount == 0 {
                showLoading(template)
            }
            while pager.hasMore, pager.items.count < Self.maximumItems, !Task.isCancelled {
                let count = pager.items.count
                await model.loadLibraryPage(pager)
                guard pager.items.count > count else { break }
                show(pager.items, in: template, pager: collection == "tracks" ? pager : nil)
            }
            guard !Task.isCancelled, pager.items.isEmpty else { return }
            show([], in: template)
            showMessage(pager.error == nil ? "Nothing Here Yet" : "Couldn’t Load", detail: pager.error, in: template)
        }

        private func show(_ items: [MediaItem], in template: CPListTemplate, pager: MediaPager? = nil) {
            let shown = Array(items.prefix(Self.maximumItems - 2))
            let songs = items.filter { $0.kind == "track" }
            let rows = shown.map { item in
                let row = listItem(for: item, in: songs)
                if let pager, let index = songs.firstIndex(where: { $0.id == item.id }) {
                    // The rest of the library follows the chosen song.
                    row.handler = playing { await $0.model.playLibrary(pager, at: index) }
                }
                return row
            }
            var sections: [CPListSection] = []
            if let pager, !rows.isEmpty {
                sections.append(CPListSection(items: [
                    action("Play", symbol: "play.fill") { await $0.model.playLibrary(pager) },
                    action("Shuffle", symbol: "shuffle") { await $0.model.playLibrary(pager, shuffled: true) },
                ]))
            }
            sections.append(CPListSection(items: rows))
            template.updateSections(rows.isEmpty ? [] : sections)
            loadArtwork(Array(zip(shown, rows)))
        }

        /// Opens an album, playlist, or artist, and plays anything else.
        private func open(_ item: MediaItem, in songs: [MediaItem], completion: @escaping () -> Void) {
            guard item.isCollection || item.kind == "artist" else {
                playing { controller in
                    if let index = songs.firstIndex(where: { $0.id == item.id }), songs.count > 1 {
                        await controller.model.play(songs, at: index)
                    } else {
                        await controller.model.play(item)
                    }
                }(nil, completion)
                return
            }
            let template = CPListTemplate(title: item.name, sections: [])
            showLoading(template)
            push(template, completion: completion)
            run { [weak self, weak template] in
                guard let self, let template else { return }
                do {
                    if item.kind == "artist" {
                        try await showArtist(item, in: template)
                    } else {
                        try await showSongs(of: item, in: template)
                    }
                } catch is CancellationError {} catch {
                    showMessage("Couldn’t Load", detail: error.localizedDescription, in: template)
                }
            }
        }

        private func showSongs(of item: MediaItem, in template: CPListTemplate) async throws {
            let songs = try await model.collectionTracks(item)
            let rows = songs.prefix(Self.maximumItems - 2).enumerated().map { index, song in
                let row = listItem(for: song, in: songs)
                row.handler = playing { await $0.model.play(songs, at: index, in: item) }
                return row
            }
            guard !rows.isEmpty else {
                showMessage("No Songs", detail: nil, in: template); return
            }
            template.updateSections([CPListSection(items: playActions(for: item)), CPListSection(items: rows)])
            if item.kind != "album" {
                loadArtwork(Array(zip(songs, rows)))
            }
        }

        private func showArtist(_ artist: MediaItem, in template: CPListTemplate) async throws {
            let (songs, albums) = try await model.artistContent(artist)
            var sections = [CPListSection(items: playActions(for: artist))]
            let top = Array(songs.prefix(10))
            let songRows = top.map { listItem(for: $0, in: top) }
            let albumRows = albums.prefix(Self.maximumItems - 12).map { album in
                let row = listItem(for: album, in: [])
                row.setDetailText(album.year.map(String.init))
                return row
            }
            if !songRows.isEmpty {
                sections.append(CPListSection(items: songRows, header: "Top Songs", sectionIndexTitle: nil))
            }
            if !albumRows.isEmpty {
                sections.append(CPListSection(items: albumRows, header: "Albums", sectionIndexTitle: nil))
            }
            template.updateSections(sections)
            loadArtwork(Array(zip(top, songRows)) + Array(zip(albums, albumRows)))
        }

        private func playActions(for item: MediaItem) -> [CPListItem] {
            [
                action("Play", symbol: "play.fill") { await $0.model.play(item, shuffled: false) },
                action("Shuffle", symbol: "shuffle") { await $0.model.play(item, shuffled: true) },
            ]
        }

        private func showLoading(_ template: CPListTemplate) {
            template.showsSpinnerWhileEmpty = true
            template.emptyViewTitleVariants = ["Loading…"]
            template.emptyViewSubtitleVariants = []
        }

        private func showMessage(_ title: String, detail: String?, in template: CPListTemplate) {
            template.showsSpinnerWhileEmpty = false
            template.emptyViewTitleVariants = [title]
            template.emptyViewSubtitleVariants = detail.map { [$0] } ?? []
        }

        // MARK: Rows

        private func listItem(for item: MediaItem, in songs: [MediaItem]) -> CPListItem {
            let row = CPListItem(
                text: item.name, detailText: item.subtitle,
                image: Self.placeholder(for: item, size: CPListItem.maximumImageSize)
            )
            row.userInfo = item.uri
            row.playingIndicatorLocation = .trailing
            if item.isCollection || item.kind == "artist" {
                row.accessoryType = .disclosureIndicator
            } else {
                row.isPlaying = item.uri == playingURI
            }
            row.isEnabled = model.canPlay(item)
            row.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                open(item, in: songs, completion: completion)
            }
            return row
        }

        private func action(
            _ title: String, symbol: String, _ play: @escaping @MainActor (CarPlayController) async -> Void
        ) -> CPListItem {
            let row = CPListItem(text: title, detailText: nil, image: UIImage(systemName: symbol))
            row.handler = playing(play)
            return row
        }

        /// Starts music on This Device, then shows Now Playing or what went wrong.
        private func playing(
            _ play: @escaping @MainActor (CarPlayController) async -> Void
        ) -> (((any CPSelectableListItem)?, @escaping () -> Void) -> Void) {
            { [weak self] _, completion in
                guard let self else { completion(); return }
                // The car plays this iPhone, whichever speaker was last chosen in the app.
                model.selectedPlayerID = DevicePlaybackQueue.playerID
                model.error = nil
                run { [weak self] in
                    guard let self else { completion(); return }
                    await play(self)
                    completion()
                    if let error = model.error {
                        model.error = nil
                        present(error)
                    } else {
                        push(CPNowPlayingTemplate.shared)
                    }
                }
            }
        }

        private func present(_ message: String) {
            let dismiss = CPAlertAction(title: "OK", style: .cancel) { [weak self] _ in
                self?.interface.dismissTemplate(animated: true, completion: nil)
            }
            interface.presentTemplate(
                CPAlertTemplate(titleVariants: [message], actions: [dismiss]), animated: true, completion: nil
            )
        }

        /// Pushing past the system's depth limit raises an exception, so start again from the tabs.
        private func push(_ template: CPTemplate, completion: (() -> Void)? = nil) {
            guard connected, interface.topTemplate !== template else { completion?(); return }
            if interface.templates.contains(where: { $0 === template }) {
                interface.pop(to: template, animated: true) { _, _ in completion?() }
            } else if interface.templates.count >= Self.maximumDepth {
                interface.popToRootTemplate(animated: false) { [weak self] _, _ in
                    self?.interface.pushTemplate(template, animated: true) { _, _ in completion?() }
                }
            } else {
                interface.pushTemplate(template, animated: true) { _, _ in completion?() }
            }
        }

        // MARK: Artwork

        private func loadArtwork(_ rows: [(MediaItem, CPListItem)]) {
            run { [weak self] in
                for (item, row) in rows {
                    guard !Task.isCancelled else { return }
                    guard let image = await self?.artwork(for: item, size: CPListItem.maximumImageSize)
                    else { continue }
                    row.setImage(image)
                }
            }
        }

        private func artwork(for item: MediaItem, size: CGSize) async -> UIImage? {
            let scale = max(1, interface.carTraitCollection.displayScale)
            let pixels = MediaItem.thumbnailSize(Int(size.width * scale))
            guard let url = model.artworkURL(for: item, pixels: pixels),
                  let image = await ArtworkLoader.shared.image(url, pixels: pixels) else { return nil }
            let artwork = UIImage(cgImage: image, scale: scale, orientation: .up)
            guard item.kind == "artist" else { return artwork }
            // Artists are round, as in the app.
            return UIGraphicsImageRenderer(size: artwork.size).image { _ in
                let bounds = CGRect(origin: .zero, size: artwork.size)
                UIBezierPath(ovalIn: bounds).addClip()
                artwork.draw(in: bounds)
            }
        }

        private static func placeholder(for item: MediaItem, size: CGSize) -> UIImage {
            let name = switch item.kind {
            case "playlist": "music.note.list"
            case "artist": "music.mic"
            case "radio": "dot.radiowaves.left.and.right"
            default: "music.note"
            }
            return UIGraphicsImageRenderer(size: size).image { context in
                UIColor.systemGray5.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                let configuration = UIImage.SymbolConfiguration(pointSize: size.height * 0.36)
                let symbol = UIImage(systemName: name, withConfiguration: configuration)?
                    .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
                symbol?.draw(at: CGPoint(
                    x: (size.width - (symbol?.size.width ?? 0)) / 2,
                    y: (size.height - (symbol?.size.height ?? 0)) / 2
                ))
            }
        }

        // MARK: Now Playing

        private var playingURI: String? {
            model.localQueue?.current?.uri
        }

        private struct PlaybackState: Equatable {
            let uri: String?
            let shuffle: Bool
            let repeatMode: String
            let favorite: Bool
            let connected: Bool
        }

        private var shownPlayback: PlaybackState?

        private func showPlayback() {
            let queue = model.localQueue
            let state = PlaybackState(
                uri: queue?.current?.uri,
                shuffle: queue?.shuffle == true,
                repeatMode: queue?.repeatMode ?? "off",
                favorite: queue?.current.map { model.resolvedMedia($0).isFavorite } == true,
                connected: model.connection == .connected
            )
            guard state != shownPlayback else { return }
            shownPlayback = state
            let lists = [home, playlists, downloaded] + interface.templates.compactMap { $0 as? CPListTemplate }
            for case let row as CPListItem in lists.flatMap(\.sections).flatMap(\.items) where row.userInfo is String {
                let playing = row.accessoryType == .none && row.userInfo as? String == state.uri
                if row.isPlaying != playing {
                    row.isPlaying = playing
                }
            }
            let shuffle = CPNowPlayingShuffleButton { [weak self] _ in
                self?.send("shuffle", ["shuffle_enabled": .bool(!state.shuffle)])
            }
            shuffle.isSelected = state.shuffle
            let next = ["off": "all", "all": "one"][state.repeatMode] ?? "off"
            let repeats = CPNowPlayingRepeatButton { [weak self] _ in
                self?.send("repeat", ["repeat_mode": .string(next)])
            }
            repeats.isSelected = state.repeatMode != "off"
            var buttons: [CPNowPlayingButton] = [shuffle, repeats]
            if let item = queue?.current, !item.isExternal,
               let star = UIImage(systemName: state.favorite ? "star.fill" : "star")
            {
                let favorite = CPNowPlayingImageButton(image: star) { [weak self] _ in
                    self?.run { [weak self] in await self?.model.toggleFavorite(item) }
                }
                favorite.isSelected = state.favorite
                favorite.isEnabled = state.connected
                buttons.append(favorite)
            }
            CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)
            if interface.topTemplate === upNext {
                showUpNext()
            }
        }

        private func send(_ command: String, _ arguments: [String: JSONValue]) {
            guard let id = model.localQueue?.id else { return }
            run { [model] in await model.queueCommand(command, args: arguments, queueID: id) }
        }

        private func showUpNext() {
            let entries = Array(model.localUpcomingItems.prefix(Self.maximumItems))
            let rows = entries.map { entry in
                let row = listItem(for: entry.media, in: [])
                row.isPlaying = false
                row.handler = { [weak self] _, completion in
                    self?.send("play_index", ["index": .string(entry.id)])
                    completion()
                }
                return row
            }
            showMessage("Nothing Up Next", detail: nil, in: upNext)
            upNext.updateSections(rows.isEmpty ? [] : [CPListSection(items: rows)])
            loadArtwork(Array(zip(entries.map(\.media), rows)))
        }
    }

    extension CarPlayController: @MainActor CPNowPlayingTemplateObserver {
        func nowPlayingTemplateUpNextButtonTapped(_: CPNowPlayingTemplate) {
            run { [weak self] in
                guard let self else { return }
                if !model.usesIndependentPlayback {
                    model.selectedPlayerID = DevicePlaybackQueue.playerID
                    await model.loadQueueItems()
                }
                showUpNext()
                push(upNext)
            }
        }

        func nowPlayingTemplateAlbumArtistButtonTapped(_: CPNowPlayingTemplate) {
            guard let item = model.localQueue?.current, let page = item.album ?? item.primaryArtist else { return }
            open(page, in: []) {}
        }
    }
#endif
