import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// Cross-check the shipped policy, schema, documentation and source registry.
struct ContractTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test func discoveryAndResources() async throws {
        let fixture = try Fixture(credential: .missing)
        let context = try await fixture.call("get_context", [:])
        #expect(context["authenticationAttempted"] == false)
        #expect(context["remoteProbeAttempted"] == false)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        let capabilities = try Contract.document("capabilities.json")
        let manifest = try JSON.parse(Data(contentsOf: root.appendingPathComponent("package.json")))
        #expect(capabilities["version"].text == Connector.version)
        #expect(manifest["version"] == capabilities["version"])
        let tools = try #require(try Contract.document("tools.json")["tools"].values)
        #expect(tools.count == 13)
        #expect(tools.map { $0["name"] } == capabilities["tools"].values)
        let guide = try String(
            contentsOf: root.appendingPathComponent("Documentation/Capabilities.md"), encoding: .utf8)
        let names = guide.components(separatedBy: "\n").filter { $0.hasPrefix("| `") }.compactMap {
            $0.split(separator: "`").dropFirst().first.map(String.init)
        }
        #expect(names == capabilities["tools"].strings)
        for tool in tools {
            let read = tool["name"] != "recover_session"
            #expect(
                tool["annotations"] == [
                    "readOnlyHint": .bool(read), "destructiveHint": false, "idempotentHint": .bool(read),
                    "openWorldHint": true,
                ])
        }
        #expect(try Contract.document("resources.json")["resources"].values?.count == 4)
        #expect(try Contract.document("schemas/result-envelope.json")["$id"] == "cloudkit://schemas/result-envelope")
        let resource = String(decoding: try Contract.bytes("troubleshooting.md"), as: UTF8.self)
        #expect(resource.contains("Act As iCloud Account"))
        #expect(resource.contains("Do not alter schema"))
    }

    @Test func operationPolicy() throws {
        let capabilities = try Contract.document("capabilities.json")
        let provenance = try JSON.parse(Data(contentsOf: root.appendingPathComponent("contracts/provenance.json")))
        let policy = try JSON.parse(Data(contentsOf: root.appendingPathComponent("contracts/operation-policy.json")))
        let entries = try #require(policy["operations"].values)
        #expect(entries.count == 8)
        #expect(entries.count == Operation.allCases.count)
        for operation in Operation.allCases {
            let entry = try #require(entries.first { $0["id"].text == String(describing: operation) })
            #expect(entry["method"].text == operation.method.rawValue)
            #expect(
                entry["path"].text == (operation == .probeCurrentUser ? "public/" : "{scope}/") + operation.rawValue)
            #expect(entry["effect"] == "read")
            #expect(entry["implementationStatus"] == "implemented")
            for (name, mode) in [
                ("serverKey", "server-key"), ("apiTokenWebUser", "web-user"), ("apiTokenPublic", "api-token-public"),
            ] {
                for scope in ["public", "private", "shared"] {
                    let allowed =
                        entry["credentials"].strings.contains(name) && entry["documentedScopes"].strings.contains(scope)
                        && (mode == "web-user" || scope == "public")
                    do {
                        try operation.validate(mode: mode, scope: scope)
                        #expect(allowed)
                    } catch { #expect(!allowed) }
                }
            }
            let published = try #require(capabilities["backendOperations"].values?.first { $0["id"] == entry["id"] })
            for key in [
                "documentedScopes", "implementationStatus", "liveVerificationStatus", "liveVerifiedScopes",
                "lastObservedAt",
            ] { #expect(published[key] == entry[key]) }
            #expect(published["unverifiedScopes"].strings == entry["unverifiedScopes"].strings)
            let scopes = Set(entry["documentedScopes"].strings + entry["unverifiedScopes"].strings)
            let verified = Set(entry["liveVerifiedScopes"].strings)
            #expect(verified.isSubset(of: scopes))
            #expect(
                entry["liveVerificationStatus"]
                    == (verified.isEmpty ? "notVerified" : verified == scopes ? "verified" : "partiallyVerified"))
            #expect(verified.isEmpty == (entry["lastObservedAt"] == .missing))
        }
        let recovery = capabilities["authentication"]["webUser"]["recovery"]
        #expect(recovery["implemented"] == true)
        #expect(recovery["callbackOrigin"] == "https://cdn.apple-cloudkit.com")
        #expect(recovery["callbackMode"] == "post-message")
        #expect(recovery["lastObservedAt"] == provenance["recoveryEvidence"]["observedAt"])
        #expect(provenance["recoveryEvidence"]["status"] == "samePrincipalRecoveryVerified")
        #expect(provenance["liveEvidence"]["status"] == "coreWorkflowVerified")
        #expect(provenance["backendDecision"]["status"] == "selectedAndCoreWorkflowLiveVerified")
        #expect(provenance["sources"].values?.contains { $0["id"] == "A8" } == true)
        #expect(capabilities["authentication"]["serverKey"]["liveVerifiedScopes"] == [])
    }

    @Test(arguments: [
        "unknown", "scope", "duplicate", "binding", "query", "traversal", "inlineToken", "field", "empty",
    ])
    func invalidConfiguration(_ scenario: String) throws {
        var config = Fixture.config
        var entries: [JSON] = []
        switch scenario {
        case "unknown": config["unknown"] = true
        case "scope": config["authenticationMode"] = "server-key"
        case "duplicate": entries.append(config)
        case "binding":
            entries.append(config)
            config["id"] = "another"
            config["environment"] = "production"
        case "query": config["recordPolicy"]["allowedTypes"] = []
        case "traversal": config["credentialRef"] = "../slot"
        case "inlineToken": config["apiToken"] = "synthetic"
        case "field": config["recordPolicy"]["allowedTypes"] = ["/"]
        default: config["allowedScopes"] = []
        }
        entries.append(config)
        #expect(throws: Failure.self) { try Profile.parse(["schemaVersion": 1, "profiles": .array(entries)]) }
    }

    @Test func defaultsAndLogs() throws {
        var config = Fixture.config
        config["recordPolicy"] = .missing
        let policy = try Profile.parse(["schemaVersion": 1, "profiles": [config]])[0].policy
        #expect(
            policy == [
                "allowedTypes": [], "queryableFields": [], "readablePayloadFields": [], "discloseRecordNames": false,
                "discloseZoneNames": false,
            ])
        for event in Event.allCases { #expect(event.message == "🗄️ cloudkit | outcome=" + event.rawValue) }
    }
}
