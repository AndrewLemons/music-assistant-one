import Foundation
import MusicAssistantCore
import Network
import Observation
#if os(iOS)
    import UIKit
#endif

@MainActor @Observable
final class AppModel {
    /// One model for every window and CarPlay, which can run without any window.
    static let shared = AppModel()

    enum Connection: Equatable { case disconnected, connecting, connected, reconnecting }
    var connection: Connection = .disconnected {
        didSet { deviceAudio.online = connection == .connected }
    }

    /// The address in use, which can be the away address.
    private(set) var server: ServerAddress?
    /// The signed-in server as saved on this device.
    private(set) var saved: SavedServer?
    /// The server no longer accepts the saved sign-in. Downloads keep playing until the person
    /// signs in again, and nothing local is lost.
    private(set) var needsSignIn = false
    /// Presents signing in again.
    var showSignIn = false
    var serverName = "Music Assistant"
    var serverVersion = ""
    private(set) var connectionError: String?
    var error: String? {
        didSet {
            // Presenting the root alert over a sheet can replace its presentation.
            // Playback errors belong to the existing surface and must retain it.
            if let error, showNowPlaying || showPlayers {
                showNotice(error)
                self.error = nil
            }
        }
    }

    private var confirmedPlayers: [Player] = []
    let volumeControl = VolumeControl()
    private var selectLocalWhenReady = false
    private var resettingAudio = false
    var players: [Player] {
        get { confirmedPlayers.map { player in
            guard let volume = volumeControl.pending[player.id] else { return player }
            return Player(player.raw.merging(["group_volume": .number(volume)]))
        } }
        set { confirmedPlayers = newValue }
    }

    var selectedPlayerID: String? {
        didSet {
            guard oldValue != selectedPlayerID else { return }
            selectLocalWhenReady = false
            if !isDemo {
                UserDefaults.standard.set(selectedPlayerID, forKey: "selectedPlayerID")
            }
            queue = nil; queueItems = []; queueError = nil; queueLoading = false
            systemMedia?.update()
            selectionTask?.cancel()
            selectionTask = Task { await loadQueue() }
        }
    }

    private var confirmedQueue: PlayerQueue? {
        didSet { transport.update(confirmedQueue) }
    }

    /// Server-owned queues show transport commands before the server confirms them.
    let transport = TransportControl()
    var queue: PlayerQueue? {
        get {
            if isDeviceSelected,
               usesIndependentPlayback
            {
                return deviceAudio.state.current == nil ? nil : deviceAudio.snapshot
            }
            if isDeviceSelected {
                return transport.displayed(sendspinQueue)
            }
            return transport.displayed(confirmedQueue, fallbackID: selectedPlayerID)
        }
        set { confirmedQueue = newValue }
    }

    private var sendspinQueue: PlayerQueue? {
        didSet { transport.update(sendspinQueue) }
    }

    var localQueue: PlayerQueue? {
        get {
            usesIndependentPlayback && deviceAudio.state.current != nil ? deviceAudio.snapshot : transport
                .displayed(sendspinQueue)
        }
        set { sendspinQueue = newValue }
    }

    private var remoteQueueItems: [QueueEntry] = []
    var queueItems: [QueueEntry] {
        get {
            isDeviceSelected && usesIndependentPlayback ? deviceAudio.state.entries
                .map(\.queueEntry) : remoteQueueItems
        }
        set { remoteQueueItems = newValue }
    }

    var queueLoading = false
    var queueError: String?
    var albums: [MediaItem] = []
    var playlists: [MediaItem] = []
    var playlistChanges = PlaylistChanges()
    var previewPlaylistSongs: [String: [MediaItem]] = [:]
    /// Playlists as edited here, until the server has finished every edit to them.
    var playlistDrafts: [String: PlaylistSongs] = [:]
    /// How many songs the server is still adding to each playlist.
    var playlistAdditions: [String: Int] = [:]
    @ObservationIgnored var playlistEdit: Task<Void, any Error>?
    @ObservationIgnored var playlistRefresh: Task<Void, Never>?
    var tracks: [MediaItem] = []
    var libraryLoading = false
    var libraryError: String?
    var searchText = ""
    static let searchKinds = ["track", "album", "artist", "playlist", "radio"]
    let searchPages = Dictionary(uniqueKeysWithValues: searchKinds.map { ($0, MediaPager(pageSize: 25)) })
    private var searchGeneration = UUID()
    private(set) var searchDebouncing = false
    private var libraryCacheTask: Task<Void, Never>?
    var librarySnapshots: [String: [MediaItem]] = [:]
    var showNowPlaying = false
    var showQueue = false
    let router = Router()
    var showPlayers = false
    var showConnection = false
    var commandInFlight = false
    private var commandRevision = UUID()
    let local = LocalPlayer()
    let deviceAudio = DeviceAudioPlayer()
    let downloads = AudioDownloads.shared
    private(set) var independentAudioAvailable = false
    private(set) var audioSupportChecked = false
    private(set) var usesIndependentPlayback = true
    private var audioSupportTask: Task<Void, Never>?
    let interruption = PlaybackInterruption()
    #if os(iOS)
        private var recoveryBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    let discovery = ServerDiscovery()
    let api = MusicAssistantClient()
    private(set) var localPlayerEnabled = UserDefaults.standard.bool(forKey: "localPlayerEnabled")
    private var localRecoveryTask: Task<Void, Never>?
    var hasSavedSession: Bool {
        server != nil && token != nil
    }

    private var token: String?
    private let networkMonitor = NWPathMonitor()
    private var eventTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var queueRefreshTask: Task<Void, Never>?
    var generation = UUID()
    private(set) var isDemo = false
    private var systemMedia: SystemMedia?

    var selectedPlayer: Player? {
        if isDeviceSelected {
            return Player(.object([
                "player_id": .string(DevicePlaybackQueue.playerID),
                "name": .string("This Device"),
                "available": .bool(true),
                "provider": .string("one"),
            ]))
        }
        return players.first { $0.id == selectedPlayerID }
    }

    var availablePlayers: [Player] {
        players.filter { $0.isVisiblePlaybackTarget(localPlayerID: local.clientID) }
    }

    /// Transport controls stay enabled while commands are in flight; they queue and show at once.
    var canControl: Bool {
        !isDemo && (isDeviceSelected && usesIndependentPlayback ||
            connection == .connected && selectedPlayer?.available == true)
    }

    var current: MediaItem? {
        queue?.current
    }

