import CryptoKit
import Foundation

/// Who is signed in to which server. Both parts survive a new token, a new password, and a new
/// server address, so downloads and the device queue stay with the account.
public struct ServerAccount: Codable, Sendable, Equatable {
    public let serverID: String
    public let userID: String

    public init(serverID: String, userID: String) {
        self.serverID = serverID
        self.userID = userID
    }

    /// From the response to `MusicAssistantClient.connect`.
    public init?(session: JSONValue) {
        guard let server = session["server_id"].string, !server.isEmpty,
              let user = session["user"]["user_id"].string, !user.isEmpty else { return nil }
        self.init(serverID: server, userID: user)
    }

    /// A directory name for this account's offline audio.
    public var storageScope: String {
        SHA256.hash(data: Data(("account\n" + serverID + "\n" + userID).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The readable part of a Music Assistant access token. Nothing here is trusted for access; the
/// server decides. The app only uses it to renew a token before it expires.
public struct AccessToken: Sendable, Equatable {
    /// The server's name for this token, for revoking it without signing in with it.
    public let id: String?
    public let expires: Date?
    public let isLongLived: Bool

    public init?(_ token: String) {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text),
              let claims = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        id = claims["jti"].string
        expires = claims["exp"].double.map(Date.init(timeIntervalSince1970:))
        isLongLived = claims["is_long_lived"].bool == true
    }

    /// Sign-in sessions end after at most 90 days. Long-lived tokens last a year and never extend
    /// themselves, so replace them in the last quarter.
    public func needsRenewal(at date: Date = .now) -> Bool {
        guard isLongLived else { return true }
        return expires.map { $0.timeIntervalSince(date) < 90 * 24 * 60 * 60 } ?? false
    }
}
