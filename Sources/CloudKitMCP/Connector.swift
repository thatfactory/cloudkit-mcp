import Foundation
import MCP

/// Protocol adapter for get_context, the diagnostic tools and four static resources.
enum Connector {
    static let version = "0.4.0"
    private static let files = [
        "cloudkit://capabilities": "capabilities.json", "cloudkit://schemas/profiles": "schemas/profiles.json",
        "cloudkit://schemas/result-envelope": "schemas/result-envelope.json",
        "cloudkit://troubleshooting": "troubleshooting.md",
    ]

    /// Bind the complete frozen discovery contract, with validation shared by registration and dispatch.
    static func make(_ service: Diagnostics) async throws -> Server {
        let tools = try JSONDecoder().decode(ListTools.Result.self, from: Contract.bytes("tools.json"))
        let resources = try JSONDecoder().decode(ListResources.Result.self, from: Contract.bytes("resources.json"))
        let instructions = try Contract.document("instructions.json").text
        let server = Server(
            name: "cloudkit-mcp", version: version, instructions: instructions,
            capabilities: .init(resources: .init(listChanged: true), tools: .init(listChanged: true)))
        await server.setHandler(for: ListTools.self) { _, _ in tools }
        await server.setHandler(for: ListResources.self) { _, _ in resources }
        await server.setHandler(for: ReadResource.self) { request, _ in
            guard let file = files[request.uri], let entry = resources.resources.first(where: { $0.uri == request.uri })
            else { throw MCPError.invalidParams("Unknown resource.") }
            let content = String(decoding: try Contract.bytes(file), as: UTF8.self)
            return .init(contents: [.text(content, uri: entry.uri, mimeType: entry.mimeType)])
        }
        await server.setHandler(for: CallTool.self) { request, _ in
            guard let tool = tools.tools.first(where: { $0.name == request.name }) else {
                throw MCPError.invalidParams("Unknown tool.")
            }
            do {
                let schema = try JSON.parse(JSONEncoder().encode(tool.inputSchema))
                let input = try JSON.parse(JSONEncoder().encode(request.arguments ?? [:]))
                let result = try await service.call(request.name, input, schema: schema)
                let bytes = try result.data()
                guard bytes.count <= 524288 else {
                    throw Failure(
                        "outputBoundExceeded", "The serialized MCP result exceeds the configured output bound.",
                        execution: "completed", next: "Narrow the record, field, participant, or page selection.")
                }
                return try .init(content: [.text(String(decoding: bytes, as: UTF8.self))], structuredContent: result)
            } catch {
                let result = Failure.safe(error).details
                let content = String(decoding: try result.data(), as: UTF8.self)
                return try .init(content: [.text(content)], structuredContent: result, isError: true)
            }
        }
        return server
    }

    /// Keep stdout exclusively for the MCP transport until EOF or cancellation.
    static func serve(_ profiles: [Profile], store: CredentialStore, manual: Bool, port: UInt16) async throws {
        let client = CloudKit()
        let browser = Loopback(port: port, client: client)
        let recovery = Recovery(store: store, client: client, authorize: manual ? nil : browser.authorize)
        let session = Session(store: store, client: client, recovery: recovery)
        let server = try await make(Diagnostics(profiles: profiles, session: session))
        let signals = CLI.interrupts { Task { await server.stop() } }
        defer { for source in signals { source.cancel() } }
        try await server.start(transport: StdioTransport(maximumMessageLength: 1_048_576))
        Event.ready.emit()
        do { try await server.waitUntilFinished() } catch {
            await recovery.close()
            throw error
        }
        await recovery.close()
        Event.closed.emit()
    }
}
