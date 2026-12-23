import CryptoKit
import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// Validate transport policy without contacting the provider.
struct TransportTests {
    @Test func signedBodyAndPath() async throws {
        let fixture = try Fixture([["records": []]])
        let key = P256.Signing.PrivateKey()
        let credential: JSON = [
            "class": "server-key", "keyId": "fixture", "privateKeyPem": .string(key.pemRepresentation),
        ]
        let body: JSON = ["records": [["recordName": "example"]]]
        _ = try await fixture.session.client.execute(
            .lookupRecords, profile: fixture.profile, scope: "public", credential: credential, body: body)
        let request = try #require(await fixture.provider.requests.first)
        #expect(request.method == .post)
        #expect(request.scheme == "https")
        #expect(request.authority == "api.apple-cloudkit.com")
        let path = try #require(request.path)
        #expect(path == "/database/1/iCloud.example/development/public/records/lookup")
        let timestamp = try #require(request.headerFields[HTTPField.Name("X-Apple-CloudKit-Request-ISO8601Date")!])
        let signature = try #require(request.headerFields[HTTPField.Name("X-Apple-CloudKit-Request-SignatureV1")!])
        let digest = Data(SHA256.hash(data: try body.data())).base64EncodedString()
        let signed = try P256.Signing.ECDSASignature(derRepresentation: #require(Data(base64Encoded: signature)))
        #expect(key.publicKey.isValidSignature(signed, for: Data("\(timestamp):\(digest):\(path)".utf8)))
        await #expect(throws: Failure.self) {
            try await fixture.session.client.execute(
                .listZones, profile: fixture.profile, scope: "public", credential: ["class": "server-key"])
        }
        #expect(await fixture.provider.requests.count == 1)
    }

    @Test(arguments: [
        "redirect", "oversized", "malformed", "invalidUTF8", "challenge", "unexpected", "forbidden", "body",
    ])
    func failureBounds(_ scenario: String) async throws {
        let fixture = try Fixture()
        let client = CloudKit { _, _ in
            switch scenario {
            case "redirect": return (HTTPResponse(status: .found), Data())
            case "oversized": return (HTTPResponse(status: .forbidden), Data(repeating: 1, count: 4_194_305))
            case "malformed": return (HTTPResponse(status: .ok), Data("{".utf8))
            case "invalidUTF8": return (HTTPResponse(status: .ok), Data([255, 0, 254]))
            case "challenge":
                return (
                    HTTPResponse(status: .misdirectedRequest),
                    try JSON.object([
                        "serverErrorCode": "AUTHENTICATION_REQUIRED", "redirectURL": "https://idmsa.apple.com/auth",
                    ]).data()
                )
            case "unexpected": return (HTTPResponse(status: .misdirectedRequest), Data())
            case "forbidden": return (HTTPResponse(status: .forbidden), Data())
            default:
                Issue.record("oversized request dispatched")
                throw Failure.invalid
            }
        }
        let credential: JSON = ["class": "api-token-public", "apiToken": "fixture"]
        do {
            let response = try await client.execute(
                scenario == "body" ? .lookupRecords : .probeCurrentUser, profile: fixture.profile, scope: "public",
                credential: credential, body: ["blob": .string(String(repeating: "x", count: 65536))])
            if scenario == "challenge" {
                #expect(response.error == nil)
            } else if scenario == "forbidden" {
                #expect(response.error?.code == "permissionDenied")
            } else {
                #expect(scenario == "unexpected")
                #expect(response.error != nil)
            }
        } catch {
            let code = Failure.safe(error).code
            #expect(
                code
                    == (scenario == "body"
                        ? "invalidInput" : scenario == "oversized" ? "responseBoundExceeded" : "malformedResponse"))
        }
    }

    @Test func publicChallengeAndTokenEncoding() async throws {
        let fixture = try Fixture([
            [
                "status": 421, "serverErrorCode": "AUTHENTICATION_REQUIRED",
                "redirectURL": "https://idmsa.apple.com/auth",
            ]
        ])
        var config = Fixture.config
        config["authenticationMode"] = "api-token-public"
        config["allowedScopes"] = ["public"]
        let profiles = try Profile.parse(["schemaVersion": 1, "profiles": [config]])
        try fixture.store.write(
            "owner",
            Credential([
                "class": "api-token-public", "schemaVersion": 1, "generation": 0, "apiToken": "fake+token&safe",
            ]))
        let diagnostic = Diagnostics(profiles: profiles, session: fixture.session)
        let schema = try #require(
            try Contract.document("tools.json")["tools"].values?.first { $0["name"] == "probe_access" }?["inputSchema"])
        let result = try await diagnostic.call(
            "probe_access", ["view": ["profileId": "owner", "scope": "public"]], schema: schema)
        #expect(result["data"]["accessible"] == false)
        #expect(result["data"]["apiTokenAccepted"] == true)
        let request = try #require(await fixture.provider.requests.first)
        #expect(request.method == .get)
        #expect(request.path?.hasSuffix("ckAPIToken=fake%2Btoken%26safe") == true)
        #expect(await fixture.provider.bodies.first == .missing)
    }

    @Test(arguments: [
        "http://idmsa.apple.com/", "https://wrong.example/", "https://idmsa.apple.com@example.invalid/",
        "https://idmsa.apple.com:8080/",
    ])
    func challengeAllowlist(_ target: String) async throws {
        let fixture = try Fixture([
            ["status": 421, "serverErrorCode": "AUTHENTICATION_REQUIRED", "redirectURL": .string(target)]
        ])
        await #expect(throws: Failure.self) {
            try await fixture.session.client.challenge(
                fixture.profile, apiToken: "synthetic", origin: "http://127.0.0.1:8080")
        }
    }
}
