import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// Compare only owner-aware, independently authorized observations.
struct ComparisonTests {
    @Test(arguments: [
        "matching", "missing", "bothMissing", "omitted", "denied", "failure", "same", "different", "zone",
        "environment",
    ])
    func comparison(_ scenario: String) async throws {
        let fixture = try Fixture()
        var other = Fixture.config
        other["id"] = "other"
        other["credentialRef"] = "second"
        if scenario == "environment" { other["environment"] = "production" }
        let profiles = try Profile.parse(["schemaVersion": 1, "profiles": [Fixture.config, other]])
        var principal = Fixture.legacy
        principal["principalEpoch"] = "another"
        if scenario != "same" { principal["principalRecordName"] = "another" }
        try fixture.store.write("second", Credential(principal))
        let provider = CloudKit { request, _ in
            let right = request.path?.contains("/shared/") == true
            var item: JSON = ["recordName": "known", "recordChangeTag": "current"]
            if scenario == "bothMissing" || (right && scenario == "missing") { item["serverErrorCode"] = "NOT_FOUND" }
            if right && scenario == "denied" { item["serverErrorCode"] = "ACCESS_DENIED" }
            if right && scenario == "different" { item["recordChangeTag"] = "different" }
            var response = HTTPResponse(status: right && scenario == "failure" ? .forbidden : .ok)
            response.headerFields[HTTPField.Name("X-Apple-CloudKit-Web-Auth-Token")!] = "rotated"
            let records: JSON = right && scenario == "omitted" ? [] : [item]
            return (response, try JSON.object(["records": records]).data())
        }
        let session = Session(store: fixture.store, client: provider, recovery: fixture.session.recovery)
        let service = Diagnostics(profiles: profiles, session: session)
        let right: JSON = scenario == "zone" ? ["zoneName": "custom", "ownerRecordName": "another"] : Fixture.zone
        let input: JSON = [
            "left": Fixture.view, "leftZone": Fixture.zone, "right": ["profileId": "other", "scope": "shared"],
            "rightZone": right, "recordNames": ["known"],
        ]
        let schema = try #require(
            try Contract.document("tools.json")["tools"].values?.first { $0["name"] == "compare_views" }?["inputSchema"]
        )
        let result = try await service.call("compare_views", input, schema: schema)
        let category = try #require(result["conclusions"].values?.first?["category"])
        switch scenario {
        case "matching": #expect(category == "matchingObservedMetadata")
        case "missing": #expect(category == "visibilityMismatch")
        case "bothMissing": #expect(category == "uploadFailureNotEstablished")
        case "environment": #expect(category == "environmentMismatch")
        default: #expect(category == "inconclusive")
        }
        #expect(result["samePrincipal"] == .bool(scenario == "same"))
        if scenario == "failure" {
            #expect(result["right"]["errorCode"] == "permissionDenied")
            #expect(result["left"]["status"] == "fulfilled")
        }
    }
}
