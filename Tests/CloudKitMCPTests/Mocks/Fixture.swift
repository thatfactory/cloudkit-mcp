import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// One isolated credential directory and a mock provider owned by each test.
final class Fixture: Sendable {
    static let config: JSON = [
        "id": "owner", "containerId": "iCloud.example", "environment": "development", "backend": "web-services",
        "authenticationMode": "web-user", "credentialRef": "owner", "allowedScopes": ["private", "shared"],
        "recordPolicy": [
            "allowedTypes": ["Item"], "queryableFields": ["label"],
            "readablePayloadFields": ["label", "asset", "other"],
        ],
    ]
    static let legacy: JSON = [
        "schemaVersion": 1, "class": "web-user", "apiToken": "synthetic-api", "webAuthenticationToken": "synthetic-web",
        "generation": 7, "principalEpoch": "synthetic-epoch", "principalRecordName": "synthetic-user",
    ]
    static let view: JSON = ["profileId": "owner", "scope": "private"]
    static let zone: JSON = ["zoneName": "custom", "ownerRecordName": "synthetic-owner"]
    static let query: JSON = ["view": view, "zone": zone, "recordType": "Item", "filters": []]
    static let records: JSON = ["view": view, "zone": zone, "recordNames": ["sample"]]

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: CredentialStore
    let provider: Provider
    let profile: Profile
    let session: Session
    let service: Diagnostics

    init(_ replies: [JSON] = [], credential: JSON = Fixture.legacy, authorize: Recovery.Authorize? = nil) throws {
        store = CredentialStore(directory.path)
        let profiles = try Profile.parse(["schemaVersion": 1, "profiles": [Self.config]])
        profile = try #require(profiles.first)
        provider = Provider(replies, store)
        let client = CloudKit(send: provider.send)
        let recovery = Recovery(store: store, client: client, authorize: authorize)
        session = Session(store: store, client: client, recovery: recovery)
        service = Diagnostics(profiles: profiles, session: session)
        if credential != .missing { try store.write("owner", Credential(credential)) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Drive the same schema check used by the MCP adapter.
    func call(_ name: String, _ input: JSON) async throws -> JSON {
        let tools = try Contract.document("tools.json")["tools"].values
        let schema = try #require(tools?.first { $0["name"].text == name }?["inputSchema"])
        return try await service.call(name, input, schema: schema)
    }

    /// An unexpected success should fail without exposing input or provider text.
    func failed(_ name: String, _ input: JSON) async -> JSON {
        do {
            _ = try await call(name, input)
            Issue.record("Expected a bounded failure")
            return .missing
        } catch { return Failure.safe(error).details }
    }

    /// Wait only while a synthetic attempt is expected to transition.
    func wait(_ state: JSON) async throws -> JSON {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            let result = await session.recovery.status(profile)
            if result["state"] == state { return result }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure.malformed
    }
}
