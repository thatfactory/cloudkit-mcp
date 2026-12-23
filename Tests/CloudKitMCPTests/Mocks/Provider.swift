import Foundation
import HTTPTypes
import Testing

@testable import CloudKitMCP

/// A scripted, non-network provider verifies suspension at the exact dispatch boundary.
actor Provider {
    let store: CredentialStore
    var replies: [JSON]
    var requests: [HTTPRequest] = []
    var bodies: [JSON] = []

    init(_ replies: [JSON], _ store: CredentialStore) {
        self.replies = replies
        self.store = store
    }

    /// Replies carry synthetic status and token-rotation controls outside the public envelope.
    func send(_ request: HTTPRequest, _ body: Data) async throws -> (HTTPResponse, Data) {
        requests.append(request)
        bodies.append(body.isEmpty ? .missing : try JSON.parse(body))
        if request.path?.contains("ckSession=") == true {
            #expect(try store.read("owner").value["webAuthenticationToken"] == .missing)
        }
        guard !replies.isEmpty else {
            Issue.record("Unexpected dispatch")
            throw URLError(.badServerResponse)
        }
        var reply = replies.removeFirst()
        if reply == "lost" { throw URLError(.networkConnectionLost) }
        if reply == "stall" { try await Task.sleep(for: .seconds(30)) }
        var response = HTTPResponse(status: .init(code: reply["status"].int ?? 200))
        if reply["rotate"] != false {
            response.headerFields[HTTPField.Name("X-Apple-CloudKit-Web-Auth-Token")!] =
                "synthetic-rotated-\(requests.count)"
        }
        reply["status"] = .missing
        reply["rotate"] = .missing
        return (response, try reply.data())
    }
}