    func start() async {
        guard systemMedia == nil else { return }
        systemMedia = SystemMedia(model: self)
        configureTransport()
        deviceAudio.onChange = { [weak self] in self?.systemMedia?.update() }
        deviceAudio.onPlaybackFailure = { [weak self] in self?.checkAudioSupport(force: true) }
        deviceAudio.onListened = { [weak self] media, seconds in
            Task { await self?.reportListen(media, seconds: seconds) }
        }
        local.shouldDeactivateAudioSession = { [weak self] in self?.deviceAudio.wantsPlayback != true }
        local.onStreamStarted = { [weak self] in
            guard let self else { return }
            deviceAudio.pause()
            usesIndependentPlayback = false
            Task { await self.loadQueue() }
        }
        local.onPlaybackFailure = { [weak self] in
            guard let self, !interruption.isInterrupted else { return }
            beginRecoveryTime()
        }
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                self.deviceAudio.online = reachable && self.connection == .connected
                guard reachable, self.connection == .reconnecting else { return }
                self.retryConnection()
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "MusicAssistant.connectivity"))
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            loadDemo()
            return
        }
        eventTask = Task { [weak self, api] in
            for await event in api.events {
                guard let self else { return }
                handle(event)
            }
        }
        guard !ProcessInfo.processInfo.arguments.contains("--onboarding"),
              var saved = SavedServer.load() else { return }
        do {
            if let token = try CredentialStore.token(for: saved.address) {
                if saved.account == nil {
                    // Saved by an earlier version, which only created short sign-in sessions.
                    saved.ownsToken = AccessToken(token)?.isLongLived == false
                }
                self.saved = saved; server = saved.address; self.token = token
                selectedPlayerID = UserDefaults.standard.string(forKey: "selectedPlayerID")
                restoreLibrary(); restoreHome()
                await configureDeviceAudio()
                do { try await connect(to: saved, token: token) }
                catch {
                    guard hasSavedSession else { return }
                    connectionFailed(error)
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    /// Signs in for the first time, or again. Signing in again to the same account keeps its
    /// queue, downloads, and settings, whatever its address or password is now.
    func signIn(address input: String, username: String, password: String, accessToken: String) async throws {
        let accessToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        reconnectTask?.cancel(); reconnectTask = nil
        connection = .connecting
        do {
            let (address, info) = try await MusicAssistantClient.locate(input)
            guard info["onboard_done"].bool != false else {
                throw MAError.message("This server isn’t set up yet. Open \(address.baseURL.absoluteString) to finish.")
            }
            let token = accessToken.isEmpty ? try await MusicAssistantClient.login(
                server: address,
                username: username,
                password: password
            ) : accessToken
            var target = SavedServer(address: address, ownsToken: accessToken.isEmpty)
            target.username = accessToken.isEmpty ? username : nil
            if let saved, saved.account == nil || saved.account?.serverID == info["server_id"].string {
                if saved.awayAddress == address {
                    // Signed in away from home; the usual address is still the usual address.
                    target.address = saved.address
                    target.awayAddress = address
                } else {
                    target.awayAddress = saved.awayAddress
                }
            }
            try await connect(to: target, token: token)
            showSignIn = false
        } catch {
            await api.disconnect()
            // Returning to an expired session keeps offline music available.
            connection = hasSavedSession ? .reconnecting : .disconnected
            scheduleReconnect()
            if (error as? MAError)?.isSignInRequired == true {
                throw MAError.message("The server didn’t accept this access token. It may have expired.")
            }
            throw error
        }
    }

    private struct Session {
        let address: ServerAddress
        let token: String
        let info: JSONValue
    }

    /// Opens a control session at the first address that answers.
    private func openSession(_ target: SavedServer, token: String) async throws -> Session {
        var failure: (any Error)?
        for (index, address) in target.addresses.enumerated() {
            do {
                if index < target.addresses.count - 1 {
                    // Away from home, a private address usually never answers. Find out quickly.
                    _ = try await MusicAssistantClient.info(server: address, timeout: 3)
                }
                let info = try await api.connect(server: address, token: token, serverID: target.account?.serverID)
                return try await renewing(Session(address: address, token: token, info: info), for: target)
            } catch let error as MAError where error.isSignInRequired {
                throw error
            } catch {
                try Task.checkCancellation()
                failure = failure ?? error
            }
        }
        throw failure ?? MAError.message("Couldn’t reach your server.")
    }

    /// Replaces a sign-in that is going to expire with a one-year token, so the app stays signed in
    /// as long as it is used now and then. Without permission for one, the sign-in is kept.
    private func renewing(_ session: Session, for target: SavedServer) async throws -> Session {
        guard target.ownsToken, renewalFailedFor != session.token,
              let old = AccessToken(session.token), old.needsRenewal() else { return session }
        #if os(iOS)
            let device = UIDevice.current.name
        #else
            let device = Host.current().localizedName ?? "Mac"
        #endif
        guard let token = try? await api.command("auth/token/create", args: [
            "name": .string("Music Assistant One · \(device)"),
        ]).string, !token.isEmpty else {
            renewalFailedFor = session.token
            return session
        }
        let info = try await api.connect(server: session.address, token: token, serverID: target.account?.serverID)
        if let id = old.id {
            _ = try? await api.command("auth/token/revoke", args: ["token_id": .string(id)])
        }
        return Session(address: session.address, token: token, info: info)
    }

    /// A token that couldn't be renewed, such as a guest's. Don't ask again on every reconnection.
    private var renewalFailedFor: String?

    /// Makes an open session the current one, and remembers it.
    private func adopt(_ session: Session, for target: SavedServer) throws {
        var target = target
        target.account = ServerAccount(session: session.info) ?? target.account
        if session.token != token || target.addresses != saved?.addresses || needsSignIn {
            for address in target.addresses {
                try CredentialStore.save(session.token, for: address)
            }
        }
        if target != saved {
            let previous = saved
            target.save()
            saved = target
            if let previous {
                moveSavedData(from: previous, to: target)
            }
        }
        server = session.address; token = session.token
        serverName = session.info["name"].string ?? "Music Assistant"
        serverVersion = session.info["server_version"].string ?? ""
        connectionError = nil
        needsSignIn = false
    }

    private func connect(to target: SavedServer, token: String) async throws {
        connection = .connecting
        let attempt = generation
        let session = try await openSession(target, token: token)
        guard attempt == generation else { throw CancellationError() }
        if let known = saved?.account, let account = ServerAccount(session: session.info), account != known {
            // Someone else, or another server. Their downloads stay for when they sign in again.
            await disconnect(forget: true, keepingDownloads: true)
            try await connect(to: target, token: session.token)
            return
        }
        do { try adopt(session, for: target) }
        catch { await api.disconnect(); connection = .disconnected; throw error }
        localRecoveryTask?.cancel(); localRecoveryTask = nil
        // A task from the previous generation ends itself, and would block new ones if kept.
        reconnectTask?.cancel(); reconnectTask = nil
        generation = UUID()
        connection = .connected
        showConnection = false
        error = nil
        selectedPlayerID = UserDefaults.standard.string(forKey: "selectedPlayerID") ?? DevicePlaybackQueue.playerID
        await configureDeviceAudio()
        checkAudioSupport()
        ensureLocalPlayer()
        do {
            try await refreshPlayers()
            async let queue: Void = loadQueue()
            async let library: Void = loadLibrary()
            async let home: Void = loadHome()
            _ = await (queue, library, home)
        } catch { scheduleReconnect() }
    }

    enum AddressCheck: Equatable {
        /// The signed-in server answered here.
        case verified(ServerAddress)
        /// Nothing answered. The address can still be right, such as when away from home.
        case unreachable(ServerAddress, reason: String)
        /// Another server answered. Using it means signing in to it.
        case different(ServerAddress, name: String)
    }

    /// Finds out which server answers at an address before saving it.
    func checkAddress(_ input: String) async throws -> AddressCheck {
        let typed = try ServerAddress(input)
        do {
            let (address, info) = try await MusicAssistantClient.locate(input)
            if let known = saved?.account?.serverID, let answered = info["server_id"].string, answered != known {
                return .different(address, name: info["name"].string ?? "Music Assistant")
            }
            return .verified(address)
        } catch let error as URLError {
            return .unreachable(typed, reason: error.localizedDescription)
        }
    }

    /// Changes where the signed-in server is found, keeping the sign-in and everything local.
    func updateAddresses(_ address: ServerAddress, away: ServerAddress?) throws {
        guard let saved, let token else { return }
        var updated = saved
        updated.address = address
        updated.awayAddress = away == address ? nil : away
        guard updated != saved else { return }
        for address in updated.addresses {
            try CredentialStore.save(token, for: address)
        }
        updated.save()
        self.saved = updated
        moveSavedData(from: saved, to: updated)
        // A working connection continues unless its own address was replaced.
        guard connection != .connected || server.map({ !updated.addresses.contains($0) }) ?? true else { return }
        reconnectTask?.cancel(); reconnectTask = nil
        needsSignIn = false
        scheduleReconnect(immediate: true)
    }

    /// The offline library and token are stored by address; keep them with the server.
    private func moveSavedData(from old: SavedServer, to new: SavedServer) {
        for address in old.addresses where !new.addresses.contains(address) {
            try? CredentialStore.delete(for: address)
        }
        guard new.address != old.address else { return }
        let defaults = UserDefaults.standard
        for prefix in [Self.libraryCachePrefix, Self.homeCachePrefix] {
            let key = prefix + old.address.baseURL.absoluteString
            if let data = defaults.data(forKey: key) {
                defaults.set(data, forKey: prefix + new.address.baseURL.absoluteString)
            }
            defaults.removeObject(forKey: key)
        }
    }

    private func connectionFailed(_ error: any Error) {
        connectionError = error.localizedDescription
        connection = .reconnecting
        if (error as? MAError)?.isSignInRequired == true {
            signInExpired()
        } else {
            scheduleReconnect()
        }
    }

    /// Retrying can't help, so ask once instead. Anything open stays open.
    private func signInExpired() {
        guard !needsSignIn else { return }
        needsSignIn = true
        systemMedia?.update()
        showSignIn = !showNowPlaying && !showPlayers && !showConnection
    }

    func disconnect(forget: Bool = false, keepingDownloads: Bool = false) async {
        if forget, saved?.ownsToken == true, connection == .connected {
            // Best effort: signing out must also work when the server doesn't answer.
            let revoke = Task { [api] in _ = try? await api.command("auth/logout") }
            let limit = Task { try? await Task.sleep(for: .seconds(3)); revoke.cancel() }
            await revoke.value
            limit.cancel()
        }
        generation = UUID()
        audioSupportTask?.cancel(); audioSupportTask = nil
        deviceAudio.stop(clear: true)
        await deviceAudio.flushPersistence()
        if forget, !keepingDownloads {
            do { try await downloads.erase() } catch { self.error = error.localizedDescription }
        } else {
            await downloads.close()
        }
        independentAudioAvailable = false; audioSupportChecked = false
        interruption.reset()
        endRecoveryTime()
        transport.cancel(); volumeControl.cancel(); commandInFlight = false
        skipWindow = nil; skipWindowTask?.cancel(); skipWindowTask = nil
        startRequest = nil; startingVisibly = false
        selectLocalWhenReady = false
        libraryLoading = false
        searchGeneration = UUID()
        searchDebouncing = false
        for page in searchPages.values {
            page.reset()
        }
        libraryCacheTask?.cancel(); libraryCacheTask = nil
        listTask?.cancel(); listTask = nil
        reconnectTask?.cancel(); reconnectTask = nil
        localRecoveryTask?.cancel(); localRecoveryTask = nil
        selectionTask?.cancel(); queueRefreshTask?.cancel()
        connection = .disconnected
        await api.disconnect()
        await local.stop()
        systemMedia?.clear()
        #if os(iOS)
            RemoteSharedValue.eraseAll()
        #endif
        if forget, let saved {
            for address in saved.addresses {
                do { try CredentialStore.delete(for: address) }
                catch { self.error = error.localizedDescription }
            }
            SavedServer.erase()
            for key in [libraryCacheKey, homeCacheKey].compactMap(\.self) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        saved = nil; needsSignIn = false; showSignIn = false; renewalFailedFor = nil; connectionError = nil
        token = nil; server = nil; players = []; queue = nil; localQueue = nil; queueItems = []; selectedPlayerID = nil
        albums = []; playlists = []; tracks = []; searchText = ""; homeShelves = []
        mediaOverrides = [:]
        librarySnapshots = [:]
        playlistEdit?.cancel(); playlistEdit = nil
        playlistRefresh?.cancel(); playlistRefresh = nil
        playlistChanges = PlaylistChanges(); previewPlaylistSongs = [:]
        playlistDrafts = [:]; playlistAdditions = [:]
        isDemo = false
        showNowPlaying = false; showPlayers = false
    }

    func eraseLocalData() async throws {
        deviceAudio.stop(clear: true)
        await deviceAudio.flushPersistence()
        try await downloads.erase(allScopes: true)
        await disconnect()
        try CredentialStore.deleteAll()
        try await local.eraseStoredIdentity()
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix(Self.libraryCachePrefix) || key.hasPrefix(Self.homeCachePrefix)
        {
            defaults.removeObject(forKey: key)
        }
        downloads.allowCellular = false
        SavedServer.erase()
        for key in ["selectedPlayerID", "localPlayerEnabled", "downloadOverCellular"] {
            defaults.removeObject(forKey: key)
        }
        localPlayerEnabled = false
    }

    func refreshPlayers() async throws {
        guard !isDemo else { return }
        let epoch = generation
        let result = try await api.command("players/all")
        guard epoch == generation, connection == .connected else { return }
        players = result.array.map(Player.init)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        reconcileDeviceRoute()
        if selectLocalWhenReady, local.isConnected, let player = localPlaybackPlayer, player.available {
            selectedPlayerID = DevicePlaybackQueue.playerID
            selectLocalWhenReady = false
        }
        // Never silently switch playback to another room after the selected player disappears.
        if selectedPlayerID == nil, !selectLocalWhenReady {
            selectedPlayerID = DevicePlaybackQueue.playerID
        }
    }

    func loadLibrary() async {
        guard connection == .connected, !isDemo, !libraryLoading else { return }
        libraryLoading = true; libraryError = nil
        let epoch = generation
        defer {
            if generation == epoch {
                libraryLoading = false
            }
        }
        do {
            async let a = api.command(
                "music/albums/library_items",
                args: ["limit": .number(100), "order_by": .string("timestamp_added_desc")]
            )
            async let p = api.command("music/playlists/library_items", args: ["limit": .number(100)])
            async let t = api.command("music/tracks/library_items", args: ["limit": .number(100)])
            let (albumData, playlistData, trackData) = try await (a, p, t)
            guard epoch == generation else { return }
            albums = Self.items(albumData); playlists = Self.items(playlistData); tracks = Self.items(trackData)
            for (collection, items) in [("albums", albums), ("playlists", playlists), ("tracks", tracks)] {
                librarySnapshots[collection] = Self.cachedItems(items, adding: librarySnapshots[collection] ?? [])
            }
            saveLibrary()
        } catch {
            if epoch == generation {
                libraryError = error.localizedDescription
            }
        }
    }

    func search() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attempt = UUID()
        searchGeneration = attempt
        searchDebouncing = true
        defer {
            if searchGeneration == attempt {
                searchDebouncing = false
            }
        }
        for kind in Self.searchKinds {
            searchPages[kind]?.reset(query.isEmpty ? nil : .search(query: query, kind: kind))
        }
        guard !query.isEmpty else { return }
        if connection != .connected || isDemo {
            let matches = ["albums", "playlists", "tracks"].flatMap { cachedLibraryItems($0) }
                .filter { ($0.name + " " + $0.subtitle).localizedCaseInsensitiveContains(query) }
            for kind in Self.searchKinds {
                searchPages[kind]?.reset(cached: matches.filter { $0.kind == kind })
            }
            return
        }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard searchGeneration == attempt else { return }
        searchDebouncing = false
        await withTaskGroup(of: Void.self) { group in
            for kind in Self.searchKinds {
                group.addTask { await self.loadSearchPage(kind) }
            }
        }
    }

    func loadSearchPage(_ kind: String) async {
        guard connection == .connected, !isDemo, !searchDebouncing, let page = searchPages[kind],
              page.request == .search(query: searchText.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind)
        else { return }
        await page.loadNext { request, offset, limit in
            try await self.fetchMediaPage(request, offset: offset, limit: limit)
        }
    }

    func loadLibraryPage(_ page: MediaPager) async {
        guard connection == .connected, !isDemo, !page.isLoading, page.hasMore else { return }
        let epoch = generation
        let request = page.request
        await page.loadNext { request, offset, limit in
            try await self.fetchMediaPage(request, offset: offset, limit: limit)
        }
        guard epoch == generation, connection == .connected, page.request == request, page.error == nil,
              case let .library(
                  collection,
                  query,
                  _
              ) = page.request, query.isEmpty else { return }
        // Keep a bounded offline snapshot; scrolling itself has no item cap.
        librarySnapshots[collection] = Self.cachedItems(
            cachedLibraryItems(collection),
            adding: Array(page.items.prefix(500))
        )
        libraryCacheTask?.cancel()
        libraryCacheTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.saveLibrary()
        }
    }

    func cachedLibraryItems(_ collection: String) -> [MediaItem] {
        if let snapshot = librarySnapshots[collection] {
            return snapshot
        }
        switch collection {
        case "albums": return albums
        case "playlists": return playlists
        case "tracks": return tracks
        default: return []
        }
    }

    private static func cachedItems(_ existing: [MediaItem], adding items: [MediaItem]) -> [MediaItem] {
        var ids = Set<String>()
        return Array((existing + items).lazy.filter { ids.insert($0.id).inserted }.prefix(500))
    }

    func fetchMediaPage(_ request: MediaPageRequest, offset: Int, limit: Int) async throws -> [MediaItem] {
        let epoch = generation
        guard connection == .connected else { throw CancellationError() }
        let result = try await api.command(request.command, args: request.arguments(offset: offset, limit: limit))
        try Task.checkCancellation()
        guard epoch == generation, connection == .connected else { throw CancellationError() }
        return request.items(in: result)
    }

    private var queueEventRevisions: [String: Int] = [:]

    func loadQueue() async {
        guard connection == .connected, !isDemo, let selection = selectedPlayerID else { return }
        if isDeviceSelected {
            await loadLocalQueue()
            systemMedia?.update()
            refreshSkipWindow()
            return
        }
        let id = selection
        let epoch = generation
        let revisions = queueEventRevisions
        do {
            let result = try await api.command("player_queues/get_active_queue", args: ["player_id": .string(id)])
            guard id == selectedPlayerID, epoch == generation, !Task.isCancelled else { return }
            let queueID = result["queue_id"].string ?? ""
            if revisions[queueID] == queueEventRevisions[queueID] {
                let snapshot = result == .null ? selectedPlayer?.externalPlayback?.raw : result
                queue = snapshot.map { confirmedQueue?.receiving($0) ?? PlayerQueue($0) }
            }
            await loadLocalQueue()
            guard id == selectedPlayerID, epoch == generation, !Task.isCancelled else { return }
            systemMedia?.update()
            refreshSkipWindow()
        } catch is CancellationError {}
        catch {
            if id == selectedPlayerID, epoch == generation {
                self.error = error.localizedDescription
            }
        }
    }

    private func loadLocalQueue() async {
        guard local.isConnected, let id = localPlaybackPlayer?.id else { localQueue = nil; return }
        if id == selectedPlayerID, !isDeviceSelected {
            sendspinQueue = confirmedQueue; return
        }
        let epoch = generation
        let revisions = queueEventRevisions
        do {
            let result = try await api.command("player_queues/get_active_queue", args: ["player_id": .string(id)])
            let queueID = result["queue_id"].string ?? ""
            guard epoch == generation, local.isConnected,
                  revisions[queueID] == queueEventRevisions[queueID] else { return }
            localQueue = result == .null ? nil : sendspinQueue?.receiving(result) ?? PlayerQueue(result)
        } catch { localQueue = nil }
    }

    func localPlayback(_ command: String) async {
        interruption.cancelResume()
        if usesIndependentPlayback {
            await devicePlayback(command); return
        }
        guard let id = localPlaybackPlayer?.id else { return }
        do {
            if command == "play" {
                try await local.activateAudioSession()
            }
            _ = try await api.command("players/cmd/\(command)", args: ["player_id": .string(id)])
            await loadQueue()
        } catch { self.error = error.localizedDescription }
    }

    func stopLocalPlayer() async {
        interruption.reset()
        endRecoveryTime()
        selectLocalWhenReady = false
        localPlayerEnabled = false
        if !isDemo {
            UserDefaults.standard.set(false, forKey: "localPlayerEnabled")
        }
        localRecoveryTask?.cancel(); localRecoveryTask = nil
        await local.stop()
        sendspinQueue = nil
        systemMedia?.update()
    }

    var queueEditing = false
    private var queueItemsRevision = UUID()
    private var queueReloadRequested = false

    var upcomingQueueItems: [QueueEntry] {
        QueueOrder.upcoming(
            queueItems,
            currentID: queue?.raw["current_item"]["queue_item_id"].string,
            currentIndex: queue?.raw["current_index"].double.map(Int.init)
        )
    }

    /// What plays next on this device, whichever player is selected.
    var localUpcomingItems: [QueueEntry] {
        guard usesIndependentPlayback, deviceAudio.state.current != nil else {
            return isDeviceSelected ? upcomingQueueItems : []
        }
        let snapshot = deviceAudio.snapshot
        return QueueOrder.upcoming(
            deviceAudio.state.entries.map(\.queueEntry),
            currentID: snapshot.raw["current_item"]["queue_item_id"].string,
            currentIndex: snapshot.raw["current_index"].double.map(Int.init)
        )
    }

    func loadQueueItems() async {
        if isDeviceSelected, usesIndependentPlayback {
            queueLoading = false; queueError = nil; return
        }
        guard connection == .connected, let queue, !isDemo, !queueEditing else { return }
        if queue.isExternal {
            queueItems = []; queueError = nil; return
        }
        if queueLoading {
            queueReloadRequested = true
            return
        }
        queueReloadRequested = false
        let revision = UUID()
        queueItemsRevision = revision
        let epoch = generation
        queueLoading = true
        queueError = nil
        defer {
            if queueItemsRevision == revision {
                queueLoading = false
                if queueReloadRequested {
                    queueReloadRequested = false
                    Task { await loadQueueItems() }
                }
            }
        }
        do {
            var entries: [QueueEntry] = []
            while true {
                let result = try await api.command("player_queues/items", args: [
                    "queue_id": .string(queue.id), "offset": .number(Double(entries.count)), "limit": .number(100),
                ])
                try Task.checkCancellation()
                guard self.queue?.id == queue.id, epoch == generation, queueItemsRevision == revision else { return }
                let page = (result["items"] == .null ? result.array : result["items"].array).map(QueueEntry.init)
                entries += page
                if page.count < 100 {
                    break
                }
            }
            queueItems = entries
        } catch is CancellationError {}
        catch {
            if self.queue?.id == queue.id, epoch == generation, queueItemsRevision == revision {
                queueError = error.localizedDescription
            }
        }
    }

    func moveQueueItem(_ id: String, shift: Int) async {
        if isDeviceSelected, usesIndependentPlayback {
            deviceAudio.move(id, shift: shift); return
        }
        guard !queueEditing, canControl, let queue, shift != 0,
              let index = upcomingQueueItems.firstIndex(where: { $0.id == id }),
              upcomingQueueItems.indices.contains(index + shift),
              let absolute = queueItems.firstIndex(where: { $0.id == id }) else { return }
        let epoch = generation
        let previous = queueItems
        queueEditing = true
        queueItemsRevision = UUID()
        queueLoading = false
        let moved = queueItems.remove(at: absolute)
        queueItems.insert(moved, at: absolute + shift)
        do {
            _ = try await api.command("player_queues/move_item", args: [
                "queue_id": .string(queue.id), "queue_item_id": .string(id), "pos_shift": .number(Double(shift)),
            ])
        } catch {
            if epoch == generation, self.queue?.id == queue.id {
                queueItems = previous
                self.error = error.localizedDescription
            }
        }
        queueEditing = false
        // Selection may have changed while the server saved the move.
        if epoch == generation {
            await loadQueueItems()
        }
    }

    struct HomeShelf: Identifiable, Equatable {
        let id: String
        let title: String
        let items: [MediaItem]
    }

    var homeShelves: [HomeShelf] = []
    private(set) var homeLoading = false
    private var homeLoaded = Date.distantPast

    /// Music Assistant's home rows, in its order: the defaults (such as Recently Played and
    /// Recently Added) plus rows from providers. Cached per server for an immediate launch.
    func loadHome() async {
        guard connection == .connected, !isDemo, !homeLoading else { return }
        homeLoading = true
        let epoch = generation
        defer {
            if epoch == generation {
                homeLoading = false
            }
        }
        do {
            let rows = try await api.command("music/recommendations").array
                .filter { $0["enabled_by_default"].bool != false && $0["item_id"].string != nil }
            let shelves = await withTaskGroup(of: (Int, HomeShelf?).self) { group in
                for (index, row) in rows.enumerated() {
                    group.addTask { [api] in
                        let items = try? await api.command("music/recommendations/items", args: [
                            "provider": row["provider"], "item_id": row["item_id"],
                        ])
                        let media = (items.map(Self.items) ?? [])
                            .filter { ["album", "playlist", "artist", "track", "radio"].contains($0.kind) }
                        guard !media.isEmpty else { return (index, nil) }
                        let id = (row["provider"].string ?? "") + "/" + (row["item_id"].string ?? "")
                        let title = Self.homeTitles[id] ?? row["name"].string ?? ""
                        let shown = await Self.creditingSongs(Array(media.prefix(20)), api: api)
                        return (index, HomeShelf(id: id, title: title, items: shown))
                    }
                }
                var result: [(Int, HomeShelf?)] = []
                for await shelf in group {
                    result.append(shelf)
                }
                return result.sorted { $0.0 < $1.0 }.compactMap(\.1)
            }
            guard epoch == generation else { return }
            homeShelves = shelves
            homeLoaded = .now
            saveHome()
        } catch {
            if epoch == generation, homeShelves.isEmpty {
                libraryError = error.localizedDescription
            }
        }
    }

    /// Music Assistant's built-in rows, titled as the system Music app titles its shelves.
    private nonisolated static let homeTitles = [
        "recommendations/in_progress": "Continue Listening",
        "recommendations/recently_played": "Recently Played",
        "recommendations/recently_added_albums": "Recently Added",
        "recommendations/recently_added_tracks": "Recently Added Songs",
        "recommendations/random_albums": "Albums to Revisit",
        "recommendations/random_artists": "Artists to Revisit",
        "recommendations/recent_favorite_tracks": "Recent Favorites",
        "recommendations/favorite_playlists": "Favorite Playlists",
        "recommendations/favorite_radio": "Favorite Stations",
        "recommendations/recent_artists": "Recent Artists",
        "recommendations/most_played_tracks": "Most Played",
    ]

    private static let libraryCachePrefix = "libraryCache:"
    private static let homeCachePrefix = "homeCache:"

    private var homeCacheKey: String? {
        saved.map { Self.homeCachePrefix + $0.address.baseURL.absoluteString }
    }

    private func saveHome() {
        guard let key = homeCacheKey else { return }
        let value = JSONValue.array(homeShelves.map { shelf in
            .object([
                "id": .string(shelf.id), "title": .string(shelf.title),
                "items": .array(shelf.items.map { item in
                    item.offlineMetadata.merging(["year": item.raw["year"], "album_type": item.raw["album_type"]])
                }),
            ])
        })
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func restoreHome() {
        guard let key = homeCacheKey, let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        homeShelves = value.array.map { shelf in
            HomeShelf(
                id: shelf["id"].string ?? "",
                title: shelf["title"].string ?? "",
                items: shelf["items"].array.map(MediaItem.init)
            )
        }
    }

    var mediaOverrides: [String: MediaItem] = [:]
    var libraryActionInFlight = false

    func resolvedMedia(_ item: MediaItem) -> MediaItem {
        mediaOverrides[item.uri] ?? item
    }

    func collectionTracks(_ item: MediaItem) async throws -> [MediaItem] {
        if isDemo {
            return previewPlaylistSongs[item.uri] ?? tracks
        }
        guard connection == .connected else {
            if let saved = downloads.collections.first(where: { $0.metadata["uri"].string == item.uri }) {
                return saved.tracks.map(MediaItem.init)
            }
            throw MAError.message("Connect to your server to load these songs.")
        }
        let epoch = generation
        var args: [String: JSONValue] = [
            "item_id": .string(item.itemID), "provider_instance_id_or_domain": .string(item.provider),
        ]
        if item.kind == "playlist" {
            // Every song; the server otherwise stops at 500.
            args["limit"] = .number(0)
        }
        if item.kind == "artist" {
            // An artist plays its top songs, then the rest of its songs, as in the system Music app.
            async let top = api.command("music/artists/top_tracks", args: args)
            async let all = api.command("music/artists/artist_tracks", args: args)
            let (topSongs, allSongs) = try await (Self.items(top), Self.items(all))
            guard epoch == generation else { throw CancellationError() }
            var seen = Set<String>()
            return (topSongs + allSongs).filter { seen.insert($0.uri).inserted }
        }
        let result = try await api.command(
            item.kind == "album" ? "music/albums/album_tracks" : "music/playlists/playlist_tracks",
            args: args
        )
        try Task.checkCancellation()
        guard epoch == generation else { throw CancellationError() }
        return Self.items(result)
    }

    func loadEditablePlaylistPage(_ page: MediaPager) async {
        guard !page.isLoading else { return }
        let request = page.request
        let previousCount = page.items.filter(\.isEditablePlaylist).count
        // Keep raw pages in the pager so read-only playlists still advance the wire offset.
        // Skip an empty visible page without requiring another scroll visibility transition.
        repeat {
            let offset = page.offset
            await loadLibraryPage(page)
            guard !Task.isCancelled, connection == .connected, !isDemo,
                  page.request == request, page.error == nil, page.offset > offset else { return }
        } while page.hasMore && page.items.filter(\.isEditablePlaylist).count == previousCount
    }

    func toggleFavorite(_ original: MediaItem) async {
        guard !libraryActionInFlight, connection == .connected else { return }
        if isDemo {
            error = "Connect to your server to save favorites."; return
        }
        libraryActionInFlight = true
        let epoch = generation
        defer { libraryActionInFlight = false }
        do {
            // Resolve provider results to their library identity before removing a favorite.
            let item = try await MediaItem(api.command("music/item_by_uri", args: ["uri": .string(original.uri)]))
            if item.isFavorite {
                guard item.provider == "library"
                else { throw MAError.message("This favorite is not in your library. Refresh and try again.") }
                _ = try await api.command("music/favorites/remove_item", args: [
                    "media_type": .string(item.kind), "library_item_id": .string(item.itemID),
                ])
            } else {
                _ = try await api.command("music/favorites/add_item", args: ["item": .string(original.uri)])
            }
            guard epoch == generation else { return }
            let updated = MediaItem(item.raw.merging(["favorite": .bool(!item.isFavorite)]))
            mediaOverrides[original.uri] = updated
            mediaOverrides[item.uri] = updated
        } catch {
            if epoch == generation {
                self.error = error.localizedDescription
            }
        }
    }

    func play(_ item: MediaItem, option: String = "replace") async {
        await play(item, option: option, songs: nil, start: nil, shuffle: nil)
    }

    /// Plays a song within its list: an album or playlist from that song onward, keeping the
    /// earlier songs for Previous. Without a collection, the list itself is queued.
    func play(_ songs: [MediaItem], at index: Int, in collection: MediaItem? = nil) async {
        guard songs.indices.contains(index) else { return }
        await play(collection ?? songs[index], option: "replace", songs: songs, start: index, shuffle: nil)
    }

    /// Play or Shuffle for a collection or artist. Shuffle starts on a random song.
    func play(_ item: MediaItem, shuffled: Bool) async {
        await play(item, option: "replace", songs: nil, start: nil, shuffle: shuffled)
    }

    /// Plays a library list as shown: from the top, from a chosen song, or shuffled from a random
    /// song. The songs already shown start at once (Shuffle first fetches one random page), and
    /// the rest of the list follows in the same server order and filter, up to
    /// `LibraryQueue.songLimit`. Music Assistant has no URI for a library list, so the app
    /// supplies the songs for both engines.
    func playLibrary(_ page: MediaPager, at index: Int? = nil, shuffled: Bool = false) async {
        let online = connection == .connected && !isDemo
        let request = online ? page.request : nil
        var songs = page.items
        var more = ListContinuation(request: page.hasMore ? request : nil, offset: page.offset)
        if online, let request, shuffled || songs.isEmpty {
            // Shuffle starts anywhere in the list, not only among the songs loaded so far.
            let starting = beginStart()
            let fetched = shuffled ? LibraryQueue.shuffled(request) : request
            let limit = shuffled ? LibraryQueue.shuffleSampleSize : 100
            do {
                let first = try await fetchMediaPage(fetched, offset: 0, limit: limit)
                guard startRequest == starting else { return }
                endStart(starting)
                if !first.isEmpty || songs.isEmpty {
                    songs = first
                    more = ListContinuation(request: first.count < limit ? nil : request, offset: shuffled ? 0 : limit)
                }
            } catch {
                guard startRequest == starting else { return }
                endStart(starting)
                if songs.isEmpty {
                    if !(error is CancellationError) {
                        self.error = error.localizedDescription
                    }
                    return
                }
            }
        }
        guard !songs.isEmpty else { return }
        var start = shuffled ? nil : index ?? 0
        if songs.count > LibraryQueue.songLimit {
            // A long scroll keeps a window from the chosen song.
            songs = Array(songs.dropFirst(start ?? 0).prefix(LibraryQueue.songLimit))
            start = start.map { _ in 0 }
            more = ListContinuation()
        }
        // Play is in list order; choosing a song keeps the queue's shuffle setting.
        let shuffle: Bool? = shuffled ? true : index == nil ? false : nil
        await play(songs[start ?? 0], option: "replace", songs: songs, start: start, shuffle: shuffle, then: more)
    }

    /// The rest of a list, queued after playback starts: known songs, then further pages.
    private struct ListContinuation {
        var pending: [MediaItem] = []
        var request: MediaPageRequest?
        var offset = 0
        var isEmpty: Bool {
            pending.isEmpty && request == nil
        }
    }

    /// The list still loading into the queue. A newer list replaces it.
    private var listTask: Task<Void, Never>?
    private var listGeneration = UUID()

    /// Songs a remote queue starts with; the rest are added once it plays, so it starts quickly.
    private static let remoteStartLimit = 100

    private func play(
        _ item: MediaItem,
        option: String,
        songs: [MediaItem]?,
        start: Int?,
        shuffle requested: Bool?,
        then more: ListContinuation = ListContinuation()
    ) async {
        if option == "replace" {
            listTask?.cancel(); listTask = nil
            listGeneration = UUID()
        }
        let list = listGeneration
        // As in Music Assistant, an album plays in its own order unless Shuffle is chosen.
        let shuffle = requested ?? (option == "replace" && item.kind == "album" ? false : nil)
        if let shuffle, isDeviceSelected, usesIndependentPlayback || !local.isConnected {
            deviceAudio.setShuffle(shuffle)
        }
        if await playIndependentlyIfPossible(item, option: option, songs: songs, start: start, then: more, list: list) {
            return
        }
        if isDeviceSelected, !isDemo {
            usesIndependentPlayback = false
            await startLocalPlayer()
            _ = await waitForSendspinPlayer()
            guard isDeviceSelected else { return }
            guard local.isConnected, let target = localPlaybackPlayer, target.available else {
                error = "This device is still connecting. Try again in a moment."; return
            }
        }
        guard connection == .connected, !queueEditing else { return }
        guard let selected = selectedPlayer, selected.available else { showPlayers = true; return }
        let player = isDeviceSelected ? localPlaybackPlayer ?? selected : selected
        if isDemo {
            error = "Playback is unavailable in preview mode."; return
        }
        if isLocalPlayer(player) {
            interruption.cancelResume()
        }
        let index = songs.flatMap { songs in start.flatMap { songs.indices.contains($0) ? $0 : nil } }
        // A shuffled start is unknown until the server chooses it.
        let first = songs.flatMap { songs in index.map { songs[$0] } } ??
            (item.kind == "track" && shuffle != true ? item : nil)
        var args: [String: JSONValue] = ["option": .string(option)]
        var rest = more
        if let songs, !songs.isEmpty {
            if item.isCollection {
                args["media"] = .array([.string(item.uri)])
            } else {
                // A song list has no server-side identity; queue from the chosen song, adding
                // the rest after playback starts.
                let upcoming = songs.dropFirst(index ?? 0)
                args["media"] = .array(upcoming.prefix(Self.remoteStartLimit).map { .string($0.uri) })
                rest.pending = Array(upcoming.dropFirst(Self.remoteStartLimit).prefix(LibraryQueue.songLimit))
            }
            if let index {
                // Also keeps the chosen song first when the queue shuffles.
                args["start_item"] = .string(songs[index].uri)
            }
        } else {
            args["media"] = .array([.string(item.uri)])
        }
        if let shuffle {
            args["shuffle"] = .bool(shuffle)
        }
        // Songs before the chosen one stay out of the queue; pending songs are added later.
        let queued = Set((songs ?? []).map(\.id)).subtracting(rest.pending.map(\.id))
        let request = beginStart()
        transport.start(first, target: transportTarget(player), replacing: option == "replace") {
            defer { self.endStart(request) }
            if self.isLocalPlayer(player) {
                try await self.local.activateAudioSession()
            }
            let active = try await self.api.command(
                "player_queues/get_active_queue",
                args: ["player_id": .string(player.id)]
            )
            let target = active["queue_id"].string ?? player.id
            args["queue_id"] = .string(target)
            _ = try await self.api.command("player_queues/play_media", args: args)
            self.continueList(rest, queued: queued, list: list) { batch in
                _ = try await self.api.command("player_queues/play_media", args: [
                    "queue_id": .string(target), "option": .string("add"),
                    "media": .array(batch.map { .string($0.uri) }),
                ])
            }
        }
    }

    /// Appends the rest of a list in the background. Stops when another list replaces it,
    /// the connection changes, or `deliver` throws.
    private func continueList(
        _ more: ListContinuation,
        queued: Set<String>,
        list: UUID,
        deliver: @escaping @MainActor ([MediaItem]) async throws -> Void
    ) {
        guard !more.isEmpty, listGeneration == list else { return }
        let epoch = generation
        listTask?.cancel()
        listTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await LibraryQueue.continueLoading(
                    pending: more.pending,
                    then: more.request,
                    from: more.offset,
                    queued: queued,
                    fetch: { request, offset, limit in
                        try await self.fetchMediaPage(request, offset: offset, limit: limit)
                    },
                    deliver: { batch in
                        guard self.listGeneration == list, self.generation == epoch else { throw CancellationError() }
                        try await deliver(batch)
                    }
                )
            } catch is CancellationError {} catch {
                // The songs already queued keep playing.
                if listGeneration == list, generation == epoch {
                    showNotice("Couldn’t add the rest of the songs.")
                }
            }
        }
    }

    func playback(_ command: String) async {
        if isDeviceSelected, usesIndependentPlayback {
            if command == "play", audioSupportChecked, !independentAudioAvailable,
               connection == .connected, let current, !downloads.isAvailable(current)
            {
                await moveDeviceQueueToSendspin(); return
            }
            interruption.cancelResume(); await devicePlayback(command); return
        }
        guard connection == .connected, !isDemo, let selected = selectedPlayer, selected.available else { return }
        let player = isDeviceSelected ? localPlaybackPlayer ?? selected : selected
        if isLocalPlayer(player) {
            interruption.cancelResume()
        }
        let target = transportTarget(player)
        switch command {
        case "play": transport.setPlaying(true, target: target)
        case "pause": transport.setPlaying(false, target: target)
        case "stop": transport.stop(target: target)
        case "next", "previous":
            let window = skipEntries(queueID: target.queueID)
            transport.skip(
                command == "next" ? 1 : -1,
                target: target,
                entries: window.entries,
                firstIndex: window.firstIndex,
                complete: window.complete
            )
        default: break
        }
    }

    func togglePlayback() async {
        await playback(queue?.isPlaying == true ? "pause" : "play")
    }

    func queueCommand(
        _ name: String, args: [String: JSONValue] = [:], queueID: String? = nil, expectedItemID: String? = nil
    ) async {
        guard let id = queueID ?? queue?.id else { return }
        if let expectedItemID {
            let snapshot = id == localQueue?.id ? localQueue : queue
            guard snapshot?.id == id, snapshot?.itemID == expectedItemID else {
                PlaybackDiagnostics.log(
                    "queueCommand \(name) dropped: expected \(id)/\(expectedItemID), shown \(snapshot?.id ?? "-")/\(snapshot?.itemID ?? "-")"
                )
                return
            }
        }
        PlaybackDiagnostics
            .log("queueCommand \(name) queue=\(id) args=\(args) device=\(id == DevicePlaybackQueue.playerID)")
        if id == DevicePlaybackQueue.playerID {
            interruption.cancelResume()
            switch name {
            case "seek": if let position = args["position"]?.double {
                    await deviceAudio.seek(position)
                }
            case "shuffle": deviceAudio.setShuffle(args["shuffle_enabled"]?.bool == true)
            case "repeat": deviceAudio.setRepeat(args["repeat_mode"]?.string ?? "off")
            case "play_index": if let entry = args["index"]?.string {
                    deviceAudio.select(entry)
                }
            case "delete_item": if let entry = args["item_id_or_index"]?.string {
                    deviceAudio.remove(entry)
                }
            default: break
            }
            return
        }
        if name == "play_index", id == localQueue?.id {
            interruption.cancelResume()
        }
        if connection == .connected, !isDemo {
            let player = id == localQueue?.id ? localPlaybackPlayer?.id : nil
            let target = TransportControl.Target(queueID: id, playerID: player ?? selectedPlayerID ?? id)
            switch name {
            case "seek":
                if let position = args["position"]?.double {
                    transport.seek(position, target: target)
                }
                return
            case "shuffle": transport.setShuffle(args["shuffle_enabled"]?.bool == true, target: target); return
            case "repeat": transport.setRepeat(args["repeat_mode"]?.string ?? "off", target: target); return
            case "play_index":
                let window = skipEntries(queueID: id)
                if let entryID = args["index"]?.string,
                   let offset = window.entries.firstIndex(where: { $0.id == entryID })
                {
                    transport.select(window.entries[offset], index: window.firstIndex + offset, target: target)
                    return
                }
            default: break
            }
        }
        if name == "play_index", id == localQueue?.id {
            do { try await local.activateAudioSession() }
            catch { self.error = error.localizedDescription; return }
        }
        await perform { _ = try await self.api.command(
            "player_queues/\(name)",
            args: args.merging(["queue_id": .string(id)]) { _, new in new }
        ) }
    }

    func showsVolume(for player: Player) -> Bool {
        !isLocalPlayer(player) && player.volumeTarget(in: players) != nil
    }

    func displayedVolume(for player: Player) -> Double? {
        player.volumeTarget(in: players)?.volume
    }

    func supportsPlayback(_ command: String) -> Bool {
        if isDeviceSelected, usesIndependentPlayback {
            return true
        }
        let player = isDeviceSelected ? localPlaybackPlayer : selectedPlayer
        return player?.supports(command, queue: queue) == true
    }

    func isLocalPlayer(_ player: Player) -> Bool {
        player.id == DevicePlaybackQueue.playerID || player.represents(localPlayerID: local.clientID)
    }

    var localPlaybackPlayer: Player? {
        availablePlayers.first { isLocalPlayer($0) }
    }

    var selectedPlayerName: String? {
        selectedPlayer.map { isLocalPlayer($0) ? "This Device" : $0.name }
    }

    func setVolume(_ value: Double, player: Player) {
        guard connection == .connected, !isDemo, player.available, showsVolume(for: player),
              let target = player.volumeTarget(in: players) else { return }
        let epoch = generation
        volumeControl.set(value, playerID: target.id, send: { [weak self] volume in
            guard let self, generation == epoch else { throw CancellationError() }
            // Capabilities and group membership may change during a slider gesture.
            guard let current = confirmedPlayers.first(where: { $0.id == player.id }),
                  let resolved = current.volumeTarget(in: confirmedPlayers), resolved.id == target.id,
                  resolved.volumeCommand == target.volumeCommand else { return }
            _ = try await api.command(
                "players/cmd/\(target.volumeCommand)",
                args: ["player_id": .string(target.id), "volume_level": .number(volume)]
            )
            // Keep the optimistic value until the device publishes it, with a bounded wait.
            for attempt in 0 ..< 5 {
                try Task.checkCancellation()
                guard generation == epoch else { throw CancellationError() }
                try await refreshPlayers()
                if confirmedPlayers.first(where: { $0.id == target.id })?.volume == volume {
                    break
                }
                if attempt < 4 {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }, onError: { [weak self] error in self?.showNotice(error.localizedDescription) })
    }

    func join(_ player: Player, to leader: Player) async {
        guard player.canJoin(leader) else { return }
        await perform { _ = try await self.api.command(
            "players/cmd/group",
            args: ["player_id": .string(player.id), "target_player": .string(leader.id)]
        ) }
    }

    func ungroup(_ player: Player) async {
        guard player.canLeave(in: players) else { return }
        await perform { _ = try await self.api.command("players/cmd/ungroup", args: ["player_id": .string(player.id)]) }
    }

    func selectPlayer(_ player: Player) {
        selectLocalWhenReady = false
        selectedPlayerID = isLocalPlayer(player) ? DevicePlaybackQueue.playerID : player.id
    }

    func startLocalPlayer() async {
        guard !isDemo else { return }
        selectedPlayerID = DevicePlaybackQueue.playerID
        if independentAudioAvailable, !deviceIsGrouped {
            usesIndependentPlayback = true; return
        }
        if connection != .connected, !downloads.records.isEmpty {
            usesIndependentPlayback = true; return
        }
        selectLocalWhenReady = true
        if let player = localPlaybackPlayer, player.available, local.isConnected {
            selectedPlayerID = DevicePlaybackQueue.playerID
            selectLocalWhenReady = false
        }
        localPlayerEnabled = true
        UserDefaults.standard.set(true, forKey: "localPlayerEnabled")
        ensureLocalPlayer()
    }

    private func ensureLocalPlayer() {
        guard localPlayerEnabled, localRecoveryTask == nil, !isDemo else { return }
        let epoch = generation
        localRecoveryTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                guard let self, generation == epoch, localPlayerEnabled else { return }
                if connection == .connected, !interruption.isInterrupted, !interruption.isResuming, !resettingAudio,
                   let server,
                   let token
                {
                    if !local.isConnected, !local.isStarting {
                        do {
                            try await local.start(server: server, token: token, api: api)
                            try Task.checkCancellation()
                            guard generation == epoch else { return }
                            try await refreshPlayers()
                            await loadQueue()
                            if local.isConnected {
                                endRecoveryTime()
                            }
                            delay = local.isConnected ? 1 : min(delay * 2, 30)
                        } catch is CancellationError { return }
                        catch { delay = min(delay * 2, 30) }
                    } else {
                        if selectLocalWhenReady {
                            try? await refreshPlayers()
                        }
                        delay = 1
                    }
                }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    func beginAudioInterruption() {
        if usesIndependentPlayback {
            let target = InterruptedPlayback(playerID: DevicePlaybackQueue.playerID, queue: localQueue)
            interruption.begin(target) { [weak self] in self?.deviceAudio.pause() }
            return
        }
        guard localPlayerEnabled else { return }
        let target = InterruptedPlayback(playerID: localPlaybackPlayer?.id, queue: localQueue)
        beginRecoveryTime()
        interruption.begin(target) { [weak self] in
            guard let self else { return }
            await local.markAudioSessionInactive()
            try Task.checkCancellation()
            guard let target else { return }
            // Lifecycle commands must never be dropped by the UI's command lock.
            _ = try await api.command("players/cmd/pause", args: ["player_id": .string(target.playerID)])
        }
    }

    func endAudioInterruption(shouldResume: Bool) async {
        if usesIndependentPlayback {
            try? await interruption.end(shouldResume: shouldResume) { [self] target in
                guard usesIndependentPlayback,
                      target.matches(playerID: DevicePlaybackQueue.playerID, queue: localQueue) else { return }
                deviceAudio.play()
            }
            return
        }
        beginRecoveryTime()
        defer { endRecoveryTime() }
        do {
            try await interruption.end(shouldResume: shouldResume) { [self] target in
                let interruptionRevision = interruption.revision
                guard localPlayerEnabled, let saved, let token else { return }
                let epoch = generation
                if connection != .connected {
                    reconnectTask?.cancel(); reconnectTask = nil
                    let session = try await openSession(saved, token: token)
                    guard generation == epoch else { return }
                    try adopt(session, for: saved)
                    await configureDeviceAudio()
                    connection = .connected
                }
                guard let server, let token = self.token else { return }
                if !local.isConnected {
                    try await local.start(server: server, token: token, api: api)
                }
                try await refreshPlayers()
                await loadLocalQueue()
                guard generation == epoch, localPlayerEnabled, interruption.revision == interruptionRevision,
                      interruption.playback == target,
                      target.matches(playerID: localPlaybackPlayer?.id, queue: localQueue) else { return }
                try await local.activateAudioSession()
                guard interruption.revision == interruptionRevision, interruption.playback == target,
                      !interruption.isInterrupted, generation == epoch else { return }
                _ = try await api.command("players/cmd/play", args: ["player_id": .string(target.playerID)])
                await loadQueue()
            }
        } catch {
            self.error = "Couldn’t resume playback: \(error.localizedDescription)"
            if connection != .connected, !needsSignIn {
                scheduleReconnect(immediate: true)
            }
        }
        ensureLocalPlayer()
    }

    func audioRouteDisconnected() async {
        interruption.cancelResume()
        if usesIndependentPlayback {
            deviceAudio.pause(); return
        }
        guard localPlayerEnabled else { return }
        beginRecoveryTime()
        defer { endRecoveryTime() }
        await localPlayback("pause")
    }

    func audioServicesReset() async {
        interruption.reset()
        if usesIndependentPlayback {
            deviceAudio.resetAudioServices(); return
        }
        guard localPlayerEnabled else { return }
        beginRecoveryTime()
        defer { endRecoveryTime() }
        resettingAudio = true
        defer { resettingAudio = false }
        // Recreate invalid audio objects. A media-services reset requires a user play action.
        await localPlayback("pause")
        await local.stop()
        ensureLocalPlayer()
    }

    private func beginRecoveryTime() {
        #if os(iOS)
            guard recoveryBackgroundTask == .invalid, localPlayerEnabled else { return }
            recoveryBackgroundTask = UIApplication.shared
                .beginBackgroundTask(withName: "Restore local playback") { [weak self] in
                    Task { @MainActor [weak self] in self?.endRecoveryTime() }
                }
        #endif
    }

    private func endRecoveryTime() {
        #if os(iOS)
            guard recoveryBackgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(recoveryBackgroundTask)
            recoveryBackgroundTask = .invalid
        #endif
    }

    func retryConnection() {
        // An attempt under way ends by itself. A second one would take over its session.
        guard hasSavedSession, !needsSignIn, connection == .reconnecting else { return }
        reconnectTask?.cancel(); reconnectTask = nil
        scheduleReconnect(immediate: true)
    }

    func refreshAfterForeground() async {
        guard !isDemo else { return }
        if connection != .connected {
            retryConnection(); return
        }
        checkAudioSupport()
        ensureLocalPlayer()
        do { try await refreshPlayers(); await loadQueue() }
        catch { scheduleReconnect(); return }
        // Recently Played changes as music plays elsewhere; refresh when returning to the app.
        if Date.now.timeIntervalSince(homeLoaded) > 5 * 60 {
            await loadHome()
        }
    }

    /// Cache display metadata only, scoped to the server. This is not downloaded audio.
    private var libraryCacheKey: String? {
        saved.map { Self.libraryCachePrefix + $0.address.baseURL.absoluteString }
    }

    func saveLibrary() {
        guard let key = libraryCacheKey else { return }
        func metadata(_ items: [MediaItem]) -> JSONValue {
            .array(items.map { item in
                .object([
                    "uri": .string(item.uri),
                    "name": .string(item.name),
                    "media_type": .string(item.kind),
                    "artists": .array(item.raw["artists"].array.map { .object(["name": $0["name"]]) }),
                    "duration": .number(item.duration),
                ])
            })
        }
        let value = JSONValue.object([
            "albums": metadata(cachedLibraryItems("albums")),
            "playlists": metadata(cachedLibraryItems("playlists")),
            "tracks": metadata(cachedLibraryItems("tracks")),
        ])
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func restoreLibrary() {
        guard let key = libraryCacheKey, let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        albums = Self.items(value["albums"]); playlists = Self.items(value["playlists"]); tracks = Self
            .items(value["tracks"])
        librarySnapshots = ["albums": albums, "playlists": playlists, "tracks": tracks]
    }

    /// Grouping and queue edits. Transport commands use `transport` and never wait for these.
    private func perform(_ action: () async throws -> Void) async {
        guard !commandInFlight else { return }
        if isDemo {
            error = "Playback is unavailable in preview mode."; return
        }
        guard connection == .connected else { return }
        let epoch = generation
        let attempt = UUID(); commandRevision = attempt
        commandInFlight = true
        defer {
            if epoch == generation, commandRevision == attempt {
                commandInFlight = false
            }
        }
        do { try await action() }
        catch {
            if epoch == generation, commandRevision == attempt {
                self.error = error.localizedDescription
            }
            return
        }
        guard epoch == generation, commandRevision == attempt else { return }
        commandInFlight = false
        // A refresh failure must not be reported as a failed command or replay the action.
        do {
            try await refreshPlayers()
            guard epoch == generation else { return }
            await loadQueue()
        } catch {
            if epoch == generation {
                scheduleReconnect()
            }
        }
    }

    // MARK: Transport

    private func configureTransport() {
        transport.send = { [weak self] target, command in
            guard let self else { throw CancellationError() }
            try await sendTransport(command, to: target)
        }
        transport.refresh = { [weak self] _ in await self?.loadQueue() }
        transport.onError = { [weak self] error in
            PlaybackDiagnostics.log("transport error \(error.localizedDescription)")
            guard let self else { return }
            // A failure drops queued commands, including a start that hadn't been sent.
            if let startRequest {
                endStart(startRequest)
            }
            showNotice(error.localizedDescription)
        }
        transport.onChange = { [weak self] in self?.systemMedia?.update() }
    }

    private func sendTransport(_ command: TransportControl.Command, to target: TransportControl.Target) async throws {
        PlaybackDiagnostics.log("transport send \(command) queue=\(target.queueID) player=\(target.playerID)")
        guard connection == .connected else { throw MAError.message("Not connected to your server.") }
        let local = availablePlayers.first { $0.id == target.playerID }.map(isLocalPlayer) == true
        switch command {
        case .play, .select:
            if local {
                try await self.local.activateAudioSession()
            }
        default: break
        }
        let player: [String: JSONValue] = ["player_id": .string(target.playerID)]
        let snapshot = confirmedQueue?.id == target.queueID ? confirmedQueue : sendspinQueue
        let expectedItemID = transport.displayed(snapshot)?.itemID
        let resolved = try await target.resolving(command, expectedItemID: expectedItemID) { name, args in
            try await self.api.command(name, args: args)
        }
        let queue: [String: JSONValue] = ["queue_id": .string(resolved.queueID)]
        switch command {
        case .play: _ = try await api.command("players/cmd/play", args: player)
        case .pause: _ = try await api.command("players/cmd/pause", args: player)
        case .stop: _ = try await api.command("players/cmd/stop", args: player)
        case .next: _ = try await api.command("players/cmd/next", args: player)
        case .previous: _ = try await api.command("players/cmd/previous", args: player)
        case let .select(entryID):
            _ = try await api.command("player_queues/play_index", args: queue.merging(["index": .string(entryID)]) {
                $1
            })
        case let .seek(position):
            _ = try await api.command(
                "player_queues/seek",
                args: queue.merging(["position": .number(position.rounded())]) { $1 }
            )
        case let .shuffle(enabled):
            _ = try await api.command(
                "player_queues/shuffle",
                args: queue.merging(["shuffle_enabled": .bool(enabled)]) { $1 }
            )
        case let .repeatMode(mode):
            _ = try await api.command(
                "player_queues/repeat",
                args: queue.merging(["repeat_mode": .string(mode)]) { $1 }
            )
        }
    }

    /// Commands for a player address its active queue, which a group leader can own.
    private func transportTarget(_ player: Player) -> TransportControl.Target {
        let confirmed = isDeviceSelected ? sendspinQueue : confirmedQueue
        return TransportControl.Target(queueID: confirmed?.id ?? player.id, playerID: player.id)
    }

    /// Songs around the current one, for showing Next and Previous before the server does.
    private var skipWindow: (queueID: String, firstIndex: Int, entries: [QueueEntry])?
    private var skipWindowTask: Task<Void, Never>?
    private var skipWindowRevision = UUID()

    private func skipEntries(queueID: String) -> (entries: [QueueEntry], firstIndex: Int, complete: Bool) {
        let current = queue?.raw["current_item"]["queue_item_id"].string
        if !remoteQueueItems.isEmpty, remoteQueueItems.contains(where: { $0.id == current }) {
            return (remoteQueueItems, 0, true)
        }
        if let skipWindow, skipWindow.queueID == queueID {
            return (skipWindow.entries, skipWindow.firstIndex, false)
        }
        return ([], 0, false)
    }

    /// The songs a skip or two away on the selected speaker, most likely first.
    var neighboringItems: [MediaItem] {
        guard let queue else { return [] }
        let entries = skipEntries(queueID: queue.id).entries
        guard let index = entries.firstIndex(where: {
            $0.id == queue.raw["current_item"]["queue_item_id"].string
        }) else { return [] }
        return [index + 1, index + 2, index - 1].filter(entries.indices.contains).map { entries[$0].media }
    }

    /// The song after the current one on the selected speaker.
    var nextItem: MediaItem? {
        guard let queue else { return nil }
        let entries = skipEntries(queueID: queue.id).entries
        guard let index = entries.firstIndex(where: {
            $0.id == queue.raw["current_item"]["queue_item_id"].string
        }) else { return nil }
        if entries.indices.contains(index + 1) {
            return entries[index + 1].media
        }
        // A repeating queue starts over, which only the server works out.
        let next = PlayerQueue(.object(["current_item": queue.raw["next_item"]]))
        return next.current
    }

    /// Keeps a few songs on each side of the confirmed current song. Reads at most one page.
    private func refreshSkipWindow(force: Bool = false) {
        guard connection == .connected, !isDemo,
              let confirmed = isDeviceSelected ? (usesIndependentPlayback ? nil : sendspinQueue) : confirmedQueue,
              let currentID = confirmed.raw["current_item"]["queue_item_id"].string else { return }
        if !force, let skipWindow, skipWindow.queueID == confirmed.id,
           let index = skipWindow.entries.firstIndex(where: { $0.id == currentID }),
           index >= 2, skipWindow.entries.count - index > 4
        {
            return
        }
        guard skipWindowTask == nil || force else { return }
        skipWindowTask?.cancel()
        let index = confirmed.raw["current_index"].double.map(Int.init) ?? 0
        let offset = max(0, index - 3)
        let epoch = generation
        let revision = UUID()
        skipWindowRevision = revision
        skipWindowTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if skipWindowRevision == revision {
                    skipWindowTask = nil
                }
            }
            guard let result = try? await api.command("player_queues/items", args: [
                "queue_id": .string(confirmed.id), "offset": .number(Double(offset)), "limit": .number(16),
            ]), !Task.isCancelled, generation == epoch, skipWindowRevision == revision else { return }
            let entries = (result["items"] == .null ? result.array : result["items"].array).map(QueueEntry.init)
            skipWindow = (confirmed.id, offset, entries)
            // Neighboring artwork can now be prepared for the Lock Screen.
            systemMedia?.update()
        }
    }

    // MARK: Starting playback

    /// New music that is still being prepared shows loading in the play button, after the
    /// same brief delay as buffering so quick starts never flash a spinner.
    private(set) var startingVisibly = false
    private var startRequest: UUID?

    private func beginStart() -> UUID {
        let request = UUID()
        startRequest = request
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, startRequest == request else { return }
            startingVisibly = true
        }
        return request
    }

    private func endStart(_ request: UUID) {
        guard startRequest == request else { return }
        startRequest = nil
        startingVisibly = false
    }

    // MARK: Notices

    /// A brief message for a failed command that the interface already reverted.
    private(set) var notice: String?
    private(set) var noticeSymbol = ""
    private var noticeTask: Task<Void, Never>?

    func showNotice(_ message: String, symbol: String = "exclamationmark.circle") {
        notice = message; noticeSymbol = symbol
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    private func handle(_ event: JSONValue) {
        let name = event["event"].string ?? ""
        if name == "connection_lost" {
            if connection != .connecting {
                scheduleReconnect()
            }
            return
        }
        guard connection == .connected else { return }
        if name == "player_added" || name == "player_updated" {
            let player = Player(event["data"])
            guard !player.id.isEmpty else { return }
            confirmedPlayers.removeAll { $0.id == player.id }; confirmedPlayers.append(player)
            confirmedPlayers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } else if name == "player_removed" {
            confirmedPlayers.removeAll { $0.id == event["object_id"].string }
        }
        if name.hasPrefix("player_") {
            systemMedia?.update()
        }
        playlistEvent(name, event)
        if name == "queue_updated" || name == "queue_time_updated" {
            let date = Date.now
            var applied = false
            if let updated = confirmedQueue?.applying(event, at: date) {
                confirmedQueue = updated
                applied = true
            }
            if let updated = sendspinQueue?.applying(event, at: date) {
                sendspinQueue = updated
                applied = true
            }
            if applied {
                // A response already in flight must not overwrite this newer event.
                if let id = event["object_id"].string {
                    queueEventRevisions[id, default: 0] += 1
                }
                systemMedia?.update()
                if name == "queue_updated" {
                    refreshSkipWindow()
                }
                return
            }
        }
        if name == "queue_items_updated", event["object_id"].string == queue?.id {
            // Reordering can leave the queue's playback snapshot unchanged.
            Task { await loadQueueItems() }
            refreshSkipWindow(force: true)
        }
        if name.hasPrefix("queue_") || name.hasPrefix("player_") {
            // Coalesce event bursts; current progress is interpolated locally between snapshots.
            guard queueRefreshTask == nil else { return }
            queueRefreshTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                await loadQueue()
                queueRefreshTask = nil
            }
        }
    }

    private func scheduleReconnect(immediate: Bool = false) {
        guard hasSavedSession, !needsSignIn, connection != .disconnected else { return }
        connection = .reconnecting
        volumeControl.cancel()
        systemMedia?.update()
        guard reconnectTask == nil else { return }
        let epoch = generation
        reconnectTask = Task { [weak self] in
            var delay = immediate ? 0 : 1
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    guard let self, generation == epoch, let saved, let token else { return }
                    let previous = server
                    let session = try await openSession(saved, token: token)
                    guard !Task.isCancelled, generation == epoch else { return }
                    try adopt(session, for: saved)
                    connection = .connected
                    await configureDeviceAudio()
                    if previous != server {
                        // Audio from the other address can't continue on this network.
                        await local.stop(forRestart: true)
                    }
                    try await refreshPlayers()
                    await loadQueue()
                    await loadLibrary()
                    await loadHome()
                    guard connection == .connected else {
                        throw MAError.message("Connection interrupted while refreshing.")
                    }
                    checkAudioSupport()
                    ensureLocalPlayer()
                    reconnectTask = nil
                    return
                } catch {
                    guard !Task.isCancelled, let self, generation == epoch else { return }
                    connection = .reconnecting
                    connectionError = error.localizedDescription
                    if (error as? MAError)?.isSignInRequired == true {
                        reconnectTask = nil
                        signInExpired()
                        return
                    }
                    delay = min(max(1, delay * 2), 30)
                }
            }
        }
    }

    /// Play history refers to songs without their credits. Complete them, so cards show the
    /// artist as in Apple Music. Songs that can't be looked up keep their reference.
    private nonisolated static func creditingSongs(
        _ items: [MediaItem],
        api: MusicAssistantClient
    ) async -> [MediaItem] {
        await withTaskGroup(of: (Int, MediaItem?).self) { group in
            for (index, item) in items.enumerated() where item.kind == "track" && item.raw["artists"].array.isEmpty {
                group.addTask {
                    let full = try? await api.command("music/tracks/get", args: [
                        "item_id": item.raw["item_id"], "provider_instance_id_or_domain": item.raw["provider"],
                    ])
                    return (index, full.map(MediaItem.init))
                }
            }
            var result = items
            for await (index, full) in group where full?.uri == items[index].uri {
                result[index] = full ?? items[index]
            }
            return result
        }
    }

    nonisolated static func items(_ value: JSONValue) -> [MediaItem] {
        (value["items"] == .null ? value.array : value["items"].array).map(MediaItem.init)
    }
}

