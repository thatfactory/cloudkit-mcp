import Foundation
import Synchronization

/// Command entry point. Local authentication commands never make provider requests.
@main
enum CLI {
    static let help = """
        cloudkit-mcp \(Connector.version)

        Usage:
          cloudkit-mcp serve [--profiles <absolute-json-path>] [--credential-store <absolute-directory>] [--recovery-mode post-message|manual] [--recovery-port 0..65535]
          cloudkit-mcp auth import --profile <id> --profiles <absolute-json-path> --credential-store <absolute-directory>
          cloudkit-mcp auth status --profile <id> --profiles <absolute-json-path> --credential-store <absolute-directory>
          cloudkit-mcp auth remove --profile <id> --profiles <absolute-json-path> --credential-store <absolute-directory>
          cloudkit-mcp --help
          cloudkit-mcp --version

        The server is read-only. --allow-writes is rejected and cannot enable mutations.
        """

    /// Return a stable error without retaining command arguments, provider details or paths.
    static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) } catch {
            let failure = Failure.safe(error)
            if let bytes = try? failure.details.data() { diagnostic(String(decoding: bytes, as: UTF8.self) + "\n") }
            if failure.code == "cancelled" {
                Event.cancelled.emit()
                exit(130)
            }
            Event.failed.emit()
            exit(1)
        }
    }

    /// Use a nonisolated signal callback for process shutdown and terminal restoration.
    static func interrupts(_ handler: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler(handler: handler)
            source.resume()
            return source
        }
    }

    /// Preserve implicit serve mode and the explicit XDG data-directory fallback.
    static func run(_ arguments: [String]) async throws {
        if arguments == ["--version"] {
            print(Connector.version)
            return
        }
        if arguments == ["--help"] {
            print(help)
            return
        }
        var args = arguments[...]
        let command = args.first?.hasPrefix("-") == false ? args.removeFirst() : "serve"
        guard command == "serve" || command == "auth" else { throw Failure.invalid }
        let action = command == "auth" ? args.popFirst() : nil
        var options: [String: String] = [:]
        let flags =
            ["--profiles", "--credential-store"]
            + (command == "auth" ? ["--profile"] : ["--recovery-mode", "--recovery-port"])
        while let key = args.popFirst() {
            guard flags.contains(key), let value = args.popFirst(), !value.isEmpty else { throw Failure.invalid }
            options[key] = value
        }
        let profiles = try Profile.load(options["--profiles"])
        if command == "auth" {
            guard let action, let identifier = options["--profile"], let path = options["--credential-store"],
                options["--profiles"] != nil
            else { throw Failure.invalid }
            let profile = try Profile.select(profiles, .string(identifier))
            return try await auth(action, profile, CredentialStore(path))
        }
        let fallback = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap {
            $0.isEmpty ? nil : $0 + "/cloudkit-mcp/credentials"
        }
        let mode = options["--recovery-mode"] ?? "post-message"
        let port = options["--recovery-port"] ?? "0"
        guard let path = options["--credential-store"] ?? fallback, ["post-message", "manual"].contains(mode),
            JSON.string(port).matches("^[0-9]{1,5}$"), let number = UInt16(port)
        else { throw Failure.invalid }
        try await Connector.serve(profiles, store: CredentialStore(path), manual: mode == "manual", port: number)
    }

    // MARK: - Private

    /// Keep prompts and local progress off protocol stdout.
    private static func diagnostic(_ text: String) { FileHandle.standardError.write(Data(text.utf8)) }

    /// Replace credentials only after all hidden prompts complete successfully.
    private static func auth(_ action: String, _ profile: Profile, _ store: CredentialStore) async throws {
        try store.initialize()
        switch action {
        case "status":
            print(String(decoding: try store.status(profile.slot).data(), as: UTF8.self))
        case "remove":
            try await store.replace(profile.slot, with: nil)
            Event.credentialRemoved.emit()
            diagnostic(
                "{\"subsystem\":\"com.thatfactory.cloudkit-mcp\",\"event\":\"credentialChanged\",\"action\":\"removed\"}\n"
            )
        case "import":
            let credential = try prompt(profile)
            try await store.replace(profile.slot, with: credential)
            Event.credentialImported.emit()
            diagnostic(
                "{\"subsystem\":\"com.thatfactory.cloudkit-mcp\",\"event\":\"credentialChanged\",\"action\":\"imported\"}\n"
            )
        default: throw Failure.invalid
        }
    }

    /// Disable echo before emitting a prompt and restore all terminal flags on every exit path.
    private static func prompt(_ profile: Profile) throws -> Credential {
        var original = termios()
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0 else {
            throw Failure("invalidInput", "auth import requires an interactive terminal with hidden input.")
        }
        let cancelled = Atomic(false)
        let sources = interrupts { cancelled.store(true, ordering: .relaxed) }
        defer { for source in sources { source.cancel() } }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON | ISIG)
        guard tcflush(STDIN_FILENO, TCIFLUSH) == 0, tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            throw Failure.invalid
        }
        defer {
            tcflush(STDIN_FILENO, TCIFLUSH)
            tcsetattr(STDIN_FILENO, TCSANOW, &original)
        }
        func hidden(_ label: String) throws -> JSON {
            diagnostic(label)
            defer { diagnostic("\n") }
            var input = Data()
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            while !cancelled.load(ordering: .relaxed) {
                let ready = poll(&descriptor, 1, 100)
                if ready == 0 { continue }
                var byte: UInt8 = 0
                guard ready > 0, read(STDIN_FILENO, &byte, 1) == 1, byte != 3, byte != 4 else {
                    throw Failure.cancelled
                }
                if byte == 10 || byte == 13 {
                    guard !input.isEmpty, let value = String(data: input, encoding: .utf8) else {
                        throw Failure.invalid
                    }
                    return .string(value)
                }
                if byte == 127 { _ = input.popLast() } else if byte >= 32 { input.append(byte) }
                guard input.count <= 16384 else { throw Failure.invalid }
            }
            throw Failure.cancelled
        }
        var body: JSON = ["class": .string(profile.mode), "schemaVersion": 1, "generation": 0]
        if profile.mode == "server-key" {
            body["keyId"] = try hidden("CloudKit key ID: ")
            guard let encoded = try hidden("Base64-encoded PEM private key: ").text,
                let bytes = Data(base64Encoded: encoded), let pem = String(data: bytes, encoding: .utf8)
            else { throw Failure.invalid }
            body["privateKeyPem"] = .string(pem)
        } else {
            body["apiToken"] = try hidden("CloudKit API token: ")
            if profile.mode == "web-user" {
                body["webAuthenticationToken"] = try hidden("CloudKit web authentication token: ")
                body["principalEpoch"] = .string(UUID().uuidString.lowercased())
                body["uncertain"] = false
            }
        }
        guard !cancelled.load(ordering: .relaxed) else { throw Failure.cancelled }
        return try Credential(body).bound(to: profile)
    }
}
