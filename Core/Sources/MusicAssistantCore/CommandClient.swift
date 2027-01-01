import Foundation

/// Sends single commands over HTTP, without a session or events. The Lock Screen extension uses
/// it: the system allows that process too little memory for a live connection and the full player list.
public actor CommandClient {
    private let session: URLSession
    /// The address that last answered as the right server. Networks change, so it is asked again.
    private var verified: (address: ServerAddress, date: Date)?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Only a server that identifies itself as `serverID` receives the token. On another network,
    /// a private address such as 192.168.1.10 can belong to anyone.
    public func command(
        _ name: String,
        args: [String: JSONValue],
        addresses: [ServerAddress],
        token: String,
        serverID: String?
    ) async throws -> JSONValue {
        let address: ServerAddress = if let verified, addresses.contains(verified.address),
                                        abs(verified.date.timeIntervalSinceNow) < 30
        {
            verified.address
        } else {
            try await Self.find(addresses, serverID: serverID)
        }
        // A command isn't repeated when it fails: it may have run, and Next would skip twice.
        verified = nil
        let result = try await send(name, args: args, to: address, token: token)
        verified = (address, .now)
        return result
    }

    private static func find(_ addresses: [ServerAddress], serverID: String?) async throws -> ServerAddress {
        try await withThrowingTaskGroup(of: Result<ServerAddress, any Error>.self) { group in
            for address in addresses {
                group.addTask {
                    do {
                        let info = try await MusicAssistantClient.info(server: address, timeout: 5)
                        if let serverID, info["server_id"].string != serverID {
                            throw MAError.message("A different server answered at this address.")
                        }
                        return .success(address)
                    } catch { return .failure(error) }
                }
            }
            var failure: (any Error)?
            for try await result in group {
                switch result {
                case let .success(address):
                    group.cancelAll()
                    return address
                case let .failure(error): failure = failure ?? error
                }
            }
            try Task.checkCancellation()
            throw failure ?? URLError(.cannotConnectToHost)
        }
    }

    private func send(
        _ name: String,
        args: [String: JSONValue],
        to address: ServerAddress,
        token: String
    ) async throws -> JSONValue {
        var request = URLRequest(url: address.endpoint("api"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(JSONValue.object([
            "message_id": .string(UUID().uuidString), "command": .string(name), "args": .object(args),
        ]))
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            throw MAError.signInRequired
        }
        guard (200 ..< 300).contains(status) else {
            throw MAError.message("Music Assistant couldn’t complete this request.")
        }
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }
}
