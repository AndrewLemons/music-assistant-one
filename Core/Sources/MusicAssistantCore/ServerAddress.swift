import Foundation

public struct ServerAddress: Sendable, Equatable, Codable {
    public let baseURL: URL
    public init(_ input: String) throws {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") {
            let authority = text.split(separator: "/").first.map(String.init) ?? text
            let host = URLComponents(string: "https://" + authority)?.host?.lowercased() ?? ""
            // Home servers rarely have certificates, and an address literal can't have a public one.
            let plain = Self.isLocal(host: host) || Self.ipv4(host) != nil || host.contains(":")
            text = (plain ? "http://" : "https://") + text
        }
        guard var parts = URLComponents(string: text), ["http", "https"].contains(parts.scheme),
              let host = parts.host, !host.isEmpty, !host.contains(" "),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else {
            throw MAError
                .message("Enter a server address, such as https://music.example.com or http://192.168.1.10:8095.")
        }
        while parts.path.hasSuffix("/") {
            parts.path.removeLast()
        }
        guard let url = parts.url else { throw MAError.message("This server address isn’t valid.") }
        baseURL = url
    }

    /// Addresses to try for what someone typed, best first. Music Assistant listens on port 8095,
    /// which is easy to leave out. An `https` address never falls back to `http`.
    public static func candidates(_ input: String) throws -> [ServerAddress] {
        let typed = try ServerAddress(input)
        guard let parts = URLComponents(url: typed.baseURL, resolvingAgainstBaseURL: false), parts.port == nil,
              parts.path.isEmpty else { return [typed] }
        var standard = parts
        standard.port = defaultPort
        guard let url = standard.url, let withPort = try? ServerAddress(url.absoluteString) else { return [typed] }
        return parts.scheme == "http" ? [withPort, typed] : [typed, withPort]
    }

    public static let defaultPort = 8095

    /// Whether the address only works on the server's own network: a private or link-local address,
    /// a `.local` or router-assigned name, or a name without a domain. VPN addresses, such as
    /// Tailscale's 100.64.0.0/10, work from anywhere the VPN does.
    public var isLocalNetwork: Bool {
        Self.isLocal(host: baseURL.host()?.lowercased() ?? "")
    }

    private static func isLocal(host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let octets = ipv4(host) {
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (192, 168), (169, 254), (172, 16 ... 31): return true
            default: return false
            }
        }
        if host.contains(":") {
            // Loopback, link-local (fe80::/10), and unique local (fc00::/7) addresses. Tailscale
            // uses its own unique local prefix.
            if host.hasPrefix("fd7a:115c:a1e0:") {
                return false
            }
            return host == "::1" || ["fe8", "fe9", "fea", "feb", "fc", "fd"].contains { host.hasPrefix($0) }
        }
        return !host.contains(".") ||
            [".local", ".lan", ".home", ".internal", ".home.arpa", ".localdomain"].contains { host.hasSuffix($0) }
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { part in
            !part.isEmpty && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) ? Int(part) : nil
        }
        return parts.count == 4 && octets.count == 4 && octets.allSatisfy { (0 ... 255).contains($0) } ? octets : nil
    }

    public func endpoint(_ path: String, websocket: Bool = false) -> URL {
        let url = baseURL.appendingPathComponent(path)
        guard websocket else { return url }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        return parts.url!
    }
}
