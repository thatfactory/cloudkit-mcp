import Foundation

/// Only explicitly selected diagnostic fields cross the local boundary.
struct Failure: Error, Sendable {
    var details: JSON
    var code: JSON { details["code"] }
    static let malformed = Failure(
        "malformedResponse", "CloudKit returned an invalid response.", execution: "completed")
    static let invalid = Failure(
        "invalidInput", "The selected inputs do not match the supported contract.",
        next: "Select inputs described by get_context.")
    static let storage = Failure(
        "authenticationRequired", "This credential slot is unavailable or unsafe.",
        next: "Inspect owner-only storage and use hidden-terminal auth import. Read cloudkit://troubleshooting.")
    static let uncertain = Failure(
        "authenticationUncertain", "The stored rotating user session is marked uncertain or suspended.",
        effect: "uncertain", next: "Recover this profile before another request. Read cloudkit://troubleshooting.")
    static let cancelled = Failure("cancelled", "The operation was cancelled locally.")
    static let scope = Failure(
        "disallowedScope", "The selected profile does not authorize this database scope.",
        next: "Choose an allowed scope returned by get_context.")

    init(
        _ code: JSON, _ message: JSON, execution: JSON = "notStarted", effect: JSON = "unchanged",
        retry: JSON = .missing, next: JSON = "Review the request and retry only if safe."
    ) {
        details = [
            "code": code, "message": message, "execution": execution, "sessionEffect": effect,
            "retryable": .bool(retry != .missing), "retryConditions": retry == .missing ? [] : [retry],
            "nextStep": next,
        ]
    }

    /// Hide transport, parser and filesystem errors that may carry sensitive data.
    static func safe(_ error: any Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is CancellationError { return .cancelled }
        return Failure(
            "malformedResponse", "The operation failed without a safe provider-specific diagnosis.",
            execution: "uncertain", effect: "uncertain",
            next: "Inspect privacy-safe stderr diagnostics and reauthenticate if a rotating user session was in use.")
    }
}