extension AppModel {
    var isDeviceSelected: Bool {
        selectedPlayerID == DevicePlaybackQueue.playerID
    }

    var deviceIsGrouped: Bool {
        guard let player = localPlaybackPlayer else { return false }
        return player.leader != nil || player.members.contains { $0 != player.id }
    }

    var devicePlaybackStatus: String {
        if deviceAudio.isLoadingVisibly, usesIndependentPlayback {
            return "Loading…"
        }
        if usesIndependentPlayback, deviceAudio.wantsPlayback {
            return "Playing"
        }
        if deviceIsGrouped {
            return "Grouped with Speakers"
        }
        if connection != .connected {
            return "Offline"
        }
        return usesIndependentPlayback ? "Not Playing" : local.status
    }

    /// This device is waiting for audio. A brief wait (such as a buffered seek) shows nothing.
    var isLoadingAudio: Bool {
        startingVisibly || isDeviceSelected && usesIndependentPlayback && deviceAudio.isLoadingVisibly
    }

    var devicePlaybackError: String? {
        usesIndependentPlayback ? deviceAudio.error : local.error
    }

    func artworkURL(for item: MediaItem, pixels: Int = 0) -> URL? {
        if let local = downloads.artworkURLs[item.uri] {
            return local
        }
        if item.isCollection, let saved = downloads.collections.first(where: { $0.metadata["uri"].string == item.uri }),
           let local = saved.tracks.compactMap({ downloads.artworkURLs[MediaItem($0).uri] }).first
        {
            return local
        }
        return item.artworkURL(server: server, pixels: pixels)
    }

