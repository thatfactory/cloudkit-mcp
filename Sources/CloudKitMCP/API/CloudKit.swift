import CryptoKit
import Foundation
import HTTPTypes
import HTTPTypesFoundation

/// Single-attempt CloudKit client with bounded concurrency, request sizes and streamed responses.
actor CloudKit {
    typealias Send = @Sendable (HTTPRequest, Data) async throws -> (HTTPResponse, Data)

    /// Retain the replacement token even when the requested provider read failed.
    struct Response: Sendable {
        let body: JSON
        let token: JSON
        let error: Failure?
    }
    private let send: Send
    private var active = 0
    private var waiting = 0

    init(send: @escaping Send = CloudKit.fetch) { self.send = send }

    /// Validate policy, encode and sign the exact bytes once, and never retry.
    func execute(
        _ operation: Operation, profile: Profile, scope: String, credential: JSON, body: JSON = [:],
        origin: String? = nil
    ) async throws -> Response {
        guard let mode = credential["class"].text else { throw Failure.storage }
        try operation.validate(mode: mode, scope: scope)
        try await acquire()
        defer { active -= 1 }
        let bytes = operation.method == .post ? try body.data() : Data()
        guard bytes.count <= 65536 else { throw Failure.invalid }
        let request = try request(
            operation, profile: profile, scope: scope, credential: credential, bytes: bytes, origin: origin)
        try Task.checkCancellation()
        let response: HTTPResponse
        let data: Data
        do { (response, data) = try await send(request, bytes) } catch let failure as Failure { throw failure } catch {
            throw Failure(
                Task.isCancelled ? "cancelled" : "timeout", "The CloudKit read did not produce a bounded response.",
                execution: "uncertain", effect: mode == "web-user" ? "uncertain" : "unchanged",
                retry: mode == "web-user" ? .missing : "The operation deadline permits one retry.")
        }
        guard response.status.kind != .redirection else { throw Failure.malformed }
        guard data.count <= 4_194_304 else { throw Self.tooLarge }
        guard let parsed = data.isEmpty ? JSON.object([:]) : try? JSON.parse(data) else { throw Failure.malformed }
        var token = parsed["ckWebAuthToken"]
        if let header = response.headerFields[HTTPField.Name("X-Apple-CloudKit-Web-Auth-Token")!],
            (1...4096).contains(header.utf16.count)
        {
            token = .string(header)
        }
        if !token.bounded(4096) { token = .missing }
        let challenge =
            mode == "api-token-public" && operation == .probeCurrentUser
            && parsed["serverErrorCode"] == "AUTHENTICATION_REQUIRED" && parsed["redirectURL"].bounded(16384)
        let failure = Self.diagnose(response.status, parsed["serverErrorCode"], challenge: challenge)
        return Response(body: parsed, token: token, error: failure)
    }

    /// Fetch only the authentication challenge using the configured API token.
    func challenge(_ profile: Profile, apiToken: JSON, origin: String) async throws -> JSON {
        let response = try await execute(
            .probeCurrentUser, profile: profile, scope: "public",
            credential: ["class": "api-token-public", "apiToken": apiToken], origin: origin)
        guard response.error == nil, response.body["serverErrorCode"] == "AUTHENTICATION_REQUIRED",
            let raw = response.body["redirectURL"].text,
            raw.utf16.count <= 16384, let url = URL(string: raw, encodingInvalidCharacters: false),
            url.scheme == "https",
            url.user == nil, url.password == nil, url.port == nil, let host = url.host,
            ["idmsa.apple.com", "www.icloud.com", "icloud.com", "api.apple-cloudkit.com"].contains(host),
            raw.hasPrefix("https://" + host + "/")
        else { throw Failure.malformed }
        return ["url": .string(url.absoluteString), "origin": .string("https://" + host)]
    }

    // MARK: - Private

    private static let tooLarge = Failure(
        "responseBoundExceeded", "CloudKit returned more data than the configured response bound.",
        execution: "completed", next: "Narrow the request or reduce the page size.")

    /// Bound both dispatched requests and requests awaiting a slot.
    private func acquire() async throws {
        guard waiting < 32 else {
            throw Failure(
                "queueExhausted", "The CloudKit request queue is full.", retry: "An active bounded request completes.")
        }
        waiting += 1
        defer { waiting -= 1 }
        while active >= 4 { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        active += 1
    }

    /// Map only known provider outcomes. Raw messages, URLs and details stay private.
    private static func diagnose(_ status: HTTPResponse.Status, _ code: JSON, challenge: Bool) -> Failure? {
        if challenge && (status == .misdirectedRequest || status.kind == .successful) { return nil }
        if status == .unauthorized || ["AUTHENTICATION_REQUIRED", "AUTHENTICATION_FAILED"].contains(code) {
            return Failure(
                "authenticationExpired", "CloudKit rejected the configured authentication.", execution: "completed",
                next: "Reauthenticate the selected credential slot.")
        }
        if status == .forbidden || code == "ACCESS_DENIED" {
            return Failure(
                "permissionDenied", "CloudKit denied access to the selected resource.", execution: "completed",
                next: "Verify the selected account, scope, and share permissions.")
        }
        if status == .tooManyRequests || code == "THROTTLED" {
            return Failure(
                "rateLimited", "CloudKit rate-limited the read.", execution: "completed",
                next: "Retry only after provider guidance and within a fresh diagnostic deadline.")
        }
        if code == "NOT_FOUND" || code == "ZONE_NOT_FOUND" {
            return Failure(
                "notFoundInView", "CloudKit did not find the selected resource in this view.", execution: "completed",
                next: "Verify the exact view and owner-aware selector.")
        }
        if status.kind != .successful || code != .missing {
            return Failure(
                "partialFailure", "CloudKit returned a provider failure without safe detail disclosure.",
                execution: "completed")
        }
        return nil
    }

    /// URL components encode tokens once, including literal plus signs.
    private func request(
        _ operation: Operation, profile: Profile, scope: String, credential: JSON, bytes: Data, origin: String?
    ) throws -> HTTPRequest {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.apple-cloudkit.com"
        let database = operation == .probeCurrentUser ? "public" : scope
        url.path = "/database/1/\(profile.container)/\(profile.environment)/\(database)/\(operation.rawValue)"
        if let apiToken = credential["apiToken"].text {
            url.queryItems = [URLQueryItem(name: "ckAPIToken", value: apiToken)]
            if let token = credential["webAuthenticationToken"].text {
                url.queryItems?.append(URLQueryItem(name: "ckSession", value: token))
            }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let endpoint = url.url else { throw Failure.invalid }
        var request = HTTPRequest(method: operation.method, url: endpoint)
        request.headerFields[.accept] = "application/json"
        if operation.method == .post { request.headerFields[.contentType] = "application/json" }
        if let origin {
            guard let port = URL(string: origin)?.port, (1...65535).contains(port), origin == "http://127.0.0.1:\(port)"
            else { throw Failure.invalid }
            request.headerFields[.origin] = origin
        }
        if credential["class"] == "server-key" {
            guard let pem = credential["privateKeyPem"].text,
                let key = try? P256.Signing.PrivateKey(pemRepresentation: pem),
                let identifier = credential["keyId"].text
            else { throw Failure.storage }
            let stamp = Date().ISO8601Format()
            let hash = Data(SHA256.hash(data: bytes)).base64EncodedString()
            let message = "\(stamp):\(hash):\(url.percentEncodedPath)"
            guard let signature = try? key.signature(for: Data(message.utf8)) else { throw Failure.storage }
            request.headerFields[HTTPField.Name("X-Apple-CloudKit-Request-KeyID")!] = identifier
            request.headerFields[HTTPField.Name("X-Apple-CloudKit-Request-ISO8601Date")!] = stamp
            request.headerFields[HTTPField.Name("X-Apple-CloudKit-Request-SignatureV1")!] = signature.derRepresentation
                .base64EncodedString()
        }
        return request
    }

    /// Never follow redirects, including redirects with a new origin.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }

    /// The typed bytes overload has no body parameter. Bridge only at the native POST boundary.
    private static func fetch(_ request: HTTPRequest, _ body: Data) async throws -> (HTTPResponse, Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 15
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let bytes: URLSession.AsyncBytes
        let response: HTTPResponse
        if request.method == .get {
            (bytes, response) = try await session.bytes(for: request, delegate: RedirectGuard())
        } else {
            guard var native = URLRequest(httpRequest: request) else { throw Failure.invalid }
            native.httpBody = body
            let (stream, result) = try await session.bytes(for: native, delegate: RedirectGuard())
            guard let typed = (result as? HTTPURLResponse)?.httpResponse else { throw Failure.malformed }
            bytes = stream
            response = typed
        }
        var buffer = Data()
        for try await byte in bytes {
            guard buffer.count < 4_194_304 else { throw tooLarge }
            buffer.append(byte)
        }
        return (response, buffer)
    }
}
