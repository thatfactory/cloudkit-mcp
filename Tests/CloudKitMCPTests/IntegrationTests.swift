import Foundation
import HTTPTypes
import HTTPTypesFoundation
import MCP
import Testing

@testable import CloudKitMCP

/// Exercise the production protocol, loopback and terminal boundaries with synthetic data.
struct IntegrationTests {
    @Test func mcpHandshakeAndCancellation() async throws {
        let fixture = try Fixture(["stall"])
        let server = try await Connector.make(fixture.service)
        let client = Client(name: "fixture", version: "1")
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        _ = try await client.connect(transport: local)
        let tools = try await client.listTools()
        #expect(tools.tools.count == 13)
        let context = try await client.callTool(name: "get_context")
        #expect(context.isError != true)
        let task = Task {
            try await client.callTool(
                name: "get_database_changes",
                arguments: ["view": ["profileId": "owner", "scope": "private"], "start": ["kind": "beginning"]])
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await fixture.provider.requests.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        _ = try? await task.value
        while FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("owner.json.lock").path)
            && ContinuousClock.now < deadline
        { try await Task.sleep(for: .milliseconds(10)) }
        #expect(
            !FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("owner.json.lock").path))
        #expect(await fixture.provider.requests.count == 1)
        #expect(try !fixture.store.read("owner").usable)
        await client.disconnect()
        await server.stop()
    }

    @Test(arguments: ["token", "cancel", "invalid", "malformed", "oversize"])
    func postMessage(_ action: String) async throws {
        let fixture = try Fixture([
            [
                "status": 421, "serverErrorCode": "AUTHENTICATION_REQUIRED",
                "redirectURL": "https://idmsa.apple.com/synthetic",
            ]
        ])
        let (pages, sink) = AsyncStream<URL>.makeStream()
        let listener = Loopback(port: 0, client: fixture.session.client) { url in
            sink.yield(url)
            return true
        }
        let task = Task {
            defer { sink.finish() }
            return try await listener.authorize(
                fixture.profile, ["apiToken": "fixture", "recovery": ["expiresAt": .integer(Reservation.now + 10000)]]
            ) {}
        }
        defer { task.cancel() }
        var iterator = pages.makeAsyncIterator()
        let local = try #require(await iterator.next())
        let port = try #require(local.port)
        let origin = "http://127.0.0.1:\(port)"
        #expect(local.host == "127.0.0.1")
        #expect(local.query == nil)
        #expect(await fixture.provider.requests.first?.headerFields[.origin] == origin)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 5
        let browser = URLSession(configuration: configuration)
        defer { browser.invalidateAndCancel() }
        let (html, response) = try await browser.data(for: HTTPRequest(method: .get, url: local))
        #expect(response.status == .ok)
        #expect(response.headerFields[.cacheControl] == "no-store")
        #expect(response.headerFields[.contentSecurityPolicy]?.contains("frame-ancestors 'none'") == true)
        #expect(!String(decoding: html, as: UTF8.self).contains("synthetic"))
        let challengeURL = local.appendingPathComponent("challenge")
        let (body, _) = try await browser.data(for: HTTPRequest(method: .get, url: challengeURL))
        let challenge = try JSON.parse(body)
        #expect(challenge["callbackOrigins"] == ["https://cdn.apple-cloudkit.com"])
        #expect(challenge["url"] == "https://idmsa.apple.com/synthetic")
        var request = HTTPRequest(
            method: .post,
            url: local.appendingPathComponent(["malformed", "oversize"].contains(action) ? "token" : action))
        request.headerFields[.origin] = "https://wrong.example"
        request.headerFields[.contentType] = "application/json"
        let (_, rejected) = try await browser.upload(for: request, from: Data("{}".utf8))
        #expect(rejected.status == .forbidden)
        request.headerFields[.origin] = origin
        let callback: JSON =
            action == "invalid"
            ? ["check": "origin", "originClass": "untrusted", "callbackHost": "https://private.invalid/?x"]
            : action == "oversize"
                ? ["token": .string(String(repeating: "x", count: 18000))]
                : action == "malformed" ? ["token": "one", "extra": "two"] : ["token": "synthetic"]
        let (_, accepted) = try await browser.upload(for: request, from: callback.data())
        #expect(accepted.status == (["malformed", "oversize"].contains(action) ? .badRequest : .noContent))
        do {
            let (token, returnedOrigin) = try await task.value
            #expect(action == "token")
            #expect(token == "synthetic")
            #expect(origin == returnedOrigin)
        } catch let failure as Recovery.Problem {
            #expect(
                failure.reason
                    == (action == "invalid"
                        ? "callbackOriginMismatch" : action == "cancel" ? "operatorCancelled" : "invalidCallback"))
            #expect(failure.host == .missing)
        }
    }

    @Test(arguments: [1, 2, 3])
    func hiddenImport(_ prompt: Int) async throws {
        let fixture = try Fixture()
        let file = fixture.directory.appendingPathComponent("profiles.json")
        let config: JSON = ["schemaVersion": 1, "profiles": [Fixture.config]]
        try config.data().write(to: file)
        var master: Int32 = -1
        var slave: Int32 = -1
        try #require(openpty(&master, &slave, nil, nil, nil) == 0)
        defer {
            close(master)
            close(slave)
        }
        var original = termios()
        try #require(tcgetattr(slave, &original) == 0)
        let process = Process()
        let binary = Bundle.moduleExecutable()
        process.executableURL = binary
        process.arguments = [
            "auth", "import", "--profile", "owner", "--profiles", file.path, "--credential-store",
            fixture.directory.path,
        ]
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        var output = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        let input = FileHandle(fileDescriptor: master, closeOnDealloc: false)
        try #require(fcntl(master, F_SETFL, O_NONBLOCK) == 0)
        func collect() {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(master, &buffer, 4096)
            if count > 0 { output.append(contentsOf: buffer.prefix(count)) }
        }
        func wait(_ label: String) async throws {
            while ContinuousClock.now < deadline {
                collect()
                if String(decoding: output, as: UTF8.self).contains(label) {
                    var current = termios()
                    try #require(tcgetattr(slave, &current) == 0)
                    #expect(current.c_lflag & tcflag_t(ECHO) == 0)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("No prompt. Process running: \(process.isRunning), output bytes: \(output.count)")
            throw Failure.malformed
        }
        try await wait("CloudKit API token:")
        if prompt > 1 {
            try input.write(contentsOf: Data("hidden-fixture\r".utf8))
            try await wait("CloudKit web authentication token:")
        }
        try input.write(contentsOf: prompt == 3 ? Data("hidden-fixture\r".utf8) : Data([3]))
        while process.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        #expect(process.terminationStatus == (prompt == 3 ? 0 : 130))
        var restored = termios()
        try #require(tcgetattr(slave, &restored) == 0)
        let changedFlags = tcflag_t(ECHO | ECHONL | ICANON | ISIG)
        #expect(restored.c_lflag & changedFlags == original.c_lflag & changedFlags)
        collect()
        #expect(!String(decoding: output, as: UTF8.self).contains("hidden-fixture"))
        let stored = try fixture.store.read("owner")
        if prompt == 3 {
            #expect(stored.value["principalEpoch"] != Fixture.legacy["principalEpoch"])
            #expect(stored.value["principalRecordName"] == .missing)
            #expect(stored.value["generation"] == 0)
        } else {
            #expect(stored.value == Fixture.legacy)
        }
    }
}

extension Bundle {
    /// Locate the executable built alongside the test bundle for either SwiftPM build system.
    fileprivate static func moduleExecutable() -> URL {
        let paths = Bundle.allBundles.map(\.bundleURL) + [Bundle.main.bundleURL]
        for bundle in paths {
            let candidate = bundle.deletingLastPathComponent().appendingPathComponent("cloudkit-mcp")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return Bundle.main.bundleURL.appendingPathComponent("cloudkit-mcp")
    }
}
