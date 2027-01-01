import Foundation
@testable import MusicAssistantCore
import Testing

@Test func rejectedTokensAreDistinctFromOtherFailures() async throws {
    let server = try FixtureServer()
    let client = MusicAssistantClient()
    await #expect {
        try await client.connect(server: server.address, token: "expired")
    } throws: { ($0 as? MAError)?.isSignInRequired == true }
    let session = try await client.connect(server: server.address, token: "fixture-token")
    #expect(ServerAccount(session: session) == ServerAccount(serverID: "test", userID: "listener"))
    await #expect { try await client.command("fail") } throws: { ($0 as? MAError)?.isSignInRequired == false }
    await client.disconnect()
}

@Test func aDifferentServerNeverReceivesTheToken() async throws {
    let server = try FixtureServer()
    let client = MusicAssistantClient()
    await #expect {
        // The fixture would reject this token; the identity check fails first.
        try await client.connect(server: server.address, token: "expired", serverID: "home")
    } throws: { ($0 as? MAError)?.isSignInRequired == false }
    _ = try await client.connect(server: server.address, token: "fixture-token", serverID: "test")
    await client.disconnect()
}

@Test func locatingAServerFillsInThePort() async throws {
    #expect(try ServerAddress.candidates("192.168.1.10").map(\.baseURL.absoluteString) == [
        "http://192.168.1.10:8095", "http://192.168.1.10",
    ])
    #expect(try ServerAddress.candidates("music.example.com").map(\.baseURL.absoluteString) == [
        "https://music.example.com", "https://music.example.com:8095",
    ])
    // A port or a path is deliberate.
    #expect(try ServerAddress.candidates("192.168.1.10:9000").count == 1)
    #expect(try ServerAddress.candidates("music.example.com/music").count == 1)

    let fixture = try FixtureServer()
    let found = try await MusicAssistantClient.locate(fixture.address.baseURL.absoluteString)
    #expect(found.address == fixture.address)
    #expect(found.info["server_id"].string == "test")
    await #expect(throws: (any Error).self) { try await MusicAssistantClient.locate("http://127.0.0.1:1") }
}

@Test(arguments: [
    ("192.168.1.10:8095", true), ("10.0.0.2", true), ("172.20.0.3", true), ("172.32.0.3", false),
    ("127.0.0.1", true), ("169.254.1.1", true), ("homeassistant.local:8095", true), ("music.lan", true),
    ("nas", true), ("http://[fe80::1]:8095", true), ("http://[fd12::1]", true),
    ("http://100.101.102.103:8095", false), ("http://[fd7a:115c:a1e0::1]:8095", false),
    ("music.example.com", false), ("box.tailnet.ts.net", false), ("http://203.0.113.9:8095", false),
]) func privateAddressesWorkOnlyAtHome(_ address: String, _ local: Bool) throws {
    #expect(try ServerAddress(address).isLocalNetwork == local)
}

@Test func addressesWithoutASchemeUseHTTPOnlyForHomeNetworks() throws {
    #expect(try ServerAddress("nas:8095").baseURL.scheme == "http")
    #expect(try ServerAddress("music.lan").baseURL.scheme == "http")
    #expect(try ServerAddress("music.example.com").baseURL.scheme == "https")
}

@Test func storageFollowsTheAccount() {
    let account = ServerAccount(serverID: "server", userID: "user")
    #expect(account.storageScope == ServerAccount(serverID: "server", userID: "user").storageScope)
    #expect(account.storageScope != ServerAccount(serverID: "server", userID: "other").storageScope)
    #expect(account.storageScope.count == 64)
    #expect(ServerAccount(session: .object(["server_id": .string("server")])) == nil)
}

@Test func storageMovesOnceAndIsNeverReplaced() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = root.appendingPathComponent("old"), new = root.appendingPathComponent("new")
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    try Data("song".utf8).write(to: old.appendingPathComponent("song"))
    try AudioFileStore.move(old, to: new)
    #expect(try Data(contentsOf: new.appendingPathComponent("song")) == Data("song".utf8))
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    try AudioFileStore.move(old, to: new)
    #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent("song").path))
    try AudioFileStore.move(root.appendingPathComponent("missing"), to: root.appendingPathComponent("other"))
}

@Test func tokensRenewBeforeTheyExpire() throws {
    func token(_ claims: String) -> String {
        let payload = Data(claims.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let signIn = try #require(AccessToken(token(#"{"jti":"a","exp":1807000000,"is_long_lived":false}"#)))
    #expect(signIn.id == "a")
    #expect(signIn.needsRenewal(at: now))
    let fresh = try #require(AccessToken(token(#"{"jti":"b","exp":1831000000,"is_long_lived":true}"#)))
    #expect(!fresh.needsRenewal(at: now))
    #expect(fresh.needsRenewal(at: now + 300 * 24 * 60 * 60))
    #expect(AccessToken("opaque") == nil)
}
