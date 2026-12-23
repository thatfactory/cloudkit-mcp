import Foundation

/// Only explicitly selected metadata and policy-authorized fields may leave the provider boundary.
struct Projection {
    let profile: Profile
    let zone: JSON
    private var remaining = 65536
    private static let outputBound = Failure(
        "outputBoundExceeded", "Selected payload fields exceed the configured output bound.", execution: "completed",
        next: "Request fewer or smaller fields.")

    init(_ profile: Profile, _ zone: JSON) {
        self.profile = profile
        self.zone = zone
    }

    /// A returned zone requires both its name and its owner.
    static func identity(_ value: JSON) throws -> JSON {
        let zone = value["zoneID"].fields?.isEmpty == false ? value["zoneID"] : value
        guard zone["zoneName"].bounded(255), zone["ownerRecordName"].bounded(1024) else { throw Failure.malformed }
        return ["zoneName": zone["zoneName"], "ownerRecordName": zone["ownerRecordName"]]
    }

    /// Stop malformed or oversized pages before any handle is issued.
    static func collection(_ value: JSON, _ limit: Int) throws -> [JSON] {
        guard let array = value.values else { throw Failure.malformed }
        guard array.count <= limit else {
            throw Failure(
                "responseBoundExceeded", "CloudKit returned too many collection entries.", execution: "completed",
                next: "Narrow the selector or page size.")
        }
        return array
    }

    /// Raw provider codes may contain sensitive details.
    static func outcome(_ code: JSON) -> JSON {
        switch code {
        case "NOT_FOUND": return "notFoundInView"
        case "ACCESS_DENIED", "AUTHENTICATION_REQUIRED": return "inaccessible"
        default: return "unknown"
        }
    }

    /// Match exact record names independently of provider ordering and omissions.
    func ordered(_ body: JSON, names: [JSON]) throws -> [JSON] {
        var indexed: [Data: JSON] = [:]
        let requested = Set(names.compactMap { $0.text.map { Data($0.utf8) } })
        for record in try Self.collection(body["records"], names.count) {
            guard let name = record["recordName"].text else { throw Failure.malformed }
            let key = Data(name.utf8)
            guard requested.contains(key), indexed[key] == nil else { throw Failure.malformed }
            try verify(record)
            indexed[key] = record
        }
        return names.map { indexed[Data(($0.text ?? "").utf8)] ?? .missing }
    }

    /// Recheck owner and zone on every record carrying explicit identity.
    func verify(_ item: JSON) throws {
        if item["zoneID"] != .missing, try Self.identity(item) != zone { throw Failure.malformed }
    }

    /// Share a single payload budget across every record in the response.
    mutating func record(_ item: JSON, _ fields: [String] = []) throws -> JSON {
        try verify(item)
        let handle = Handles.opaque("record")
        if item == .missing || item["serverErrorCode"].bounded(128) {
            return ["handle": handle, "outcome": Self.outcome(item["serverErrorCode"]), "deleted": "unknown"]
        }
        guard item["recordName"].bounded(1024) else { throw Failure.malformed }
        var output: JSON = [
            "handle": handle, "outcome": "present",
            "recordName": profile.policy["discloseRecordNames"] == true ? item["recordName"] : .missing,
            "recordType": item["recordType"].bounded(255) ? item["recordType"] : .missing,
            "changeTag": item["recordChangeTag"].bounded(1024) ? item["recordChangeTag"] : .missing,
            "deleted": item["deleted"] == true ? "observed" : item["deleted"] == false ? "notObserved" : "unknown",
            "createdAt": Self.date(item["created"]["timestamp"]),
            "modifiedAt": Self.date(item["modified"]["timestamp"]),
        ]
        for field in fields {
            guard profile.policy["readablePayloadFields"].strings.contains(field) else { throw Failure.scope }
            let raw = item["fields"][field]["value"]
            if raw == .missing {
                output["fields"][field] = ["state": "unavailable"]
            } else if Self.sensitive(raw) {
                output["fields"][field] = ["state": "redacted"]
            } else {
                let value = try Self.safe(raw, depth: 0)
                remaining -= try value.data().count
                guard remaining >= 0 else { throw Self.outputBound }
                output["fields"][field] = ["state": "returned", "value": value]
            }
        }
        return output
    }

