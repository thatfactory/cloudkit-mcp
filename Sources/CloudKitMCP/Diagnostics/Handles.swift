import CryptoKit
import Foundation

/// Store a complete page atomically, bounding both lifetime and resident provider data.
struct Handles {
    private struct Page {
        let issued: ContinuousClock.Instant
        let size: Int
        let items: [JSON: JSON]
    }

    private var pages: [Page] = []
    let lifetime: Duration

    init(lifetime: Duration = .seconds(900)) { self.lifetime = lifetime }

    /// Store selector digests without retaining caller input in cursor history.
    static func digest(_ value: JSON) throws -> JSON {
        let data = Data(SHA256.hash(data: try value.data()))
        return .string(
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: ""))
    }

    /// Use random process-local names, including for non-retrievable metadata observations.
    static func opaque(_ kind: String) -> JSON { .string(kind + "_" + Reservation.nonce(count: 32)) }

    /// An oversized page cannot leave a partial collection of live handles.
    mutating func issue(_ kind: String, _ items: [(JSON, JSON)]) throws -> [JSON] {
        guard !items.isEmpty else { return [] }
        let now = ContinuousClock.now
        pages.removeAll { $0.issued.advanced(by: lifetime) <= now }
        let handles = items.map { _ in Self.opaque(kind) }
        let values = items.map { context, value -> JSON in ["context": context, "value": value] }
        let size = try JSON.array([.array(handles), .array(values)]).data().count
        guard pages.count < 128, size + pages.reduce(0, { $0 + $1.size }) <= 4_194_304 else {
            throw Failure(
                "outputBoundExceeded", "The opaque handle registry has reached its configured bound.",
                execution: "completed", retry: "Previously issued handles expire or are released.")
        }
        pages.append(Page(issued: now, size: size, items: Dictionary(uniqueKeysWithValues: zip(handles, values))))
        return handles
    }

    /// All ownership dimensions must agree, including the process, profile and principal epoch.
    func resolve(_ handle: JSON, _ context: JSON) throws -> JSON {
        guard handle != .missing else { return .missing }
        for page in pages {
            guard let item = page.items[handle] else { continue }
            guard page.issued.advanced(by: lifetime) > ContinuousClock.now else {
                throw Failure("cursorExpired", "The opaque handle has expired.")
            }
            guard item["context"] == context else {
                throw Failure(
                    "cursorContextMismatch", "The opaque handle does not belong to this diagnostic context.",
                    next:
                        "Use a handle issued for the same profile, principal epoch, scope, zone, operation, and selector."
                )
            }
            return item["value"]
        }
        throw Failure(
            "cursorInvalid", "The opaque handle is invalid or expired.",
            next: "Repeat the bounded discovery operation to obtain a fresh handle.")
    }
}
