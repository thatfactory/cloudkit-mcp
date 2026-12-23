import Foundation

/// Coordinate an expiring recovery reservation across local processes without holding a lock during sign-in.
actor Recovery {
    typealias Authorize =
        @Sendable (Profile, JSON, @escaping @Sendable () async throws -> Void) async throws -> (JSON, String?)
    private let store: CredentialStore
    private let client: CloudKit
    private let authorize: Authorize?
    nonisolated let mode: JSON
    private var running: [JSON: Task<Void, Never>] = [:]
    private var closed = false

    /// A browser failure carries only a stable reason and safe origin category.
    struct Problem: Error {
        let reason: JSON
        let origin: JSON
        let host: JSON
        init(_ reason: JSON, _ origin: JSON = .missing, _ host: JSON = .missing) {
            self.reason = reason
            self.origin = origin
            self.host = host
        }
    }

    init(store: CredentialStore, client: CloudKit, authorize: Authorize? = nil) {
        self.store = store
        self.client = client
        self.authorize = authorize
        mode = authorize == nil ? "manual" : "post-message"
    }

    /// Safe snapshot while another request owns the lease.
    func status(_ profile: Profile) -> JSON {
        guard profile.mode == "web-user", authorize != nil else {
            return Reservation.result("manualRequired", "manualMode")
        }
        guard let stored = try? store.read(profile.slot) else {
            return Reservation.result("manualRequired", "localRepairRequired")
        }
        guard stored.web else { return Reservation.result("manualRequired", "missingConfiguration") }
        guard let bound = try? stored.bound(to: profile) else {
            return Reservation.result("manualRequired", "configurationMismatch")
        }
        return Reservation.status(bound.value["recovery"])
    }

    /// A failed or cancelled automatic attempt requires explicit operator action before another launch.
    func start(_ profile: Profile, explicit: Bool = true) async -> JSON {
        guard !closed else { return Reservation.result("failed", "interrupted") }
        guard profile.mode == "web-user", let authorize else {
            return Reservation.result("manualRequired", "manualMode")
        }
        do {
            let (status, seed) = try await store.leased(profile.slot) { [store] () throws -> (JSON, JSON) in
                guard let stored = try? store.read(profile.slot), stored.web else {
                    return (Reservation.result("manualRequired", "missingConfiguration"), .missing)
                }
                guard let credential = try? stored.bound(to: profile) else {
                    return (Reservation.result("manualRequired", "configurationMismatch"), .missing)
                }
                let previous = Reservation.status(credential.value["recovery"])
                if credential.usable || Reservation.active(previous["state"])
                    || (!explicit && !["idle", "succeeded"].contains(previous["state"]))
                {
                    return (previous, .missing)
                }
                guard credential.value["principalRecordName"] != .missing else {
                    return (Reservation.result("manualRequired", "principalUnbound"), .missing)
                }
                let reservation: JSON = [
                    "attemptId": .string(Reservation.nonce()), "profileId": .string(profile.id),
                    "ownerPid": .integer(Int(getpid())), "ownerHost": .string(Reservation.host),
                    "expiresAt": .integer(Reservation.now + 600000), "state": "starting",
                ]
                let seed = try credential.suspended.reserving(reservation)
                try store.write(profile.slot, seed)
                return (Reservation.status(reservation), seed.value)
            }
            if seed != .missing {
                let attempt = status["attemptId"]
                Event.recoveryStarted.emit()
                let task = Task {
                    await self.run(profile, seed, authorize)
                    self.running[attempt] = nil
                }
                running[attempt] = task
                if closed {
                    task.cancel()
                    await task.value
                }
            }
            return status
        } catch { return Reservation.result("manualRequired", "localRepairRequired") }
    }

    /// Cancel only the named attempt in the selected credential slot.
    func cancel(_ profile: Profile, attempt: JSON) async throws -> JSON {
        guard attempt != .missing else { throw Failure.invalid }
        let current = try store.read(profile.slot).bound(to: profile)
        guard current.web, current.value["recovery"]["attemptId"] == attempt else { throw Failure.invalid }
        running[attempt]?.cancel()
        return try await store.leased(profile.slot) { [store] in
            let bound = try store.read(profile.slot).bound(to: profile)
            var reservation = bound.value["recovery"]
            guard reservation["attemptId"] == attempt else { throw Failure.invalid }
            if Reservation.active(reservation["state"]) {
                reservation["state"] = "cancelled"
                reservation["reason"] = "operatorCancelled"
                try store.write(profile.slot, bound.suspended.reserving(reservation))
            }
            return Reservation.status(reservation)
        }
    }

    /// Stop browser receivers before shutting down stdio.
    func close() async {
        closed = true
        let tasks = Array(running.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    // MARK: - Private

    /// Manual import supersedes an older recovery, even when reusing the same profile.
    private nonisolated func current(_ profile: Profile, _ seed: JSON) throws -> Credential {
        let credential = try store.read(profile.slot).bound(to: profile)
        let reservation = credential.value["recovery"]
        guard reservation["attemptId"] == seed["recovery"]["attemptId"], Reservation.active(reservation["state"]),
            ["principalEpoch", "generation", "apiToken", "principalRecordName", "binding"].allSatisfy({
                credential.value[$0] == seed[$0]
            })
        else { throw Problem("superseded") }
        return credential
    }

    /// Re-read under the lease before persisting each state transition.
    private func update(_ profile: Profile, _ seed: JSON, _ state: JSON, _ problem: Problem? = nil) async throws {
        try await store.leased(profile.slot) {
            let credential = try self.current(profile, seed)
            var reservation = credential.value["recovery"]
            reservation["state"] = state
            if let problem {
                reservation["reason"] = problem.reason
                reservation["callbackOrigin"] = problem.origin
                reservation["callbackHost"] = problem.host
            }
            try self.store.write(profile.slot, credential.suspended.reserving(reservation))
        }
    }

    /// Abort when the slot is replaced, a second process cancels, or the deadline elapses.
    private func run(_ profile: Profile, _ seed: JSON, _ authorize: @escaping Authorize) async {
        let deadline = seed["recovery"]["expiresAt"].int ?? 0
        do {
            let (token, origin) = try await withThrowingTaskGroup(of: (JSON, String?).self) { group in
                group.addTask {
                    try await authorize(profile, seed) { try await self.update(profile, seed, "awaitingUser") }
                }
                group.addTask {
                    while Reservation.now < deadline {
                        try await Task.sleep(for: .milliseconds(500))
                        _ = try self.current(profile, seed)
                    }
                    throw Problem("timedOut")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw Problem("interrupted") }
                return first
            }
            try await update(profile, seed, "verifying")
            try await store.leased(profile.slot) {
                let credential = try self.current(profile, seed)
                let candidate: JSON = [
                    "class": "web-user", "apiToken": seed["apiToken"], "webAuthenticationToken": token,
                ]
                guard let scope = profile.scopes.first, token.bounded(4096),
                    let response = try? await self.client.execute(
                        .probeCurrentUser, profile: profile, scope: scope, credential: candidate, origin: origin),
                    response.error == nil, response.token.bounded(4096), response.body["userRecordName"].bounded(1024)
                else { throw Problem("verificationFailed") }
                try Task.checkCancellation()
                guard Reservation.now < deadline else { throw Problem("timedOut") }
                guard response.body["userRecordName"] == seed["principalRecordName"] else {
                    throw Problem("principalMismatch")
                }
                var reservation = credential.value["recovery"]
                reservation["state"] = "succeeded"
                let replacement = try credential.rotated(response.token, principal: seed["principalRecordName"])
                    .reserving(reservation)
                try self.store.commit(profile.slot, replacement, fallback: credential)
            }
            Event.recovered.emit()
        } catch {
            let problem =
                Task.isCancelled
                ? Problem(closed ? "interrupted" : "operatorCancelled")
                : (error as? Problem ?? Problem("storageFailed"))
            let state: JSON = problem.reason == "operatorCancelled" ? "cancelled" : "failed"
            // Persist cancellation from an uncancelled child before releasing the process.
            await Task { try? await self.update(profile, seed, state, problem) }.value
            if state == "cancelled" { Event.cancelled.emit() } else { Event.recoveryFailed.emit() }
        }
    }
}
