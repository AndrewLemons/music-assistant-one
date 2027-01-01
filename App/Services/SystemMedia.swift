import AVFoundation
import MediaPlayer
import MusicAssistantCore
#if os(macOS)
    import AppKit
#else
    import notify
    import UIKit
#endif

@MainActor
final class SystemMedia {
    private weak var model: AppModel?
    private var controlsLocalPlayback = false
    private var clearedLocal = false
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkTask: Task<Void, Never>?
    private var artworkURL: URL?
    private var artwork: MPMediaItemArtwork?
    /// Updates arrive several times a second. Artwork that failed to load waits before trying again.
    private var artworkRetry: [String: Date] = [:]
    private var publication = NowPlayingPublication()
    #if os(iOS)
        private var remotePublisher: AnyObject?
        private var commandReceiver: Int32?
        private var showsRemotePlayback = false
        /// The card, rather than the system's player, controls the speaker while the app is off
        /// screen. The system's never starts then: ending one leaves an empty player beside the card.
        private var usesCard = false
        private var usesCardChecked = Date.distantPast
        /// iOS didn't start the card. The system's player stays until the app is opened again.
        private var cardRefused = false
        private var showsCard = false
        private var isInBackground = false
        private var lastPlayed = Date.distantPast
        /// iOS has suspended the app since it left the screen, so what it knows can be old.
        private var wasSuspended = false
        private var backgroundTask = UIBackgroundTaskIdentifier.invalid
        private var sharedArtworkIDs: Set<String> = []
        private var sharedArtworkTask: (ids: [String], task: Task<Void, Never>)?
    #endif
    private var observers: [NSObjectProtocol] = []
    init(model: AppModel) {
        self.model = model
        let center = MPRemoteCommandCenter.shared()
        register(center.playCommand) { [weak self] _ in await self?.sendPlayback("play") }
        register(center.pauseCommand) { [weak self] _ in await self?.sendPlayback("pause") }
        register(center.togglePlayPauseCommand) { [weak self] _ in await self?.sendPlayback("toggle") }
        register(center.nextTrackCommand) { [weak self] _ in await self?.sendPlayback("next") }
        register(center.previousTrackCommand) { [weak self] _ in await self?.sendPlayback("previous") }
        let target = center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak self] in
                guard let self, let model = self.model,
                      model.connection == .connected || model.usesIndependentPlayback,
                      let queue = controlsLocalPlayback ? model.localQueue : model.queue,
                      position.isFinite, position >= 0, queue.duration > 0 else { return }
                await model.queueCommand("seek", args: ["position": .number(position.rounded())], queueID: queue.id)
            }
            return .success
        }
        targets.append((center.changePlaybackPositionCommand, target))
        clear()
        #if os(iOS)
            commandReceiver = RemoteCommandRelay.receive { [weak self] in self?.run($0) ?? false }
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.enterBackground() }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.showCard() }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.hideCard() }
            })
            SpeakerCard.shared.runInApp = { [weak self] command in
                guard let self, !wasSuspended else { return false }
                return run(command)
            }
            switch UIApplication.shared.applicationState {
            case .active: hideCard()
            case .background:
                // A button on the card launched the app. The card stays in charge.
                isInBackground = true
                wasSuspended = true
                showsCard = SpeakerCard.shared.isShowing
                usesCard = showsCard
            default: break
            }
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.endBackgroundControl() }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                PlaybackDiagnostics.log("audio interruption type=\(type.map(String.init) ?? "-") options=\(options)")
                Task { @MainActor [weak self] in
                    guard let model = self?.model else { return }
                    if type == AVAudioSession.InterruptionType.began.rawValue {
                        model.beginAudioInterruption()
                    } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                        await model.endAudioInterruption(
                            shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                        )
                    }
                }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                PlaybackAudioSession.logRouteChange(notification)
                let unplugged = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                if unplugged {
                    Task { @MainActor [weak self] in
                        await self?.model?.audioRouteDisconnected()
                    }
                }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.model?.audioServicesReset() }
            })
        #endif
    }

    private func sendPlayback(_ command: String) async {
        guard let model else { return }
        let queue = controlsLocalPlayback ? model.localQueue : model.queue
        let action = command == "toggle" ? (queue?.isPlaying == true ? "pause" : "play") : command
        if controlsLocalPlayback {
            await model.localPlayback(action)
        } else {
            await model.playback(action)
        }
    }

    private func register(_ command: MPRemoteCommand, action: @escaping @MainActor (AppModel) async -> Void) {
        let target = command.addTarget { @Sendable [weak self] _ in
            Task {
                @MainActor [weak self] in if let model = self?.model {
                    await action(model)
                }
            }
            return .success
        }
        targets.append((command, target))
    }

    func update() {
        guard let model, !model.isDemo else { clear(); return }
        // Keep system controls attached to audible local music when browsing another room,
        // including while the separate control WebSocket reconnects.
        let independent = model.usesIndependentPlayback && model.deviceAudio.state.current != nil &&
            (model.deviceAudio.wantsPlayback || model.isDeviceSelected || model.interruption.playback != nil)
        let useLocal = independent || model.local.isConnected && (model.localQueue?.isPlaying == true ||
            model.interruption.playback != nil || model.selectedPlayer.map { model.isLocalPlayer($0) } == true)
        let player = independent ? Player(.object([
            "player_id": .string(DevicePlaybackQueue.playerID), "name": .string("This Device"),
            "available": .bool(true),
        ])) : useLocal ? model.localPlaybackPlayer : model.selectedPlayer
        let currentQueue = useLocal ? model.localQueue : model.queue
        guard model.connection == .connected || useLocal, let player, player.available,
              let queue = currentQueue, let item = queue.current else { clear(); return }
        controlsLocalPlayback = useLocal
        #if os(iOS)
            if showsCard, useLocal || queue.raw["ended"].bool == true {
                endCard()
            } else if showsCard, !wasSuspended, let state = cardState(player: player, queue: queue, item: item) {
                shareArtwork(of: [item] + model.neighboringItems, server: model.saved?.address)
                SpeakerCard.shared.update(state)
            }
            if !useLocal, queue.isPlaying {
                lastPlayed = .now
            }
            choosePlayer()
        #endif
        #if os(iOS)
            let playsLocally = useLocal
            if #available(iOS 27, *) {
                if remotePublisher == nil {
                    remotePublisher = RemotePlaybackPublisher()
                }
                let publisher = remotePublisher as? RemotePlaybackPublisher
                if !playsLocally {
                    clearLocal()
                    if usesCard {
                        if !showsCard {
                            shareArtwork(of: [item] + model.neighboringItems, server: model.saved?.address)
                        }
                        publisher?.update(nil)
                        showsRemotePlayback = queue.raw["ended"].bool != true
                    } else if let saved = model.saved, queue.raw["ended"].bool != true {
                        var attributes = RemotePlaybackAttributes(
                            server: saved.address,
                            addresses: saved.addresses,
                            serverID: saved.account?.serverID,
                            player: player,
                            queue: queue
                        )
                        let artworkID = attributes.artworkURL?.absoluteString
                        shareArtwork(of: [item] + model.neighboringItems, server: saved.address)
                        attributes.sharedArtworkID = artworkID.flatMap { sharedArtworkIDs.contains($0) ? $0 : nil }
                        publisher?.update(attributes)
                        showsRemotePlayback = true
                    } else {
                        publisher?.update(nil)
                        showsRemotePlayback = false
                    }
                    return
                }
                publisher?.update(nil)
                showsRemotePlayback = false
            }
            // iOS 26 needs an actual local audio session to own the system controls.
            guard playsLocally else {
                clearLocal()
                shareArtwork(of: [item] + model.neighboringItems, server: model.saved?.address)
                showsRemotePlayback = queue.raw["ended"].bool != true
                return
            }
            showsRemotePlayback = false
        #endif
        clearedLocal = false
        // Command and Now Playing changes are relayed to CarPlay and other accessories, and this
        // runs on every position tick. Write only what changed; see NowPlayingPublication.
        let center = MPRemoteCommandCenter.shared()
        Self.enable(center.playCommand, independent || player.supports("play", queue: queue))
        Self.enable(center.pauseCommand, independent || player.supports("pause", queue: queue))
        Self.enable(
            center.togglePlayPauseCommand,
            independent || player.supports(queue.isPlaying ? "pause" : "play", queue: queue)
        )
        Self.enable(center.nextTrackCommand, independent || player.supports("next", queue: queue))
        Self.enable(center.previousTrackCommand, independent || player.supports("previous", queue: queue))
        Self.enable(
            center.changePlaybackPositionCommand,
            queue.duration > 0 && (independent || player.supports("seek", queue: queue))
        )
        let artworkSource = model.artworkURL(for: item, pixels: Self.artworkPixels)
        let attachedArtwork = artworkURL == artworkSource ? artwork : nil
        let content = NowPlayingPublication.Content(
            title: item.name, artist: item.subtitle, duration: queue.duration, elapsed: queue.elapsed(),
            rate: queue.isPlaying ? (queue.raw["playback_speed"].double ?? 1) : 0,
            artwork: attachedArtwork == nil ? nil : artworkSource?.absoluteString
        )
        if publication.needsPublishing(content) {
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: content.title,
                MPMediaItemPropertyArtist: content.artist,
                MPMediaItemPropertyPlaybackDuration: content.duration,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: content.elapsed,
                MPNowPlayingInfoPropertyPlaybackRate: content.rate,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            ]
            if let attachedArtwork {
                info[MPMediaItemPropertyArtwork] = attachedArtwork
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            PlaybackDiagnostics.log(
                "now playing published elapsed=\(String(format: "%.2f", content.elapsed)) rate=\(content.rate) " +
                    "artwork=\(content.artwork != nil)"
            )
            #if os(macOS)
                MPNowPlayingInfoCenter.default().playbackState = queue.isPlaying ? .playing : .paused
            #endif
        }
        loadArtwork(artworkSource)
    }

    #if os(iOS)
        /// Decides while the app is on screen, since iOS starts the card only then.
        private func choosePlayer(leaving: Bool = false) {
            // Its screen shows only the system's player.
            if UIApplication.shared.connectedScenes.contains(where: {
                $0.session.role == .carTemplateApplication
            }) {
                usesCard = false
                usesCardChecked = .distantPast
                if showsCard {
                    endCard()
                }
                return
            }
            guard !showsCard, UIApplication.shared.applicationState != .background,
                  leaving || usesCardChecked.timeIntervalSinceNow < -2,
                  let addresses = model?.saved?.addresses else { return }
            usesCardChecked = .now
            guard SpeakerCard.isAllowed, !cardRefused else { usesCard = false; return }
            if #available(iOS 27, *) {
                usesCard = !RemoteReach.usesSystemPlayer(
                    reachable: RemoteReach.load(addresses: addresses), addresses: addresses, leaving: leaving
                )
            } else {
                usesCard = true
            }
        }

        /// The card for the selected speaker, or nil without one.
        private func cardState(player: Player, queue: PlayerQueue, item: MediaItem) -> SpeakerCard.State? {
            guard let model, let server = model.saved?.address else { return nil }
            func artworkID(_ item: MediaItem) -> String? {
                item.artworkURL(server: server, pixels: SharedArtwork.idPixels)
                    .map(\.absoluteString)
                    .flatMap { sharedArtworkIDs.contains($0) || SpeakerCard.shared.hasThumbnail($0) ? $0 : nil }
            }
            let next = queue.repeatMode == "one" ? item : model.nextItem
            return SpeakerCard.state(
                queue, item: item,
                next: next.map { SpeakerCard.song($0, duration: $0.duration ?? 0, artworkID: artworkID($0)) },
                canSkip: player.supports("next", queue: queue), artworkID: artworkID(item)
            )
        }

        /// iOS lets an app start a card only while it is on screen, so this runs as it leaves.
        private func showCard() {
            guard !showsCard else { return }
            choosePlayer(leaving: true)
            guard let model, !model.isDemo, usesCard, showsRemotePlayback, !controlsLocalPlayback,
                  lastPlayed.timeIntervalSinceNow > -600, let player = model.selectedPlayer,
                  let queue = model.queue, let item = queue.current,
                  let state = cardState(player: player, queue: queue, item: item) else { return }
            showsCard = SpeakerCard.shared.show(player: player, state: state)
            RemoteActivityLog.add(
                "card \(showsCard ? "shown" : "refused") artwork=\(SpeakerCard.shared.artworkBytes ?? 0) bytes"
            )
            cardRefused = !showsCard
            // Ends the system's player now if it was still running, or brings it back.
            usesCardChecked = .distantPast
            update()
            PlaybackDiagnostics
                .log(
                    "speaker card shown=\(showsCard) next=\(state.next != nil) stale=\(state.staleDate?.timeIntervalSinceNow ?? -1)"
                )
        }

        private func hideCard() {
            isInBackground = false
            wasSuspended = false
            cardRefused = false
            usesCardChecked = .distantPast
            // Also ends one from before the app was last closed.
            endCard()
            update()
        }

        private func endCard() {
            showsCard = false
            SpeakerCard.shared.end()
        }

        private func enterBackground() {
            isInBackground = true
            beginBackgroundControl()
        }

        /// iOS suspends the app seconds after it leaves the screen. Asking for the time iOS allows
        /// keeps a speaker's Lock Screen controls and song current a little longer.
        private func beginBackgroundControl() {
            guard showsRemotePlayback, backgroundTask == .invalid else { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Speaker controls") { [weak self] in
                MainActor.assumeIsolated {
                    self?.wasSuspended = true
                    self?.endBackgroundControl()
                }
            }
        }

        private func endBackgroundControl() {
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }

        /// A Lock Screen command for the speaker shown there. Returns whether it will run.
        private func run(_ command: RemoteCommand) -> Bool {
            guard let model, model.connection == .connected, !controlsLocalPlayback,
                  model.selectedPlayerID == command.playerID, let queue = model.queue else { return false }
            PlaybackDiagnostics.log("remote command relayed \(command.action)")
            Task {
                switch command.action {
                case .playback("toggle"): await model.togglePlayback()
                case let .playback(name): await model.playback(name)
                case let .seek(position):
                    await model.queueCommand(
                        "seek",
                        args: ["position": .number(min(position, queue.duration).rounded())],
                        queueID: queue.id
                    )
                }
            }
            return true
        }

        /// Gives the remote-media extension artwork it may not be able to fetch itself: the current
        /// song's first, then its neighbors', ready for the next skip. Publishing again tells it
        /// when the current song's artwork arrived late.
        private func shareArtwork(of items: [MediaItem], server: ServerAddress?) {
            guard let server else { return }
            let pixels = SharedArtwork.idPixels
            var wanted: [(id: String, url: URL)] = []
            for item in items {
                guard let id = item.artworkURL(server: server, pixels: pixels)?.absoluteString,
                      let url = model?.artworkURL(for: item, pixels: SharedArtwork.pixels),
                      !wanted.contains(where: { $0.id == id }) else { continue }
                wanted.append((id, url))
            }
            let missing = wanted.filter {
                !(sharedArtworkIDs.contains($0.id) && SpeakerCard.shared.hasThumbnail($0.id)) && mayLoad($0.id)
            }
            guard !missing.isEmpty, missing.map(\.id) != sharedArtworkTask?.ids else { return }
            sharedArtworkTask?.task.cancel()
            let kept = Set(wanted.map(\.id))
            sharedArtworkTask = (missing.map(\.id), Task { [weak self] in
                for (id, url) in missing {
                    let image = await ArtworkLoader.shared.image(url, pixels: SharedArtwork.pixels)
                    guard !Task.isCancelled else { return }
                    var saved = false
                    if let image {
                        // The card's own copy, in case the shared one can't be stored or read.
                        await SpeakerCard.shared.addThumbnail(of: image, id: id)
                        saved = await SharedArtwork.save(image, id: id)
                        if !saved {
                            RemoteActivityLog.add("artwork not stored", unlessLast: true)
                        }
                    }
                    guard !Task.isCancelled, let self else { return }
                    if saved {
                        sharedArtworkIDs.insert(id)
                    }
                    if !saved || !SpeakerCard.shared.hasThumbnail(id) {
                        artworkRetry[id] = .now + 30
                    }
                    // Keeps an update from restarting this task for what it still has to load.
                    sharedArtworkTask?.ids.removeAll { $0 == id }
                    if image != nil, id == wanted.first?.id {
                        update()
                        guard !Task.isCancelled else { return }
                    }
                }
                guard let self else { return }
                // Without suspending, so this can't erase artwork a newer task just saved.
                SharedArtwork.keepOnly(kept)
                sharedArtworkIDs.formIntersection(kept)
                sharedArtworkTask = nil
            })
        }
    #endif

    private static func enable(_ command: MPRemoteCommand, _ enabled: Bool) {
        if command.isEnabled != enabled {
            command.isEnabled = enabled
        }
    }

    private static let artworkPixels = 1024

    private func mayLoad(_ id: String) -> Bool {
        guard let date = artworkRetry[id] else { return true }
        guard date <= .now else { return false }
        artworkRetry[id] = nil
        return true
    }

    private func loadArtwork(_ url: URL?) {
        guard url != artworkURL, url.map({ mayLoad($0.absoluteString) }) ?? true else { return }
        artworkTask?.cancel()
        artworkURL = url; artwork = nil
        guard let url else { return }
        artworkTask = Task { [weak self] in
            // Shares downloads, retries, and caching with the artwork on screen.
            let image = await ArtworkLoader.shared.image(url, pixels: Self.artworkPixels)
            guard !Task.isCancelled, let self, artworkURL == url else { return }
            guard let image else {
                artworkURL = nil
                artworkRetry[url.absoluteString] = .now + 30
                return
            }
            artwork = SystemMediaArtwork.make(image: image)
            update()
        }
    }

    func clear() {
        #if os(iOS)
            if showsCard {
                // Losing the connection in the background is normal; the card works without it.
                let signedOut = SavedServer.load() == nil
                guard signedOut || model?.connection == .connected else { return }
                endCard()
            }
            if #available(iOS 27, *) {
                if remotePublisher == nil {
                    remotePublisher = RemotePlaybackPublisher()
                }
                (remotePublisher as? RemotePlaybackPublisher)?.update(nil)
            }
            showsRemotePlayback = false
            // Signing out erases what was shared, so share it again next time.
            sharedArtworkTask?.task.cancel(); sharedArtworkTask = nil
            sharedArtworkIDs = []
        #endif
        clearLocal()
    }

    private func clearLocal() {
        // Hand off the process-global MediaPlayer publication once. Remote updates
        // must leave the remote session's metadata and commands to NowPlaying.
        guard !clearedLocal else { return }
        clearedLocal = true
        controlsLocalPlayback = false
        artworkTask?.cancel(); artworkTask = nil
        artwork = nil; artworkURL = nil
        publication.reset()
        targets.forEach { $0.0.isEnabled = false }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    isolated deinit {
        artworkTask?.cancel()
        for (command, target) in targets {
            command.removeTarget(target)
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        #if os(iOS)
            sharedArtworkTask?.task.cancel()
            commandReceiver.map { _ = notify_cancel($0) }
        #endif
    }
}
