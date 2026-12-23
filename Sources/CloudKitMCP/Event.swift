import AppLogger

/// A fixed vocabulary prevents diagnostic messages from including provider or user input.
enum Event: String, CaseIterable {
    case cancelled, closed, credentialImported, credentialRemoved, failed, ready, recovered, recoveryFailed,
        recoveryStarted, rotated, succeeded, suspended

    var message: String { "🗄️ cloudkit | outcome=" + rawValue }

    /// Emit one lifecycle transition to unified logging only.
    func emit() {
        AppLogger(subsystem: "com.thatfactory.cloudkit-mcp", category: "session").log(
            level: self == .failed || self == .recoveryFailed ? .error : .info, message)
    }
}
