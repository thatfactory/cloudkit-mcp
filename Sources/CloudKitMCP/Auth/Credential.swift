import Foundation

/// Validate the exact legacy storage format and migrate only under a slot lease.
struct Credential: Sendable {
    private(set) var value: JSON
    var web: Bool { value["class"] == "web-user" }
    var usable: Bool {
        !web
            || (value["uncertain"] != true && value["sessionState"] != "suspended"
                && value["webAuthenticationToken"].bounded(4096) && !Reservation.active(value["recovery"]["state"]))
    }

    init(_ input: JSON) throws {
        value = input
        guard let generation = input["generation"].int, (0...9_007_199_254_740_991).contains(generation) else {
            throw Failure.storage
        }
        let base: Set<String> = ["schemaVersion", "class", "generation"]
        switch input["class"] {
        case "server-key":
            guard input["schemaVersion"] == 1, input.only(base.union(["keyId", "privateKeyPem"])),
                input["keyId"].bounded(255), input["privateKeyPem"].bounded(8192)
            else { throw Failure.storage }
        case "api-token-public":
            guard input["schemaVersion"] == 1, input.only(base.union(["apiToken"])), input["apiToken"].bounded(4096)
            else { throw Failure.storage }
        case "web-user":
            let keys = base.union([
                "apiToken", "webAuthenticationToken", "principalEpoch", "principalRecordName", "uncertain",
            ])
            guard input["apiToken"].bounded(4096), input["principalEpoch"].bounded(255),
                input["principalRecordName"] == .missing || input["principalRecordName"].bounded(1024),
                [.missing, true, false].contains(input["uncertain"])
            else { throw Failure.storage }
            if input["schemaVersion"] == 1 {
                guard input.only(keys), input["webAuthenticationToken"].bounded(4096) else { throw Failure.storage }
            } else {
                let binding = input["binding"]
                guard input["schemaVersion"] == 2, input.only(keys.union(["binding", "sessionState", "recovery"])),
                    binding.only(["containerId", "environment"]),
                    binding["containerId"].matches(#"^iCloud\.[A-Za-z0-9.-]+$"#),
                    ["development", "production"].contains(binding["environment"]),
                    input["recovery"] == .missing || Reservation.valid(input["recovery"]),
                    ["ready", "suspended"].contains(input["sessionState"]),
                    input["sessionState"] == "ready"
                        ? input["webAuthenticationToken"].bounded(4096) : input["webAuthenticationToken"] == .missing
                else { throw Failure.storage }
            }
        default: throw Failure.storage
        }
    }

    /// Preserve principal epochs while binding a legacy user session to its immutable environment.
    func bound(to profile: Profile) throws -> Credential {
        guard value["class"].text == profile.mode else { throw Failure.storage }
        guard web else { return self }
        guard value["binding"] == .missing || value["binding"] == profile.binding else { throw Failure.storage }
        var copy = self
        copy.value["binding"] = profile.binding
        copy.value["schemaVersion"] = 2
        copy.value["sessionState"] = "ready"
        return usable ? copy : copy.suspended
    }

    var suspended: Credential {
        var copy = self
        copy.value["uncertain"] = true
        copy.value["sessionState"] = "suspended"
        copy.value["webAuthenticationToken"] = .missing
        return copy
    }

    /// Never change the epoch as a side effect of rotation or recovery.
    func rotated(_ token: JSON, principal: JSON) throws -> Credential {
        guard let generation = value["generation"].int else { throw Failure.storage }
        var body = value
        body["generation"] = .integer(generation + 1)
        body["webAuthenticationToken"] = token
        body["sessionState"] = "ready"
        body["uncertain"] = false
        body["principalRecordName"] = principal
        return try Credential(body)
    }

    /// Update recovery without changing token eligibility.
    func reserving(_ reservation: JSON) throws -> Credential {
        var body = value
        body["recovery"] = reservation
        return try Credential(body)
    }
}
