#if os(iOS)
    import Foundation
    import MusicAssistantCore
    import notify
    import Security

    /// Small values the app and its remote-media extension share, in their Keychain access group.
    ///
    /// iOS keeps the extension off the local network, where most Music Assistant servers are. The
    /// app can reach them, so it hands the extension the artwork and runs its commands.
    struct RemoteSharedValue: Sendable {
        private static let service = "app.musicassistant.one.remote-playback"
        let name: String

        func read() -> Data? {
            var query = base
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? Data
        }

        @discardableResult func write(_ data: Data) -> Bool {
            let values = [kSecValueData as String: data]
            let status = SecItemUpdate(base as CFDictionary, values as CFDictionary)
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            var addition = base.merging(values) { $1 }
            addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addition as CFDictionary, nil) == errSecSuccess
        }

        func erase() {
            SecItemDelete(base as CFDictionary)
        }

        static func names() -> [String] {
            var result: CFTypeRef?
            SecItemCopyMatching([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ] as CFDictionary, &result)
            return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        }

        static func eraseAll() {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
            ] as CFDictionary)
        }

        private var base: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.service,
                kSecAttrAccount as String: name,
            ]
        }
    }

    /// Artwork the app fetched for the current song and its neighbors, so the extension has it the
    /// moment the song changes, even while iOS has suspended the app.
    enum SharedArtwork {
        /// Sharp enough enlarged, and small enough to pass through the extension as JPEG data.
        static let pixels = 640
        /// The size in the artwork address that identifies an image.
        static let idPixels = 512

        private static let prefix = "artwork|"

        /// `id` is the artwork URL, which identifies the image.
        static func load(id: String) -> Data? {
            RemoteSharedValue(name: prefix + id).read()
        }

        @discardableResult static func save(_ data: Data, id: String) -> Bool {
            RemoteSharedValue(name: prefix + id).write(data)
        }

        /// Erases artwork for songs no longer near the current one.
        static func keepOnly(_ ids: Set<String>) {
            let kept = Set(ids.map { prefix + $0 })
            for name in RemoteSharedValue.names() where name.hasPrefix("artwork") && !kept.contains(name) {
                RemoteSharedValue(name: name).erase()
            }
        }
    }

    /// A Lock Screen or Control Center command for a speaker.
    struct RemoteCommand: Codable, Sendable, Equatable {
        enum Action: Codable, Sendable, Equatable {
            /// A `players/cmd` name: play, pause, next, or previous.
            case playback(String)
            case seek(Double)
        }

        var id = UUID()
        let action: Action
        let playerID: String
        var sent = Date.now

        /// A suspended app receives the signal when it next runs. By then the command is history.
        func isCurrent(at date: Date = .now) -> Bool {
            abs(date.timeIntervalSince(sent)) < 4
        }
    }

    /// How the latest Lock Screen command went. The system shows no reason when one fails, so
    /// Settings does.
    struct RemoteControlReport: Codable, Sendable, Equatable {
        enum Outcome: String, Codable, Sendable {
            /// The running app sent it.
            case app
            /// The extension sent it to the server.
            case server
            /// The Lock Screen card sent it.
            case card
            case cardFailed
            /// iOS kept the extension off the local network while the app was suspended.
            case localNetworkDenied
            case unreachable
            /// The system ended the extension before the command finished.
            case interrupted
            case signedOut
            case rejected

            var succeeded: Bool {
                self == .app || self == .server || self == .card
            }
        }

        private static let value = RemoteSharedValue(name: "last-command")
        var outcome: Outcome
        var date = Date.now

        static func load() -> Self? {
            value.read().flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        }

        func save() {
            guard let data = try? JSONEncoder().encode(self) else { return }
            Self.value.write(data)
            RemoteActivityLog.add("command \(outcome.rawValue)")
        }
    }

    /// Whether the system player's extension can reach the server, which only it can find out. The
    /// app shows its own card when it can't; see `SpeakerCard`.
    struct RemoteReach: Codable, Sendable, Equatable {
        private static let value = RemoteSharedValue(name: "reach")
        let isReachable: Bool
        let addresses: [URL]
        var date: Date? = .now

        /// A VPN comes and goes, so neither answer lasts. Only the extension can find out, and it
        /// runs only while the system's player is used.
        func isCurrent(at now: Date = .now) -> Bool {
            date.map { now.timeIntervalSince($0) < (isReachable ? 600 : 3600) } ?? false
        }

        /// Nil when the extension hasn't tried these addresses lately.
        static func load(addresses: [ServerAddress]) -> Bool? {
            guard let reach = value.read().flatMap({ try? JSONDecoder().decode(Self.self, from: $0) }),
                  reach.isCurrent(), Set(reach.addresses) == Set(addresses.map(\.baseURL)) else { return nil }
            return reach.isReachable
        }

        static func save(_ isReachable: Bool, addresses: [ServerAddress]) {
            guard let data = try? JSONEncoder().encode(Self(
                isReachable: isReachable, addresses: addresses.map(\.baseURL)
            )) else { return }
            let changed = load(addresses: addresses) != isReachable
            value.write(data)
            if changed {
                RemoteActivityLog.add(isReachable ? "server reachable" : "server blocked")
            }
        }

        /// Whether the system's player controls the speaker, rather than the app's card.
        ///
        /// On screen, the system's player also runs to find out whether it reaches an address that
        /// works outside the home network. Once the app leaves the screen it can't change its mind,
        /// so then the system's player must have proven itself.
        static func usesSystemPlayer(reachable: Bool?, addresses: [ServerAddress], leaving: Bool) -> Bool {
            reachable ?? (!leaving && addresses.contains { !$0.isLocalNetwork })
        }
    }

    /// Recent Lock Screen artwork requests and command results, to copy from Settings into a bug
    /// report. Sizes, times, and error codes only: no songs or addresses.
    enum RemoteActivityLog {
        private static let value = RemoteSharedValue(name: "requests")
        private static let queue = DispatchQueue(label: "one.remote-artwork-log")

        static func add(_ entry: String, unlessLast: Bool = false) {
            let line = Date.now.formatted(.iso8601.time(includingFractionalSeconds: false)) + " " + entry
            queue.async {
                let previous = load().split(separator: "\n").map(String.init)
                if unlessLast, previous.last?.hasSuffix(" " + entry) == true {
                    return
                }
                let lines = previous.suffix(39) + [line]
                value.write(Data(lines.joined(separator: "\n").utf8))
            }
        }

        static func load() -> String {
            value.read().map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    /// Carries commands from the extension to the running app. The command itself travels through
    /// the Keychain group, so another app can't forge one; Darwin notifications only signal it.
    enum RemoteCommandRelay {
        private static let commandSignal = "com.lemonyclick.music-assistant-one.remote-command"
        private static let receiptSignal = "com.lemonyclick.music-assistant-one.remote-command-received"
        private static let value = RemoteSharedValue(name: "command")

        /// Extension: sends a command. Returns whether the app took it within a moment.
        static func send(_ command: RemoteCommand, timeout: Duration = .milliseconds(500)) async -> Bool {
            guard let data = try? JSONEncoder().encode(command), value.write(data) else { return false }
            let (receipts, continuation) = AsyncStream.makeStream(of: Bool.self)
            var token: Int32 = 0
            guard notify_register_dispatch(receiptSignal, &token, .global(), { _ in
                continuation.yield(true); continuation.finish()
            }) == NOTIFY_STATUS_OK else { return false }
            defer { notify_cancel(token) }
            notify_post(commandSignal)
            let expiry = Task {
                try? await Task.sleep(for: timeout)
                continuation.yield(false); continuation.finish()
            }
            defer { expiry.cancel() }
            let taken = await receipts.first { _ in true } ?? false
            if !taken {
                // The extension now sends it itself. An app that wakes later must not repeat it.
                value.write(Data())
            }
            return taken
        }

        /// App: receives commands while it runs, each once.
        @MainActor static func receive(_ handle: @escaping @MainActor (RemoteCommand) -> Bool) -> Int32? {
            var token: Int32 = 0
            let receiver = Receiver(handle: handle)
            let status = notify_register_dispatch(commandSignal, &token, .main) { _ in
                MainActor.assumeIsolated { receiver.receive() }
            }
            return status == NOTIFY_STATUS_OK ? token : nil
        }

        @MainActor private final class Receiver {
            let handle: @MainActor (RemoteCommand) -> Bool
            var last: UUID?
            init(handle: @escaping @MainActor (RemoteCommand) -> Bool) {
                self.handle = handle
            }

            func receive() {
                guard let data = value.read(), let command = try? JSONDecoder().decode(RemoteCommand.self, from: data),
                      command.id != last, command.isCurrent() else { return }
                last = command.id
                if handle(command) {
                    notify_post(receiptSignal)
                }
            }
        }
    }
#endif