    /// Emit only enumerated participant properties. Omit participant identity and share links.
    static func share(_ item: JSON) throws -> JSON {
        guard item != .missing else {
            return [
                "outcome": "notFoundInView",
                "limitations": ["The exact referenced share record was not returned in this view."],
            ]
        }
        if item["serverErrorCode"].bounded(128) {
            return [
                "outcome": outcome(item["serverErrorCode"]),
                "limitations": ["The share-record lookup returned a per-item provider error."],
            ]
        }
        func field(_ key: String) -> JSON {
            let value = item["fields"][key]["value"]
            return value == .missing || value == .null ? item[key] : value
        }
        let role = field("currentUserParticipant")["type"]
        let participants = field("participants")
        let entries = participants == .missing ? [] : try collection(participants, 100)
        return [
            "outcome": "present", "mode": normalized(field("shareType")),
            "callerRole": normalized(role == .missing ? field("currentUserParticipantRole") : role),
            "publicPermission": normalized(field("publicPermission")),
            "participants": .array(
                entries.map { participant in
                    [
                        "role": normalized(participant["type"] == .missing ? participant["role"] : participant["type"]),
                        "acceptanceStatus": normalized(participant["acceptanceStatus"]),
                        "permission": normalized(participant["permission"]),
                    ]
                }), "limitations": ["Participant identities and share URLs are intentionally omitted."],
        ]
    }

    // MARK: - Private

    /// Convert milliseconds without silently truncating unsafe numbers.
    private static func date(_ value: JSON) -> JSON {
        guard let number = value.int ?? value.text.flatMap(Int.init), number.magnitude <= 8_640_000_000_000_000 else {
            return .missing
        }
        return .string(
            Date(timeIntervalSince1970: Double(number) / 1000).ISO8601Format(
                Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// Normalize only documented sharing vocabulary.
    private static func normalized(_ value: JSON) -> JSON {
        let words = [
            "zoneWide", "recordHierarchy", "owner", "administrator", "user", "publicUser", "invited", "accepted",
            "removed", "none", "readOnly", "readWrite",
        ]
        let key = value.text?.lowercased().replacingOccurrences(of: "_", with: "")
        if key == "pending" { return "invited" }
        return .string(words.first { $0.lowercased() == key } ?? "unknown")
    }

    /// Redact entire asset and reference structures, even under allowed field names.
    private static func sensitive(_ value: JSON) -> Bool {
        if let string = value.text {
            return string.lowercased().hasPrefix("http://") || string.lowercased().hasPrefix("https://")
                || value.matches("^[A-Za-z0-9+/]{80,}={0,2}$")
        }
        return [
            "downloadURL", "fileChecksum", "wrappingKey", "recordName", "ownerRecordName", "userRecordName", "zoneID",
        ].contains { value[$0] != .missing }
    }

    /// Apply recursive privacy and size rules to selected payloads.
    private static func safe(_ value: JSON, depth: Int) throws -> JSON {
        guard depth <= 6 else { throw outputBound }
        if sensitive(value) { return "[redacted]" }
        switch value {
        case .array(let array):
            guard array.count <= 100 else { throw outputBound }
            return .array(try array.map { try safe($0, depth: depth + 1) })
        case .object(let fields):
            guard fields.count <= 50 else { throw outputBound }
            var output: JSON = [:]
            for (key, nested) in fields {
                output[key] =
                    key.range(
                        of: "token|password|secret|email|phone|url", options: [.caseInsensitive, .regularExpression])
                        != nil ? "[redacted]" : try safe(nested, depth: depth + 1)
            }
            return output
        case .string(let text) where text.utf8.count > 4096: throw outputBound
        case .integer(let number) where number.magnitude > 9_007_199_254_740_991: throw Failure.malformed
        case .number(let number) where abs(number) > 9_007_199_254_740_991: throw Failure.malformed
        default: return value
        }
    }
}
