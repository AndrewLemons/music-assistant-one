import Foundation
import MusicAssistantCore

/// The signed-in server, as remembered between launches. The access token is in Keychain.
struct SavedServer: Equatable {
    /// The usual address, tried first.
    var address: ServerAddress
    /// An optional address for when the usual one can't be reached, such as away from home.
    var awayAddress: ServerAddress?
    /// Known after the first connection. It outlives a new address, token, or password.
    var account: ServerAccount?
    /// Prefills signing in again.
    var username: String?
    /// The app created its token, so it may renew it, and revoke it on sign-out. A token someone
    /// pasted may be in use elsewhere.
    var ownsToken = false

    var addresses: [ServerAddress] {
        [address] + (awayAddress.map { [$0] } ?? [])
    }

    private static let addressKey = "serverAddress"
    private static let detailsKey = "serverDetails"

    private struct Details: Codable {
        var awayAddress: ServerAddress?
        var account: ServerAccount?
        var username: String?
        var ownsToken: Bool
    }

    static func load(from defaults: UserDefaults = .standard) -> SavedServer? {
        guard let saved = defaults.string(forKey: addressKey), let address = try? ServerAddress(saved)
        else { return nil }
        var server = SavedServer(address: address)
        if let data = defaults.data(forKey: detailsKey),
           let details = try? JSONDecoder().decode(Details.self, from: data)
        {
            server.awayAddress = details.awayAddress
            server.account = details.account
            server.username = details.username
            server.ownsToken = details.ownsToken
        }
        return server
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(address.baseURL.absoluteString, forKey: Self.addressKey)
        let details = Details(
            awayAddress: awayAddress,
            account: account,
            username: username,
            ownsToken: ownsToken
        )
        if let data = try? JSONEncoder().encode(details) {
            defaults.set(data, forKey: Self.detailsKey)
        }
    }

    static func erase(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: addressKey)
        defaults.removeObject(forKey: detailsKey)
    }
}
