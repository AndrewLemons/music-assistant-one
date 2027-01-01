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

    /// The current song's artwork, as the app fetched it.
    struct SharedArtwork: Codable, Sendable, Equatable {
        /// The artwork URL, which identifies the image.
        let id: String
        let data: Data

        private static let value = RemoteSharedValue(name: "artwork")

        static func load(id: String) -> Data? {
            guard let saved = value.read(), let artwork = try? PropertyListDecoder().decode(Self.self, from: saved),
                  artwork.id == id else { return nil }
            return artwork.data
        }

        @discardableResult func save() -> Bool {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(self) else { return false }
            return Self.value.write(data)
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
            /// iOS kept the extension off the local network while the app was suspended.
            case localNetworkDenied
            case unreachable
            case signedOut
            case rejected

            var succeeded: Bool {
                self == .app || self == .server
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
        }
    }

    /// Carries commands from the extension to the running app. The command itself travels through
    /// the Keychain group, so another app can't forge one; Darwin notifications only signal it.
    enum RemoteCommandRelay {
        private static let commandSignal = "com.lemonyclick.music-assistant-one.remote-command"
        private static let receiptSignal = "com.lemonyclick.music-assistant-one.remote-command-received"
        private static let value = RemoteSharedValue(name: "command")

        /// Extension: sends a command. Returns whether the app took it within a moment.
        static func send(_ command: RemoteCommand, timeout: Duration = .milliseconds(800)) async -> Bool {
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
