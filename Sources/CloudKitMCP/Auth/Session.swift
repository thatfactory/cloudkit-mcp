import CryptoKit
import Foundation

/// Read transaction boundary for one immutable view, including the principal epoch.
struct Session: Sendable {
    let store: CredentialStore
    let client: CloudKit
    let recovery: Recovery
    private let secret = SymmetricKey(size: .bits256)

    /// A snapshot contains only the minimum fields needed for ownership and comparison.
    struct View: Sendable {
        let profile: Profile
        let scope: String
        let epoch: JSON
        let alias: JSON
        let bound: Bool

        var context: JSON {
            [
                "profileId": .string(profile.id), "containerId": .string(profile.container),
                "environment": .string(profile.environment), "scope": .string(scope), "backend": "web-services",
            ]
        }
        var identity: JSON { ["context": context, "epoch": epoch] }
    }

    /// Avoid exposing stable provider identities across processes.
    func alias(_ kind: String, _ container: String, _ identity: String) -> JSON {
        let digest = HMAC<SHA256>.authenticationCode(for: Data((container + "\0" + identity).utf8), using: secret)
        return .string(
            kind + "_"
                + Data(digest).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
                    of: "/", with: "_"
                ).prefix(20))
    }

    /// The lease prevents an active suspension from being mistaken for an abandoned request.
    func snapshot(_ profile: Profile, _ scope: String) async throws -> View {
        do {
            return try await store.leased(profile.slot) {
                let credential = try load(profile)
                let epoch =
                    credential.web
                    ? credential.value["principalEpoch"]
                    : .string("credential-generation-\(credential.value["generation"].int ?? 0)")
                let principal = credential.value["principalRecordName"].text
                return View(
                    profile: profile, scope: scope, epoch: epoch,
                    alias: alias("account", profile.container, principal ?? profile.slot + ":" + (epoch.text ?? "")),
                    bound: !credential.web || principal != nil)
            }
        } catch { throw await attach(error, profile) }
    }

    /// Revalidate the snapshot before dispatch so a concurrent import cannot retarget a handle.
    func read(_ operation: Operation, _ view: View, _ body: JSON) async throws -> JSON {
        let profile = view.profile
        guard profile.scopes.contains(view.scope) else { throw Failure.scope }
        try operation.validate(mode: profile.mode, scope: view.scope)
        do {
            let response = try await store.leased(profile.slot) {
                let credential = try load(profile)
                if credential.web && credential.value["principalEpoch"] != view.epoch {
                    throw Failure("cursorContextMismatch", "The account changed before dispatch.")
                }
                if credential.web {
                    do {
                        try store.write(profile.slot, credential.suspended)
                        Event.suspended.emit()
                    } catch { throw Failure.storage }
                }
                let result: CloudKit.Response
                do {
                    result = try await client.execute(
                        operation, profile: profile, scope: view.scope, credential: credential.value, body: body)
                } catch {
                    var failure = Failure.safe(error)
                    if credential.web {
                        if failure.details["execution"] == "notStarted"
                            && failure.details["sessionEffect"] == "unchanged"
                        {
                            try store.commit(
                                profile.slot, credential, fallback: credential.suspended, execution: "notStarted")
                        } else {
                            failure.details["sessionEffect"] = "uncertain"
                            failure.details["retryable"] = false
                            failure.details["retryConditions"] = []
                        }
                    }
                    throw failure
                }
                if credential.web { try rotate(credential, result, profile, operation) }
                if let failure = result.error { throw failure }
                return result.body
            }
            Event.succeeded.emit()
            return response
        } catch {
            if Task.isCancelled { Event.cancelled.emit() } else { Event.failed.emit() }
            throw await attach(error, profile)
        }
    }

    // MARK: - Private

    /// A suspended session is never eligible for a new read.
    private func load(_ profile: Profile) throws -> Credential {
        let credential = try store.read(profile.slot).bound(to: profile)
        guard credential.usable else { throw Failure.uncertain }
        return credential
    }

    /// Reject switched principals and provider rejections even when the response contains a token.
    private func rotate(
        _ credential: Credential, _ result: CloudKit.Response, _ profile: Profile, _ operation: Operation
    ) throws {
        guard result.token != .missing else {
            var failure = result.error ?? Failure.uncertain
            failure.details["execution"] = "completed"
            failure.details["sessionEffect"] = "uncertain"
            throw failure
        }
        let principal = credential.value["principalRecordName"]
        let observed =
            operation == .probeCurrentUser && result.body["userRecordName"].bounded(1024)
            ? result.body["userRecordName"] : principal
        let switched = principal != .missing && observed != principal
        let rejected = result.error?.code == "authenticationExpired"
        let replacement = try credential.rotated(
            result.token, principal: switched || result.error != nil ? principal : observed)
        try store.commit(
            profile.slot, switched || rejected ? replacement.suspended : replacement, fallback: credential.suspended)
        if switched || rejected {
            throw Failure(
                switched ? "authenticationUncertain" : "authenticationExpired",
                "The authenticated session no longer matches the configured account.", execution: "completed",
                effect: "uncertain", next: "Recover the intended account before another request.")
        }
        Event.rotated.emit()
        if var failure = result.error {
            failure.details["sessionEffect"] = "rotated"
            throw failure
        }
    }

    /// Recovery describes a separate action. Never replay a completed or uncertain operation.
    private func attach(_ error: any Error, _ profile: Profile) async -> Failure {
        var failure = Failure.safe(error)
        guard profile.mode == "web-user",
            ["authenticationRequired", "authenticationExpired", "authenticationUncertain"].contains(failure.code)
                || failure.details["sessionEffect"] == "uncertain"
        else { return failure }
        var state =
            Task.isCancelled || failure.code == "cancelled"
            ? await recovery.status(profile) : await recovery.start(profile, explicit: false)
        state["requestRetry"] =
            failure.details["execution"] == "notStarted" ? "retryNotStartedOnce" : "freshObservationRequired"
        failure.details["recovery"] = state
        failure.details["nextStep"] = state["nextStep"]
        return failure
    }
}
