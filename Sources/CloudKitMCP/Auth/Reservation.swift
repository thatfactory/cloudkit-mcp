import Foundation

/// A durable recovery attempt survives process changes without exposing its binding.
enum Reservation {
    static let origins: [JSON] = [
        "cloudkitApi", "cloudkitCdn", "appleSignIn", "icloudWeb", "appleId", "appleAccount", "developerConsole",
        "localPage", "opaque", "other",
    ]
    static let reasons: [JSON] = [
        "manualMode", "missingConfiguration", "principalUnbound", "principalMismatch", "configurationMismatch",
        "browserUnavailable", "authorizationFailed", "invalidCallback", "callbackOriginMismatch", "verificationFailed",
        "storageFailed", "timedOut", "interrupted", "superseded", "operatorCancelled", "localRepairRequired",
    ]
    static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// Use the same hostname as the prior Node process for dead-owner checks.
    static var host: String { ProcessInfo.processInfo.hostName }

    /// Generate owner filenames, attempt IDs and loopback capabilities with system randomness.
    static func nonce(count: Int = 18) -> String {
        (0..<count).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// A remote host or an inaccessible process cannot be proven dead.
    static func dead(_ pid: Int, _ hostname: String) -> Bool {
        guard hostname == host, let process = pid_t(exactly: pid), process > 0 else { return false }
        return kill(process, 0) != 0 && errno == ESRCH
    }

    /// Recognize only the states that still own a reservation.
    static func active(_ state: JSON) -> Bool { ["starting", "awaitingUser", "verifying"].contains(state) }

    /// Never return arbitrary callback host labels from the browser.
    static func safeHost(_ host: JSON) -> Bool {
        host.bounded(255) && host.matches(#"^[a-z.-]+\.(?:apple|icloud|cdn-apple|apple-cloudkit)\.com$"#)
    }

    /// Validate every persisted field before using or displaying it.
    static func valid(_ value: JSON) -> Bool {
        value.only([
            "attemptId", "profileId", "ownerPid", "ownerHost", "expiresAt", "state", "reason", "callbackOrigin",
            "callbackHost",
        ])
            && value["attemptId"].matches("^[a-f0-9]{36}$") && value["profileId"].bounded(255)
            && (value["ownerPid"].int ?? 0) > 0 && value["ownerHost"].bounded(255)
            && value["expiresAt"].int != nil
            && (active(value["state"]) || ["succeeded", "failed", "cancelled"].contains(value["state"]))
            && (value["reason"] == .missing || reasons.contains(value["reason"]))
            && (value["callbackOrigin"] == .missing || origins.contains(value["callbackOrigin"]))
            && (value["callbackHost"] == .missing || safeHost(value["callbackHost"]))
    }

    /// Public status drops process, account and time metadata.
    static func status(_ reservation: JSON) -> JSON {
        let state = reservation["state"]
        if active(state) {
            if (reservation["expiresAt"].int ?? 0) <= now {
                return result("failed", "timedOut", reservation["attemptId"])
            }
            if dead(reservation["ownerPid"].int ?? 0, reservation["ownerHost"].text ?? "") {
                return result("failed", "interrupted", reservation["attemptId"])
            }
        }
        var output = result(state == .missing ? "idle" : state, reservation["reason"], reservation["attemptId"])
        output["callbackOrigin"] = reservation["callbackOrigin"]
        output["callbackHost"] = reservation["callbackHost"]
        return output
    }

    /// Provide recovery guidance separately from execution status.
    static func result(_ state: JSON, _ reason: JSON = .missing, _ attempt: JSON = .missing) -> JSON {
        let next: JSON
        switch state {
        case "succeeded":
            next =
                "The session is usable. Retry a notStarted read once; completed or uncertain reads require a fresh observation."
        case "idle": next = "No recovery is active. Use probe_access to check the session."
        case "manualRequired":
            next =
                "Use hidden-terminal auth import and probe_access. Read cloudkit://troubleshooting; Act As iCloud Account can answer immediate Console inspection questions."
        default:
            next =
                active(state)
                ? "Complete Apple sign-in in the local browser, then call recover_session with action status. Read cloudkit://troubleshooting for Console inspection."
                : "The session remains unavailable. Inspect the safe reason, then explicitly start recovery again or use auth import. Read cloudkit://troubleshooting."
        }
        return ["state": state, "nextStep": next, "reason": reason, "attemptId": attempt]
    }
}
