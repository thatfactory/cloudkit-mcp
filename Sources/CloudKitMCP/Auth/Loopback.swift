import AppKit
import Foundation
import HTTPTypes

/// Single-use Post Message receiver. The browser sees only a random local page URL at launch.
struct Loopback: Sendable {
    typealias OpenBrowser = @Sendable (URL) async -> Bool
    let port: UInt16
    let client: CloudKit
    let openBrowser: OpenBrowser
    private typealias Problem = Recovery.Problem
    private static let unavailable = Problem("browserUnavailable")
    private static let invalid = Problem("invalidCallback")

    init(
        port: UInt16, client: CloudKit,
        openBrowser: @escaping OpenBrowser = { url in await MainActor.run { NSWorkspace.shared.open(url) } }
    ) {
        self.port = port
        self.client = client
        self.openBrowser = openBrowser
    }

    /// Bind before requesting a challenge, so provider and callback agree on the exact origin.
    func authorize(_ profile: Profile, _ seed: JSON, _ awaiting: @escaping @Sendable () async throws -> Void)
        async throws -> (JSON, String?)
    {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Self.unavailable }
        defer { close(socket) }
        let host = try listen(socket)
        let origin = "http://" + host
        let path = "/" + Reservation.nonce(count: 24) + "/"
        guard let local = URL(string: origin + path) else { throw Self.unavailable }
        guard var challenge = try? await client.challenge(profile, apiToken: seed["apiToken"], origin: origin) else {
            throw Problem("authorizationFailed")
        }
        challenge["callbackOrigins"] = ["https://cdn.apple-cloudkit.com"]
        challenge["expiresAt"] = seed["recovery"]["expiresAt"]
        challenge["profileId"] = .string(profile.id)
        challenge["environment"] = .string(profile.environment)
        let routes = [
            path: ("text/html; charset=utf-8", try Contract.bytes("recovery-page.html")),
            path + "client.js": ("text/javascript; charset=utf-8", try Contract.bytes("recovery-page.js")),
            path + "challenge": ("application/json", try challenge.data()),
        ]
        try await awaiting()
        try Task.checkCancellation()
        guard await openBrowser(local) else { throw Self.unavailable }
        while true {
            try Task.checkCancellation()
            let connection = accept(socket, nil, nil)
            guard connection >= 0 else {
                guard errno == EAGAIN || errno == EINTR else { throw Self.unavailable }
                try await Task.sleep(for: .milliseconds(25))
                continue
            }
            defer { close(connection) }
            guard fcntl(connection, F_SETFL, O_NONBLOCK) == 0 else { throw Self.unavailable }
            var flag: Int32 = 1
            guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw Self.unavailable }
            guard let (request, body) = try? await receive(connection), request.authority == host,
                request.headerFields[HTTPField.Name("Sec-Fetch-Site")!] != "cross-site",
                let target = request.path, target.hasPrefix(path)
            else {
                try? await respond(connection, .forbidden)
                continue
            }
            if request.method == .get, let route = routes[target] {
                try? await respond(connection, .ok, route.0, route.1)
                continue
            }
            guard request.method == .post, request.headerFields[.origin] == origin else {
                try? await respond(connection, .forbidden)
                continue
            }
            if target == path + "cancel" {
                try? await respond(connection, .noContent)
                throw Problem("operatorCancelled")
            }
            guard request.headerFields[.contentType] == "application/json", let callback = try? JSON.parse(body) else {
                try? await respond(connection, .badRequest)
                throw Self.invalid
            }
            if target == path + "invalid" {
                try? await respond(connection, .noContent)
                let reason: JSON =
                    callback["check"] == "origin"
                    ? "callbackOriginMismatch"
                    : callback["check"] == "provider" ? "authorizationFailed" : "invalidCallback"
                throw Problem(
                    reason, Reservation.origins.contains(callback["originClass"]) ? callback["originClass"] : "other",
                    Reservation.safeHost(callback["callbackHost"]) ? callback["callbackHost"] : .missing)
            }
            guard target == path + "token", callback.only(["token"]), callback["token"].bounded(4096) else {
                try? await respond(connection, .badRequest)
                throw Self.invalid
            }
            try Task.checkCancellation()
            try? await respond(connection, .noContent)
            return (callback["token"], origin)
        }
    }

    // MARK: - Private

    /// A loopback listener is an inbound server, never a substitute for URLSession transport.
    private func listen(_ descriptor: Int32) throws -> String {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        var length = socklen_t(address.sin_len)
        let success = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
                bind(descriptor, endpoint, length) == 0 && Darwin.listen(descriptor, 8) == 0
                    && getsockname(descriptor, endpoint, &length) == 0
            }
        }
        guard success, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw Self.unavailable }
        return "127.0.0.1:" + String(UInt16(bigEndian: address.sin_port))
    }

    /// Accept exactly one small HTTP/1.1 request per connection. Never interpret chunked or duplicate headers.
    private func receive(_ descriptor: Int32) async throws -> (HTTPRequest, Data) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var parsed: HTTPRequest?
        var length = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count < 0 && errno == EAGAIN {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            guard count > 0 else { throw Self.invalid }
            bytes.append(contentsOf: buffer.prefix(count))
            if parsed == nil {
                guard bytes.count <= 32768 else { throw Self.invalid }
                guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else { continue }
                guard end.lowerBound <= 16384, let header = String(data: bytes[..<end.lowerBound], encoding: .utf8)
                else { throw Self.invalid }
                var lines = header.components(separatedBy: "\r\n")
                let request = lines.removeFirst().split(separator: " ")
                guard request.count == 3, request[2] == "HTTP/1.1", let method = HTTPRequest.Method(String(request[0]))
                else { throw Self.invalid }
                var fields = HTTPFields()
                for line in lines {
                    guard let split = line.firstIndex(of: ":"), let name = HTTPField.Name(String(line[..<split])),
                        fields[name] == nil
                    else { throw Self.invalid }
                    fields[name] = String(line[line.index(after: split)...]).trimmingCharacters(in: .whitespaces)
                }
                guard fields[.transferEncoding] == nil, let size = Int(fields[.contentLength] ?? "0"),
                    size >= 0
                else { throw Self.invalid }
                length = size
                parsed = HTTPRequest(
                    method: method, scheme: "http", authority: fields[HTTPField.Name("Host")!],
                    path: String(request[1]),
                    headerFields: fields)
                // Reject an oversized callback immediately after authenticating the route.
                if size > 16384, let parsed { return (parsed, Data()) }
                bytes = Data(bytes[end.upperBound...])
            }
            if let parsed, bytes.count >= length {
                guard bytes.count == length else { throw Self.invalid }
                return (parsed, bytes)
            }
        }
        throw Self.invalid
    }

    /// No response can be cached, embedded, or used to send a referrer.
    private func respond(
        _ descriptor: Int32, _ status: HTTPResponse.Status, _ mime: String = "text/plain", _ body: Data = Data()
    ) async throws {
        var response = HTTPResponse(status: status)
        response.headerFields[.contentType] = mime
        response.headerFields[.contentLength] = String(body.count)
        response.headerFields[.connection] = "close"
        response.headerFields[.cacheControl] = "no-store"
        response.headerFields[HTTPField.Name("Referrer-Policy")!] = "no-referrer"
        response.headerFields[.xContentTypeOptions] = "nosniff"
        response.headerFields[.contentSecurityPolicy] =
            "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
        var headers = "HTTP/1.1 \(status.code) \(status.reasonPhrase)\r\n"
        for field in response.headerFields { headers += "\(field.name.rawName): \(field.value)\r\n" }
        var bytes = Data((headers + "\r\n").utf8) + body
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !bytes.isEmpty && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let written = bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
            if written < 0 && errno == EAGAIN {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            guard written > 0 else { throw Self.invalid }
            bytes.removeFirst(written)
        }
    }
}
