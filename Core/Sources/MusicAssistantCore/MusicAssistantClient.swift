import Foundation

/// One authenticated control session. The server remains the source of truth.
public actor MusicAssistantClient {
    public nonisolated let events: AsyncStream<JSONValue>
    private let eventContinuation: AsyncStream<JSONValue>.Continuation
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var pending: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    private var timeouts: [String: Task<Void, Never>] = [:]
    private var chunks: [String: [JSONValue]] = [:]
    private var generation = UUID()

    public init(session: URLSession = .shared) {
        self.session = session
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    public static func login(server: ServerAddress, username: String, password: String) async throws -> String {
        var request = URLRequest(url: server.endpoint("auth/login"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object([
            "provider_id": .string("builtin"), "device_name": .string("Music Assistant One"),
            "credentials": .object(["username": .string(username), "password": .string(password)]),
        ]))
        let (data, response) = try await URLSession.shared.data(for: request)
        // A proxy or another web server answers with HTML, which isn't a sign-in error.
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw MAError.message(Self.notAServer)
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let token = json["token"].string else {
            throw MAError.message(json["error"].string ?? "Sign-in failed. Check your username and password.")
        }
        return token
    }

    static let notAServer = "This address did not return a Music Assistant server."

    /// The server's public description, including the `server_id` that stays the same when its
    /// address changes. Needs no sign-in.
    public static func info(server: ServerAddress, timeout: TimeInterval = 10) async throws -> JSONValue {
        var request = URLRequest(url: server.endpoint("info"))
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let info = try? JSONDecoder().decode(JSONValue.self, from: data), info["schema_version"].double != nil
        else { throw MAError.message(notAServer) }
        return info
    }

    /// Finds the server someone typed, filling in a missing port. Every candidate is asked at once;
    /// the best one that answers wins.
    public static func locate(_ input: String) async throws -> (address: ServerAddress, info: JSONValue) {
        let candidates = try ServerAddress.candidates(input)
        return try await withThrowingTaskGroup(of: (Int, Result<JSONValue, any Error>).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    do { return try await (index, .success(info(server: candidate))) }
                    catch { return (index, .failure(error)) }
                }
            }
            var results: [Int: Result<JSONValue, any Error>] = [:]
            for try await (index, result) in group {
                results[index] = result
                // The best candidate that could still answer.
                for position in candidates.indices {
                    guard let known = results[position] else { break }
                    if case let .success(info) = known {
                        group.cancelAll()
                        return (candidates[position], info)
                    }
                }
            }
            try Task.checkCancellation()
            // Report the most useful failure: an answer from something else, over no answer at all.
            let failures = candidates.indices.compactMap { index -> (any Error)? in
                if case let .failure(error)? = results[index] {
                    return error
                }
                return nil
            }
            if failures.contains(where: { ($0 as? URLError)?.code == .appTransportSecurityRequiresSecureConnection }) {
                throw MAError
                    .message(
                        "Use an https address for a server on the internet. Your sign-in would be readable over http."
                    )
            }
            throw failures.first { $0 is MAError } ?? failures.first ?? MAError.message(notAServer)
        }
    }

    /// Opens an authenticated session. Returns the server's description with the signed-in `user`.
    /// Throws `MAError.signInRequired` when the server rejects the token.
    /// With `serverID`, a different server never receives the token. On another network, a private
    /// address such as 192.168.1.10 can belong to anyone.
    public func connect(
        server: ServerAddress,
        token: String,
        serverID: String? = nil
    ) async throws -> JSONValue {
        disconnect()
        let epoch = UUID()
        generation = epoch
        var request = URLRequest(url: server.endpoint("ws", websocket: true))
        request.timeoutInterval = 15
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        socket = ws
        ws.resume()
        // A bounded greeting wait also handles servers that accept a socket but never speak MA.
        let deadline = Task {
            try? await Task.sleep(for: .seconds(15)); if !Task.isCancelled {
                ws.cancel(
                    with: .goingAway,
                    reason: nil
                )
            }
        }
        defer { deadline.cancel() }
        do {
            let info = try await Self.parse(ws.receive())
            try Task.checkCancellation()
            guard generation == epoch else { throw CancellationError() }
            guard let schema = info["schema_version"].double
            else { throw MAError.message(Self.notAServer) }
            guard schema >= 28, (info["min_supported_schema_version"].double ?? 28) <= 65 else {
                throw MAError
                    .message("This Music Assistant API version is not supported. This build supports schemas 28–65.")
            }
            if let serverID, let answered = info["server_id"].string, answered != serverID {
                throw MAError.message("A different server answered at this address.")
            }
            receiver = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        let message = try await Self.parse(ws.receive())
                        await self?.receive(message, generation: epoch)
                    }
                } catch { await self?.connectionLost(generation: epoch) }
            }
            let session = try await command("auth", args: ["token": .string(token)])
            try Task.checkCancellation()
            guard generation == epoch else { throw CancellationError() }
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(25))
                        try await Self.ping { ws.sendPing(pongReceiveHandler: $0) }
                    } catch {
                        if !Task.isCancelled {
                            await self?.connectionLost(generation: epoch)
                        }
                        return
                    }
                }
            }
            return info.merging(["user": session["user"]])
        } catch {
            if generation == epoch {
                disconnect()
            }
            throw error
        }
    }

    /// Waits for one reply. URLSession can call a ping's handler twice, or never, when the
    /// connection drops while the app is suspended; a continuation would crash or wait forever.
    static func ping(
        timeout: Duration = .seconds(15),
        send: (@escaping @Sendable ((any Error)?) -> Void) -> Void
    ) async throws {
        let (replies, reply) = AsyncThrowingStream.makeStream(of: Void.self)
        send { error in
            if error == nil {
                reply.yield()
            }
            reply.finish(throwing: error)
        }
        let expiry = Task {
            try await Task.sleep(for: timeout)
            reply.finish(throwing: URLError(.timedOut))
        }
        defer { expiry.cancel() }
        for try await _ in replies {
            return
        }
        try Task.checkCancellation()
    }

    public func command(_ name: String, args: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let socket else { throw MAError.message("Connect to Music Assistant to continue.") }
        try Task.checkCancellation()
        let id = UUID().uuidString
        let payload = try JSONEncoder().encode(JSONValue.object([
            "message_id": .string(id), "command": .string(name), "args": .object(args),
        ]))
        let text = String(decoding: payload, as: UTF8.self)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                timeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    await self?.finish(
                        id,
                        result: .failure(MAError.message("Music Assistant took too long to respond. Try again."))
                    )
                }
                Task { [weak self] in
                    do { try await socket.send(.string(text)) }
                    catch { await self?.finish(id, result: .failure(error)) }
                }
            }
        } onCancel: {
            Task { await self.finish(id, result: .failure(CancellationError())) }
        }
    }

    public func disconnect() {
        generation = UUID()
        receiver?.cancel(); receiver = nil
        heartbeat?.cancel(); heartbeat = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        for id in Array(pending.keys) {
            finish(
                id,
                result: .failure(MAError.message("Disconnected from Music Assistant."))
            )
        }
    }

    private func connectionLost(generation: UUID) {
        guard generation == self.generation else { return }
        disconnect()
        eventContinuation.yield(.object(["event": .string("connection_lost")]))
    }

    private func receive(_ message: JSONValue, generation: UUID) {
        guard generation == self.generation else { return }
        guard let id = message["message_id"].string else {
            eventContinuation.yield(message)
            return
        }
        guard pending[id] != nil else { return }
        if message["error_code"] != .null {
            finish(id, result: .failure(Self.error(message)))
        } else if message["partial"].bool == true {
            chunks[id, default: []].append(contentsOf: message["result"].array)
        } else if let previous = chunks[id] {
            finish(id, result: .success(.array(previous + message["result"].array)))
        } else {
            finish(id, result: .success(message["result"]))
        }
    }

    /// 20, 21 and 23: authentication required, authentication failed, and invalid or expired token.
    private static func error(_ message: JSONValue) -> MAError {
        if let code = message["error_code"].double, [20, 21, 23].contains(code) {
            return .signInRequired
        }
        return .message(
            message["details"].string ?? message["error"].string ?? "Music Assistant couldn’t complete this request."
        )
    }

    private func finish(_ id: String, result: Result<JSONValue, any Error>) {
        timeouts.removeValue(forKey: id)?.cancel()
        chunks.removeValue(forKey: id)
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    private static func parse(_ message: URLSessionWebSocketTask.Message) throws -> JSONValue {
        let data: Data
        switch message {
        case let .string(text): data = Data(text.utf8)
        case let .data(bytes): data = bytes
        @unknown default: throw MAError.message("Unsupported server message.")
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}
