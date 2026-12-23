import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// Exercise the storage format, suspension, recovery and interruption without Apple credentials.
struct SessionTests {
    @Test func ownerOnlyAtomicStorage() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let slot = fixture.directory.appendingPathComponent("owner.json")
        let manager = FileManager.default
        #expect(try manager.attributesOfItem(atPath: fixture.directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try manager.attributesOfItem(atPath: slot.path)[.posixPermissions] as? Int == 0o600)
        #expect(store.status("owner")["principalBound"] == true)
        try manager.createSymbolicLink(
            at: fixture.directory.appendingPathComponent("alias.json"), withDestinationURL: slot)
        #expect(throws: Failure.self) { try store.read("alias") }
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: slot.path)
        #expect(throws: Failure.self) { try store.read("owner") }
        #expect(throws: Failure.self) { try store.read("../owner") }
        try await store.replace("owner", with: nil)
        #expect(store.status("owner")["available"] == false)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path)
        #expect(throws: Failure.self) { try store.initialize() }
    }

    @Test func reclaimOnlyProvenDeadLock() async throws {
        let fixture = try Fixture()
        let lock = fixture.directory.appendingPathComponent("owner.json.lock")
        let manager = FileManager.default
        try manager.createDirectory(
            at: lock, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: lock.path)
        await #expect(throws: Failure.self) {
            try await fixture.store.leased("owner") { Issue.record("unowned lock reclaimed") }
        }
        let dead: JSON = ["host": .string(Reservation.host), "pid": 2_147_483_647]
        let owner = lock.appendingPathComponent(Reservation.nonce() + ".json")
        try dead.data().write(to: owner)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        try await fixture.store.leased("owner") {
            let current = try fixture.store.read("owner")
            #expect(current.usable)
        }
        #expect(!manager.fileExists(atPath: lock.path))
    }

    @Test func serializedMigrationAndRotation() async throws {
        let fixture = try Fixture([["zones": []], ["zones": []]])
        let other = CredentialStore(fixture.directory.path)
        let session = Session(store: other, client: fixture.session.client, recovery: fixture.session.recovery)
        let view = try await session.snapshot(fixture.profile, "private")
        async let left = session.read(.listZones, view, [:])
        async let right = fixture.session.read(.listZones, view, [:])
        _ = try await (left, right)
        let after = try other.read("owner")
        #expect(after.value["schemaVersion"] == 2)
        #expect(after.value["generation"] == 9)
        #expect(after.value["binding"] == fixture.profile.binding)
        #expect(after.value["principalEpoch"] == Fixture.legacy["principalEpoch"])
        let requests = await fixture.provider.requests
        #expect(requests.count == 2)
        #expect(requests.last?.path?.contains("ckSession=synthetic-rotated-1") == true)
    }

    @Test(arguments: ["lost", "missing", "rejected", "expired", "switched", "permission", "throttled"])
    func failureEffects(_ scenario: String) async throws {
        let reply: JSON
        let expected: JSON
        switch scenario {
        case "lost":
            reply = "lost"
            expected = "timeout"
        case "missing":
            reply = ["rotate": false]
            expected = "authenticationUncertain"
        case "rejected":
            reply = ["status": 401]
            expected = "authenticationExpired"
        case "expired":
            reply = ["status": 401, "rotate": false]
            expected = "authenticationExpired"
        case "switched":
            reply = ["userRecordName": "different"]
            expected = "authenticationUncertain"
        case "permission":
            reply = ["status": 403, "reason": "private-reason"]
            expected = "permissionDenied"
        default:
            reply = ["status": 429]
            expected = "rateLimited"
        }
        let fixture = try Fixture([reply])
        let result = await fixture.failed("probe_access", ["view": Fixture.view])
        #expect(result["code"] == expected)
        #expect(result["execution"] == (scenario == "lost" ? "uncertain" : "completed"))
        #expect(!String(decoding: try result.data(), as: UTF8.self).contains("private-reason"))
        let stored = try fixture.store.read("owner")
        #expect(stored.value["principalRecordName"] == Fixture.legacy["principalRecordName"])
        if ["permission", "throttled"].contains(scenario) {
            #expect(stored.usable)
            #expect(stored.value["generation"] == 8)
            #expect(result["sessionEffect"] == "rotated")
        } else {
            #expect(result["recovery"]["requestRetry"] == "freshObservationRequired")
            #expect(result["recovery"]["reason"] == "manualMode")
            #expect(!stored.usable)
            #expect(stored.value["webAuthenticationToken"] == .missing)
            let repeated = await fixture.failed("probe_access", ["view": Fixture.view])
            #expect(repeated["recovery"]["requestRetry"] == "retryNotStartedOnce")
        }
        #expect(await fixture.provider.requests.count == 1)
    }

    @Test func interruptedDispatch() async throws {
        let fixture = try Fixture(["stall"])
        let task = Task {
            await fixture.failed("get_database_changes", ["view": Fixture.view, "start": ["kind": "beginning"]])
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await fixture.provider.requests.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        let failed = await task.value
        #expect(failed["code"] == "cancelled")
        #expect(failed["execution"] == "uncertain")
        #expect(try !fixture.store.read("owner").usable)
    }

    @Test(arguments: ["matched", "wrong", "missing"])
    func recovery(_ outcome: String) async throws {
        var seed = Fixture.legacy
        seed["uncertain"] = true
        let reply: JSON = [
            "userRecordName": outcome == "wrong" ? "different" : seed["principalRecordName"],
            "rotate": .bool(outcome != "missing"),
        ]
        let fixture = try Fixture([reply], credential: seed) { _, _, awaiting in
            try await awaiting()
            return ("synthetic-new", nil)
        }
        let status = try await fixture.call("recover_session", ["profileId": "owner", "action": "start"])
        #expect(status["state"] == "starting")
        let result = try await fixture.wait(outcome == "matched" ? "succeeded" : "failed")
        let stored = try fixture.store.read("owner")
        #expect(stored.value["principalRecordName"] == seed["principalRecordName"])
        #expect(stored.value["principalEpoch"] == seed["principalEpoch"])
        #expect(stored.usable == (outcome == "matched"))
        if outcome != "matched" {
            #expect(result["reason"] == (outcome == "wrong" ? "principalMismatch" : "verificationFailed"))
            #expect(await fixture.session.recovery.start(fixture.profile, explicit: false) == result)
        }
        #expect(!String(decoding: try result.data(), as: UTF8.self).contains("synthetic"))
        #expect(await fixture.provider.requests.count == 1)
        await fixture.session.recovery.close()
    }

    @Test(arguments: ["cancel", "replace", "remove", "close"])
    func coalescingAndCancellation(_ action: String) async throws {
        var seed = Fixture.legacy
        seed["uncertain"] = true
        let fixture = try Fixture(credential: seed) { _, _, awaiting in
            try await awaiting()
            try await Task.sleep(for: .seconds(20))
            return ("unexpected", nil)
        }
        let recovery = fixture.session.recovery
        let profile = fixture.profile
        let started = await recovery.start(profile)
        let current = try await fixture.wait("awaitingUser")
        #expect(current["attemptId"] == started["attemptId"])
        #expect(await recovery.start(profile) == current)
        await #expect(throws: Failure.self) { try await recovery.cancel(profile, attempt: "wrong") }
        switch action {
        case "cancel":
            let cancelled = try await recovery.cancel(profile, attempt: started["attemptId"])
            #expect(cancelled["state"] == "cancelled")
        case "replace":
            seed["principalEpoch"] = "new-epoch"
            seed["uncertain"] = false
            try await fixture.store.replace("owner", with: Credential(seed))
        case "remove": try await fixture.store.replace("owner", with: nil)
        default: break
        }
        await recovery.close()
        switch action {
        case "replace": #expect(try fixture.store.read("owner").value["principalEpoch"] == "new-epoch")
        case "remove": #expect(fixture.store.status("owner")["available"] == false)
        case "close": #expect(await recovery.status(profile)["reason"] == "interrupted")
        default: #expect(try !fixture.store.read("owner").usable)
        }
        #expect(await fixture.provider.requests.isEmpty)
    }
}
