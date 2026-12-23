import Foundation

/// Runs a synthetic host from an isolated installation, with no inherited provider configuration.
enum Smoke {
    typealias Object = [String: Any]

    /// A concise, operator-facing reason for stopping validation.
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let product = "cloudkit-mcp"
    static let name = "@thatfactory/" + product
    static let base = FileManager.default.temporaryDirectory.appendingPathComponent("MCP smoke " + UUID().uuidString)
        .resolvingSymlinksInPath()
    static let manager = FileManager.default
    static let root = URL(fileURLWithPath: manager.currentDirectoryPath)
    static let expected = [
        "get_context",
        "probe_access",
        "recover_session",
        "list_zones",
        "get_zone",
        "get_records",
        "query_records",
        "read_record_fields",
        "get_share",
        "list_subscriptions",
        "get_database_changes",
        "get_zone_changes",
        "compare_views",
    ]

    /// Check a real install with scripts disabled, a global install, pinned npx and failure paths.
    static func main() throws {
        defer { try? manager.removeItem(at: base) }
        try mkdir(base)
        try Data(#"{"private":true}"#.utf8).write(to: base.appendingPathComponent("package.json"))
        let source = CommandLine.arguments[1]
        let registry = source == "registry"
        let config = try object(Data(contentsOf: root.appendingPathComponent("package.json")))
        guard let version = config["version"] as? String else {
            throw Failure(description: "No npm version")
        }
        let cpu = try run(["node", "-p", "process.arch"])
        let native = name + "-darwin-" + cpu
        let archives = [name, native].map {
            URL(fileURLWithPath: source).appendingPathComponent(
                $0.dropFirst().replacingOccurrences(of: "/", with: "-") + "-\(version).tgz"
            ).path
        }
        let spec = name + "@" + version
        let install =
            ["npm", "install", "--no-audit", "--no-fund", "--omit=dev", "--include=optional"]
            + (registry ? ["--registry", "https://registry.npmjs.org"] : ["--offline"])
        let inputs = registry ? [spec] : archives
        try run(install + ["--ignore-scripts"] + inputs)
        let entry = base.appendingPathComponent("node_modules/.bin/\(product)")
        let package = base.appendingPathComponent("node_modules/\(name)")
        let binary = base.appendingPathComponent("node_modules/\(native)/bin/\(product)")
        try require(
            manager.isExecutableFile(atPath: entry.path) && manager.isExecutableFile(atPath: binary.path),
            "Missing executable permission")
        try run(["codesign", "--verify", "--strict", binary.path])
        try require(try run([entry.path, "--version"]) == version, "CLI version mismatch")
        let help = try run([entry.path, "--help"])
        try require(
            help.contains("read-only") && help.contains("--recovery-mode post-message|manual")
                && help.contains("--recovery-port"), "Incomplete CLI help")
        let resources = package.appendingPathComponent("resources")
        let capabilities = try object(Data(contentsOf: resources.appendingPathComponent("capabilities.json")))
        try require(
            capabilities["remoteDataEffect"] as? String == "none" && capabilities["tools"] as? [String] == expected,
            "Packaged policy mismatch")
        for (file, text) in [
            "recovery-page.html": "client.js", "recovery-page.js": "event.source !== popup",
            "troubleshooting.md": "Act As iCloud Account",
        ] {
            try require(
                try String(contentsOf: resources.appendingPathComponent(file), encoding: .utf8).contains(text),
                "Incomplete recovery resources")
        }
        let parameters = try fixture()
        try host([entry.path] + parameters, version: version)
        try host(
            ["node", package.appendingPathComponent("dist/index.js").path] + parameters, version: version,
            interrupt: SIGINT)
        let global = base.appendingPathComponent("global prefix")
        try run(install + ["--global", "--prefix", global.path] + inputs)
        try host(
            [global.appendingPathComponent("bin/\(product)").path] + parameters, version: version, interrupt: SIGTERM)
        let npx = ["npx", "--offline", "--yes", "--package", spec, product]
        try host(npx + parameters, version: version)
        // The global and npx paths above must not rely on any checkout or user cache.
        let manifest = base.appendingPathComponent("node_modules/\(native)/package.json")
        try Data(#"{"version":"0.0.0"}"#.utf8).write(to: manifest, options: .atomic)
        try expectFailure(entry, containing: "Mismatched")
        try manager.removeItem(at: manifest.deletingLastPathComponent())
        try expectFailure(entry, containing: "Missing")
    }

    // MARK: - Host

    /// Exercise a real launcher and verify clean shutdown with no descendant holding stdout.
    static func host(_ command: [String], version: String, interrupt: Int32? = nil) throws {
        let process = child(command)
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        var pending = Data()
        var counter = 0
        /// Serialize one JSON-RPC message and require its matching bounded response.
        @discardableResult
        func send(_ method: String, _ params: Object = [:], notify: Bool = false) throws -> Object {
            counter += 1
            var request: Object = ["jsonrpc": "2.0", "method": method, "params": params]
            if !notify {
                request["id"] = counter
            }
            let bytes = try JSONSerialization.data(withJSONObject: request)
            try input.fileHandleForWriting.write(contentsOf: bytes + Data([10]))
            if notify {
                return [:]
            }
            let deadline = Date().addingTimeInterval(30)
            while !pending.contains(10) {
                var descriptor = pollfd(
                    fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard Date() < deadline, poll(&descriptor, 1, 30_000) > 0 else {
                    throw Failure(description: "Timed out waiting for \(method)")
                }
                let chunk = output.fileHandleForReading.availableData
                try require(
                    !chunk.isEmpty && pending.count < 4_194_304, "Invalid response size or early EOF during \(method)")
                pending.append(chunk)
            }
            let line = pending.prefix { $0 != 10 }
            pending.removeFirst(line.count + 1)
            let response = try object(Data(line))
            guard response["id"] as? Int == counter, let result = response["result"] as? Object else {
                throw Failure(description: "Missing response for \(method)")
            }
            return result
        }
        let hello = try send(
            "initialize",
            [
                "protocolVersion": "2025-11-25", "capabilities": Object(),
                "clientInfo": ["name": "npm-smoke", "version": "1.0.0"],
            ])
        try require((hello["serverInfo"] as? Object)?["version"] as? String == version, "MCP version mismatch")
        let capabilities = hello["capabilities"] as? Object
        try require(
            (capabilities?["resources"] as? Object)?["listChanged"] as? Bool == true
                && (capabilities?["tools"] as? Object)?["listChanged"] as? Bool == true,
            "MCP discovery capabilities changed")
        try send("notifications/initialized", notify: true)
        let tools = try send("tools/list")["tools"] as? [Object]
        try require(tools?.compactMap { $0["name"] as? String } == expected, "Tool discovery mismatch")
        let contracts = base.appendingPathComponent("node_modules/\(name)/resources")
        let discovery = try object(Data(contentsOf: contracts.appendingPathComponent("tools.json")))
        try require(
            (discovery["tools"] as? NSArray)?.isEqual(to: tools ?? []) == true,
            "Installed tool schemas or annotations differ from the 0.3.0 discovery contract")
        if let interrupt {
            try require(kill(process.processIdentifier, interrupt) == 0, "Interrupt failed")
        } else {
            let resources = try send("resources/list")["resources"] as? [Object]
            try require(resources?.count == 4, "Resource discovery mismatch")
            let catalog = try object(Data(contentsOf: contracts.appendingPathComponent("resources.json")))
            try require(
                (catalog["resources"] as? NSArray)?.isEqual(to: resources ?? []) == true,
                "Installed resources differ from the 0.3.0 discovery contract")
            for resource in resources ?? [] {
                guard let uri = resource["uri"] as? String,
                    let items = try send("resources/read", ["uri": uri])["contents"] as? [Object],
                    let text = items.first?["text"] as? String, !text.isEmpty
                else {
                    throw Failure(description: "Empty or missing resource")
                }
            }
            let context = try send("tools/call", ["name": "get_context", "arguments": Object()])
            try require(context["isError"] as? Bool != true, "Offline policy inspection failed")
            let unknown = try send(
                "tools/call",
                [
                    "name": "probe_access",
                    "arguments": ["view": ["profileId": "not-configured", "scope": "private"]],
                ])
            try require(
                unknown["isError"] as? Bool == true
                    && (unknown["structuredContent"] as? Object)?["code"] as? String == "invalidInput",
                "Missing profile did not fail before provider access")
            try input.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        try require(!process.isRunning, "Command remained running after EOF or interrupt")
        if let interrupt {
            try require(
                [0, interrupt, 128 + interrupt].contains(process.terminationStatus),
                "Invalid interrupt status \(process.terminationStatus) for \(interrupt)")
        } else {
            try require(process.terminationStatus == 0, "Nonzero MCP exit")
        }
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        try require(
            poll(&descriptor, 1, 3_000) > 0 && output.fileHandleForReading.availableData.isEmpty && pending.isEmpty,
            "Unexpected stdout or orphaned child after shutdown")
    }

    /// Supply only synthetic arguments and local files for the offline server.
    static func fixture() throws -> [String] {
        let file = base.appendingPathComponent("profiles.json")
        let profile: Object = [
            "id": "test", "containerId": "iCloud.com.example.test", "environment": "development",
            "backend": "web-services",
            "authenticationMode": "api-token-public", "credentialRef": "test", "allowedScopes": ["public"],
        ]
        let payload: Object = ["schemaVersion": 1, "profiles": [profile]]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)
        return [
            "serve", "--profiles", file.path, "--credential-store",
            base.appendingPathComponent("credential store").path,
            "--recovery-mode", "manual",
        ]
    }

    // MARK: - Isolated process management

    /// Isolate home, registry cache, provider credentials and working directory.
    static func child(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = base
        process.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "HOME": base.path, "npm_config_cache": base.appendingPathComponent("npm cache").path,
            "npm_config_update_notifier": "false", "npm_config_fetch_retries": "1",

        ]
        return process
    }

    /// Execute a command in the synthetic host and return its textual output.
    @discardableResult
    static func run(_ arguments: [String]) throws -> String {
        let process = child(arguments)
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try require(process.terminationStatus == 0, "\(arguments[0]) failed")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ensure a broken optional package fails visibly while keeping protocol output empty.
    static func expectFailure(_ entry: URL, containing message: String) throws {
        let command = child([entry.path])
        let output = Pipe()
        let errors = Pipe()
        command.standardOutput = output
        command.standardError = errors
        command.standardInput = FileHandle.nullDevice
        try command.run()
        command.waitUntilExit()
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try require(
            command.terminationStatus != 0 && output.fileHandleForReading.readDataToEndOfFile().isEmpty
                && text.contains(message) && text.contains("--include=optional"), "Expected actionable launcher failure"
        )
    }

    /// Decode a single JSON object from package metadata or the protocol stream.
    static func object(_ bytes: Data) throws -> Object {
        guard let value = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw Failure(description: "Expected a JSON object")
        }
        return value
    }

    /// Create owner-only staging directories outside the published file list.
    static func mkdir(_ url: URL) throws {
        try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Stop on a failed invariant without logging process arguments or provider data.
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else {
            throw Failure(description: message)
        }
    }
}

do {
    try Smoke.main()
} catch {
    FileHandle.standardError.write(Data("Packed smoke failed: \(error)\n".utf8))
    exit(1)
}