    func isDownloaded(_ item: MediaItem) -> Bool {
        if !item.isCollection {
            return downloads.isDownloaded(item)
        }
        guard let collection = downloads.collections.first(where: { $0.metadata["uri"].string == item.uri }),
              !collection.tracks.isEmpty else { return false }
        return collection.tracks.allSatisfy { downloads.isDownloaded(MediaItem($0)) }
    }

    func removeDownload(_ item: MediaItem) async {
        if item.isCollection,
           let collection = downloads.collections.first(where: { $0.metadata["uri"].string == item.uri })
        {
            for song in collection.tracks {
                await downloads.remove(MediaItem(song))
            }
        } else {
            await downloads.remove(item)
        }
    }

    /// Plays downloaded songs. Choosing a song keeps the shuffle setting; Play and Shuffle set it.
    func playDownloads(_ songs: [MediaItem], shuffled: Bool? = nil, start: Int? = nil) async {
        guard !isDemo, !songs.isEmpty else { return }
        listTask?.cancel(); listTask = nil
        listGeneration = UUID()
        interruption.cancelResume()
        selectedPlayerID = DevicePlaybackQueue.playerID
        if !usesIndependentPlayback, local.isConnected {
            guard await listenSeparately(restoreQueue: false) else { return }
        }
        usesIndependentPlayback = true
        if let shuffled {
            deviceAudio.setShuffle(shuffled)
        }
        deviceAudio.insert(songs, option: "replace", start: start)
    }

