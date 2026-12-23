import Foundation
import Synchronization

/// POSIX owner-only slots with interprocess leases compatible with the 0.3.0 client.
final class CredentialStore: Sendable {
    let root: URL
    private let blocked = Mutex<Set<String>>([])

    init(_ path: String) { root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL }

    /// Require an owner-only real directory, including when reusing an existing store.
    func initialize() throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try checkDirectory(root.path)
    }

    /// Return only metadata suitable for the local terminal.
    func status(_ slot: String) -> JSON {
        guard let credential = try? read(slot) else {
            return ["credentialRef": .string(slot), "available": false, "usable": false]
        }
        let body = credential.value
        return [
            "credentialRef": .string(slot), "available": true, "usable": .bool(credential.usable),
            "credentialClass": body["class"], "generation": body["generation"],
            "principalBound": .bool(body["principalRecordName"] != .missing), "uncertain": .bool(!credential.usable),
            "recovery": credential.web ? Reservation.status(body["recovery"]) : .missing,
        ]
    }

    /// Atomic reads do not wait for verification to finish.
    func read(_ slot: String) throws -> Credential {
        guard !blocked.withLock({ $0.contains(slot) }) else { throw Failure.storage }
        do { return try Credential(load(try path(slot), maximum: 16384)) } catch { throw Failure.storage }
    }

    /// Replace the selected slot using a fresh epoch supplied by the interactive prompt.
    func replace(_ slot: String, with credential: Credential?) async throws {
        try await leased(slot) {
            if let credential {
                try self.write(slot, credential)
            } else {
                let file = try self.path(slot)
                var info = stat()
                if lstat(file, &info) == 0 {
                    guard (info.st_mode & S_IFMT) == S_IFREG, unlink(file) == 0 else { throw Failure.storage }
                } else if errno != ENOENT {
                    throw Failure.storage
                }
            }
            _ = self.blocked.withLock { $0.remove(slot) }
        }
    }

    /// Flush both bytes and the renamed directory entry before allowing dispatch.
    func write(_ slot: String, _ credential: Credential) throws {
        let destination = try path(slot)
        let temporary = destination + "." + Reservation.nonce() + ".tmp"
        let bytes = try Credential(credential.value).value.data()
        guard bytes.count <= 16384 else { throw Failure.storage }
        defer { unlink(temporary) }
        try create(temporary, bytes)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.storage }
        defer { close(directory) }
        guard rename(temporary, destination) == 0, fsync(directory) == 0 else { throw Failure.storage }
    }

    /// Quarantine a slot if durable replacement fails, including after a rename.
    func commit(_ slot: String, _ replacement: Credential, fallback: Credential, execution: JSON = "completed") throws {
        do { try write(slot, replacement) } catch {
            do { try write(slot, fallback.suspended) } catch { _ = blocked.withLock { $0.insert(slot) } }
            throw Failure(
                "authenticationUncertain",
                "The replacement credential could not be committed atomically; the session remains unavailable.",
                execution: execution, effect: "uncertain",
                next: "Repair local storage, then recover the session. Read cloudkit://troubleshooting.")
        }
    }

    /// A slot lease covers the complete request including suspension, rotation and durable commit.
    func leased<Value: Sendable>(_ slot: String, _ action: @Sendable () async throws -> Value) async throws -> Value {
        let lock = try path(slot) + ".lock"
        let owner = lock + "/" + Reservation.nonce() + ".json"
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while mkdir(lock, 0o700) != 0 {
            guard errno == EEXIST else { throw Failure.storage }
            if ContinuousClock.now >= deadline {
                throw Failure(
                    "queueExhausted", "The credential slot is busy.",
                    retry: "The active credential transaction completes.")
            }
            try reclaim(lock)
            try await Task.sleep(for: .milliseconds(25))
        }
        defer {
            unlink(owner)
            rmdir(lock)
        }
        let metadata: JSON = ["pid": .integer(Int(getpid())), "host": .string(Reservation.host)]
        try create(owner, metadata.data())
        try Task.checkCancellation()
        return try await action()
    }

    // MARK: - Private

    /// A credential reference can select one file in this directory only.
    private func path(_ slot: String) throws -> String {
        guard JSON.string(slot).matches("^[A-Za-z0-9._:-]{1,255}$") else { throw Failure.storage }
        try initialize()
        return root.appendingPathComponent(slot + ".json").path
    }

    /// Reject symlinks, foreign owners and group or world permissions.
    private func checkDirectory(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0
        else { throw Failure.storage }
        return info
    }

    /// Validate the open descriptor before reading any bytes.
    private func load(_ file: String, maximum: Int) throws -> JSON {
        let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
            info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximum,
            let data = try handle.read(upToCount: maximum + 1), data.count <= maximum
        else { throw Failure.storage }
        return try JSON.parse(data)
    }

    /// Set permissions at creation time to prevent exposure even before the first write.
    private func create(_ file: String, _ bytes: Data) throws {
        let descriptor = open(file, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer { close(descriptor) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
    }

    /// Remove only a proven-dead owner's random filename. Never unlock on age alone.
    private func reclaim(_ lock: String) throws {
        let info: stat
        do { info = try checkDirectory(lock) } catch {
            if errno == ENOENT { return }
            throw Failure.storage
        }
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: lock) else { return }
        guard files.count == 1, let name = files.first, JSON.string(name).matches(#"^[a-f0-9]{36}\.json$"#),
            let owner = try? load(lock + "/" + name, maximum: 1024), let pid = owner["pid"].int, pid > 0,
            let host = owner["host"].text
        else {
            if Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 45 { throw Failure.storage }
            return
        }
        if Reservation.dead(pid, host), unlink(lock + "/" + name) == 0 { rmdir(lock) }
    }
}