    var deviceGroupTargets: [Player] {
        availablePlayers.filter { player in
            !isLocalPlayer(player) && player.available && player.leader == nil &&
                (localPlaybackPlayer?.canJoin(player) == true || player.provider == "sendspin")
        }
    }

    func enableSharedPlayback(_ enabled: Bool) async {
        if enabled {
            localPlayerEnabled = true
            UserDefaults.standard.set(true, forKey: "localPlayerEnabled")
            ensureLocalPlayer()
        } else {
            await stopLocalPlayer()
        }
    }

    @discardableResult func listenSeparately(restoreQueue: Bool = true) async -> Bool {
        let epoch = generation
        let snapshot = sendspinQueue
        var entries: [QueueEntry] = []
        do {
            if let device = localPlaybackPlayer, connection == .connected {
                if restoreQueue, let snapshot {
                    while true {
                        let result = try await api.command("player_queues/items", args: [
                            "queue_id": .string(snapshot.id), "offset": .number(Double(entries.count)),
                            "limit": .number(100),
                        ])
                        guard epoch == generation else { return false }
                        let page = Self.itemsArray(result).map(QueueEntry.init)
                        entries += page
                        if page.count < 100 {
                            break
                        }
                    }
                }
                if device.canLeave || device.members.count > 1 {
                    _ = try await api.command("players/cmd/ungroup", args: ["player_id": .string(device.id)])
                }
                _ = try await api.command("players/cmd/stop", args: ["player_id": .string(device.id)])
            }
            guard epoch == generation else { return false }
            await local.stop(forRestart: true)
            if connection == .connected {
                try await refreshPlayers()
            }
            usesIndependentPlayback = true
            selectedPlayerID = DevicePlaybackQueue.playerID
            sendspinQueue = nil
            if restoreQueue, !entries.isEmpty, let snapshot {
                let id = snapshot.raw["current_item"]["queue_item_id"].string
                let index = entries.firstIndex { $0.id == id } ?? 0
                deviceAudio.adopt(
                    entries.map(\.media),
                    index: index,
                    position: snapshot.elapsed(),
                    playing: snapshot.isPlaying
                )
            }
            systemMedia?.update()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    private static func itemsArray(_ result: JSONValue) -> [JSONValue] {
        result["items"] == .null ? result.array : result["items"].array
    }

    func canPlay(_ item: MediaItem) -> Bool {
        guard !queueEditing else { return false }
        if connection == .connected {
            return true
        }
        if item.isCollection {
            return downloads.collections.first(where: { $0.metadata["uri"].string == item.uri })?
                .tracks.contains { downloads.isAvailable(MediaItem($0)) } == true
        }
        return downloads.isAvailable(item)
    }

    /// Opens a page in the visible tab, closing Now Playing and the queue first.
    func open(_ route: Route) {
        showNowPlaying = false
        showQueue = false
        router.open(route)
    }

    /// Plays on this device count toward the server's history, so Home's Recently Played
    /// includes them. Speakers report their own plays.
    private func reportListen(_ media: MediaItem, seconds: Double) async {
        guard connection == .connected, !isDemo else { return }
        let reference = JSONValue.object([
            "item_id": .string(media.itemID), "provider": .string(media.provider), "name": .string(media.name),
            "media_type": .string(media.kind), "uri": .string(media.uri),
        ])
        _ = try? await api.command("music/mark_played", args: [
            "media_item": reference, "fully_played": .bool(true), "seconds_played": .number(seconds.rounded()),
        ])
    }

    /// The full item, when a page opens from a lightweight reference such as Recently Played.
    func fullItem(_ item: MediaItem) async -> MediaItem {
        guard connection == .connected, !isDemo, item.raw["metadata"] == .null || item.raw["artists"] == .null,
              let value = try? await api.command("music/item_by_uri", args: ["uri": .string(item.uri)]),
              value["uri"].string != nil else { return item }
        return MediaItem(value)
    }

    /// An artist's songs and releases for its page.
    func artistContent(_ artist: MediaItem) async throws -> (songs: [MediaItem], albums: [MediaItem]) {
        guard connection == .connected, !isDemo else {
            throw MAError.message("Connect to your server to see this artist.")
        }
        let epoch = generation
        let args: [String: JSONValue] = [
            "item_id": .string(artist.itemID), "provider_instance_id_or_domain": .string(artist.provider),
        ]
        async let top = api.command("music/artists/top_tracks", args: args)
        async let albums = api.command("music/artists/artist_albums", args: args)
        let songs = await (try? top).map(Self.items) ?? []
        let releases = try await Self.items(albums)
            .sorted { ($0.year ?? 0, $0.name) > ($1.year ?? 0, $1.name) }
        guard epoch == generation else { throw CancellationError() }
        if songs.isEmpty {
            let all = try await Self.items(api.command("music/artists/artist_tracks", args: args))
            return (Array(all.prefix(20)), releases)
        }
        return (songs, releases)
    }

    /// Opens this account's offline audio, or points it at the current address and token.
    private func configureDeviceAudio() async {
        guard let server, let token else { return }
        let access = IndependentAudioClient(server: server, token: token)
        let account = saved?.account
        let changed = downloads.scope != AudioDownloads.storageScope(server: server, token: token, account: account)
        do {
            try await downloads.configure(server: server, token: token, account: account)
            if changed {
                await deviceAudio.configure(access: access, store: downloads.store)
            } else {
                deviceAudio.updateAccess(access)
            }
            if selectedPlayerID == nil {
                selectedPlayerID = DevicePlaybackQueue.playerID
            }
            deviceAudio.online = connection == .connected
        } catch {
            await deviceAudio.configure(access: access, store: nil)
            deviceAudio.online = connection == .connected
            self.error = "Couldn’t open your offline library. \(error.localizedDescription)"
        }
    }

    func checkAudioSupport(force: Bool = false) {
        guard !isDemo, audioSupportTask == nil, !audioSupportChecked || force, let server, let token else { return }
        let epoch = generation
        audioSupportTask = Task { [weak self] in
            guard let self else { return }
            defer { audioSupportTask = nil }
            do {
                let available = try await IndependentAudioClient(server: server, token: token).isAvailable()
                guard epoch == generation else { return }
                independentAudioAvailable = available; audioSupportChecked = true
                if isDeviceSelected, deviceAudio.state.current == nil, !deviceIsGrouped {
                    usesIndependentPlayback = available
                    if !available {
                        await startLocalPlayer()
                    }
                }
            } catch { /* Temporary connection errors must not downgrade a working local session. */ }
        }
    }

    private func reconcileDeviceRoute() {
        if let selectedPlayer, selectedPlayer.represents(localPlayerID: local.clientID) {
            selectedPlayerID = DevicePlaybackQueue.playerID
        }
        if deviceIsGrouped, usesIndependentPlayback {
            deviceAudio.pause(); usesIndependentPlayback = false
        }
    }

    private func playIndependentlyIfPossible(
        _ item: MediaItem,
        option: String,
        songs provided: [MediaItem]? = nil,
        start: Int? = nil,
        then more: ListContinuation = ListContinuation(),
        list: UUID? = nil
    ) async -> Bool {
        guard !isDemo else { return false }
        // Offline music always targets this device; a lost room never starts another speaker.
        if connection != .connected, canPlay(item) {
            selectedPlayerID = DevicePlaybackQueue.playerID
        }
        guard isDeviceSelected, !deviceIsGrouped || connection != .connected else { return false }
        // The latest choice wins; an earlier one still loading its songs is dropped.
        let request = beginStart()
        let epoch = generation
        defer { endStart(request) }
        if !audioSupportChecked, connection == .connected {
            checkAudioSupport()
            await audioSupportTask?.value
            guard !Task.isCancelled, epoch == generation, isDeviceSelected,
                  !deviceIsGrouped || connection != .connected, startRequest == request else { return true }
        }
        guard independentAudioAvailable || downloads.isAvailable(item) || connection != .connected else { return false }
        guard !queueEditing else { return true }
        do {
            var songs = if let provided {
                provided
            } else if item.isCollection || item.kind == "artist" {
                try await collectionTracks(item)
            } else {
                [item]
            }
            guard !Task.isCancelled, epoch == generation, isDeviceSelected,
                  !deviceIsGrouped || connection != .connected, startRequest == request else { return true }
            let chosen = start.flatMap { songs.indices.contains($0) ? songs[$0].uri : nil }
            if connection != .connected {
                songs = songs.filter { downloads.isAvailable($0) }
            }
            guard !songs.isEmpty else { throw MAError.message("No songs from this selection are available offline.") }
            let first = chosen.flatMap { uri in songs.firstIndex { $0.uri == uri } }
            guard songs.allSatisfy({ $0.kind == "track" && $0.duration > 0 }) else {
                // Live sources continue through the synchronized transport.
                return false
            }
            guard !Task.isCancelled, epoch == generation, isDeviceSelected,
                  !deviceIsGrouped || connection != .connected, startRequest == request else { return true }
            if !usesIndependentPlayback, connection == .connected, sendspinQueue?.isPlaying == true,
               let player = localPlaybackPlayer
            {
                _ = try await api.command("players/cmd/pause", args: ["player_id": .string(player.id)])
                guard !Task.isCancelled, epoch == generation, isDeviceSelected,
                      !deviceIsGrouped || connection != .connected, startRequest == request else { return true }
            }
            if !usesIndependentPlayback, connection != .connected {
                await local.stop(forRestart: true)
                guard !Task.isCancelled, epoch == generation, isDeviceSelected,
                      !deviceIsGrouped || connection != .connected, startRequest == request else { return true }
            }
            interruption.cancelResume()
            usesIndependentPlayback = true
            deviceAudio.insert(songs, option: option, start: first)
            systemMedia?.update()
            if let list, connection == .connected {
                continueList(more, queued: Set(songs.map(\.id)), list: list) { batch in
                    guard self.isDeviceSelected, self.usesIndependentPlayback else { throw CancellationError() }
                    self.deviceAudio.append(batch.filter { $0.kind == "track" && $0.duration > 0 })
                }
            }
        } catch {
            guard !Task.isCancelled, epoch == generation, isDeviceSelected, startRequest == request else { return true }
            self.error = error.localizedDescription
        }
        return true
    }

    private func devicePlayback(_ command: String) async {
        guard !isDemo else { return }
        switch command {
        case "play": deviceAudio.play()
        case "pause": deviceAudio.pause()
        case "stop": deviceAudio.stop()
        case "next": deviceAudio.next()
        case "previous": deviceAudio.previous()
        default: break
        }
        systemMedia?.update()
    }

    func download(_ item: MediaItem) async {
        guard !isDemo else { error = "Connect to your server to download music."; return }
        guard independentAudioAvailable || downloads.isAvailable(item) else {
            error = "Downloads require the audio companion on your server."
            return
        }
        let epoch = generation
        do {
            let songs = item.isCollection ? try await collectionTracks(item) : [item]
            guard epoch == generation else { return }
            guard !songs.isEmpty, songs.allSatisfy({ $0.kind == "track" && $0.duration > 0 }) else {
                throw MAError
                    .message("Only songs, albums, and playlists can be downloaded.")
            }
            if item.isCollection {
                try await downloads.saveCollection(item, tracks: songs)
            }
            try await downloads.enqueue(songs)
        } catch { self.error = error.localizedDescription }
    }

    func joinThisDevice(to player: Player) async {
        guard connection == .connected, !isDemo else { return }
        localPlayerEnabled = true
        UserDefaults.standard.set(true, forKey: "localPlayerEnabled")
        ensureLocalPlayer()
        guard await waitForSendspinPlayer(), let device = localPlaybackPlayer else {
            error = "Couldn’t group this device. Check your server connection."; return
        }
        await join(device, to: player)
        do { try await refreshPlayers() } catch { self.error = error.localizedDescription }
        if deviceIsGrouped {
            deviceAudio.pause(); usesIndependentPlayback = false; selectedPlayerID = DevicePlaybackQueue
                .playerID; await loadQueue()
        }
    }

    private func waitForSendspinPlayer() async -> Bool {
        for _ in 0 ..< 200 {
            if local.isConnected, localPlaybackPlayer?.available == true {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            guard connection == .connected else { return false }
        }
        return false
    }

    /// An optional provider can be removed while the app is open. A retry transfers
    /// the remaining device queue to its synchronized transport, preserving position.
    private func moveDeviceQueueToSendspin() async {
        guard !commandInFlight, let index = deviceAudio.state.currentIndex else { return }
        let snapshot = deviceAudio.state
        let epoch = generation
        commandInFlight = true
        defer { commandInFlight = false }
        deviceAudio.pause()
        await startLocalPlayer()
        guard await waitForSendspinPlayer(), epoch == generation, isDeviceSelected,
              deviceAudio.state.currentID == snapshot.currentID, let player = localPlaybackPlayer
        else {
            error = "Couldn’t reconnect playback. Check your server connection."; return
        }
        do {
            let active = try await api.command(
                "player_queues/get_active_queue",
                args: ["player_id": .string(player.id)]
            )
            let id = active["queue_id"].string ?? player.id
            _ = try await api.command("player_queues/play_media", args: [
                "queue_id": .string(id), "option": .string("replace"),
                "media": .array(snapshot.entries.dropFirst(index).map { .string($0.media.uri) }),
            ])
            guard epoch == generation, isDeviceSelected else { return }
            usesIndependentPlayback = false
            if snapshot.position > 0 {
                _ = try await api.command(
                    "player_queues/seek",
                    args: ["queue_id": .string(id), "position": .number(snapshot.position.rounded())]
                )
            }
            _ = try await api.command(
                "player_queues/repeat",
                args: ["queue_id": .string(id), "repeat_mode": .string(snapshot.repeatMode)]
            )
            await loadQueue()
        } catch { self.error = error.localizedDescription }
    }
}

extension AppModel {
    /// Explicit, non-networked fixtures for previews and UI automation only.
    func loadDemo() {
        guard !hasSavedSession else { return }
        isDemo = true
        connection = .connected
        serverName = "Preview"
        func item(_ name: String, _ artist: String, _ kind: String = "album") -> MediaItem {
            MediaItem(.object([
                "uri": .string("preview://\(kind)/\(name)"),
                "name": .string(name),
                "media_type": .string(kind),
                "artists": .array([.object(["name": .string(artist)])]),
                "duration": .number(243),
            ]))
        }
        albums = [
            item("Open Water", "The Quiet Hours"),
            item("After the Rain", "June & August"),
            item("Somewhere, Slowly", "Northbound"),
            item("Golden Hour", "The Quiet Hours"),
            item("A Little Closer", "Paper Planes"),
            item("Blue in Green", "Sunday Sessions"),
        ]
        playlists = [
            Self.previewPlaylist("A slow morning"),
            Self.previewPlaylist("On the way home"),
        ]
        tracks = [item("Open Water", "The Quiet Hours", "track"), item("First Light", "June & August", "track")]
        players = [
            Player(.object([
                "player_id": .string("living"),
                "name": .string("Living Room"),
                "available": .bool(true),
                "provider": .string("sendspin"),
                "volume_level": .number(35),
                "playback_state": .string("paused"),
                "can_group_with": .array([.string("sendspin")]),
            ])),
            Player(.object([
                "player_id": .string("kitchen"),
                "name": .string("Kitchen"),
                "available": .bool(true),
                "provider": .string("sendspin"),
                "volume_level": .number(25),
                "can_group_with": .array([.string("sendspin")]),
            ])),
        ]
        selectedPlayerID = "living"
        queueItems = tracks.enumerated().map { index, track in
            QueueEntry(.object(["queue_item_id": .string("preview-\(index)"), "media_item": track.raw]))
        }
        queue = PlayerQueue(.object([
            "queue_id": .string("living"),
            "state": .string("paused"),
            "elapsed_time": .number(67),
            "current_item": .object([
                "queue_item_id": .string("preview-0"),
                "duration": .number(243),
                "media_item": tracks[0].raw,
            ]),
        ]))
    }
}
