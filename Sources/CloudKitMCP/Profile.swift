import Foundation

/// Immutable, deny-by-default account policy, loaded before the MCP server starts.
struct Profile: Sendable {
    let id: String
    let container: String
    let environment: String
    let mode: String
    let slot: String
    let scopes: [String]
    let policy: JSON
    var binding: JSON { ["containerId": .string(container), "environment": .string(environment)] }
    static let invalid = Failure(
        "invalidConfiguration", "The profile configuration does not match the supported schema.",
        next: "Correct the profile file using the documented schema; never place secret values in it.")

    /// Resolve a single explicit selector without choosing a default account.
    static func select(_ profiles: [Profile], _ selector: JSON) throws -> Profile {
        guard let profile = profiles.first(where: { $0.id == selector.text }) else {
            throw Failure(
                "invalidInput", "The selected profile is not configured.", next: "Select an id returned by get_context."
            )
        }
        return profile
    }

    /// Limit input before decoding, applying shared-slot policy after structural validation.
    static func load(_ path: String?) throws -> [Profile] {
        guard let path else { return [] }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? input.close() }
        guard let data = try input.read(upToCount: 65537), data.count <= 65536, let document = try? JSON.parse(data)
        else { throw invalid }
        return try parse(document)
    }

    /// Reject duplicate identities and slots shared across authentication contexts.
    static func parse(_ document: JSON) throws -> [Profile] {
        guard try Contract.accepts(document, schema: Contract.document("schemas/profiles.json")),
            let inputs = document["profiles"].values
        else { throw invalid }
        var profiles: [Profile] = []
        for value in inputs {
            guard let identifier = value["id"].text, let container = value["containerId"].text,
                value["containerId"].bounded(255),
                let environment = value["environment"].text, let mode = value["authenticationMode"].text,
                let slot = value["credentialRef"].text
            else { throw invalid }
            let scopes = value["allowedScopes"].strings
            var policy = value["recordPolicy"]
            for field in ["allowedTypes", "queryableFields", "readablePayloadFields"] {
                if policy[field] == .missing { policy[field] = [] }
                guard
                    policy[field].values?.allSatisfy({ $0.bounded(255) && $0.matches("^[A-Za-z_][A-Za-z0-9_.]*$") })
                        == true
                else { throw invalid }
            }
            for field in ["discloseRecordNames", "discloseZoneNames"] where policy[field] == .missing {
                policy[field] = false
            }
            guard mode == "web-user" || scopes == ["public"],
                policy["queryableFields"] == [] || policy["allowedTypes"] != [],
                !profiles.contains(where: {
                    $0.id == identifier
                        || ($0.slot.lowercased() == slot.lowercased()
                            && ($0.container != container || $0.environment != environment || $0.mode != mode))
                })
            else { throw invalid }
            profiles.append(
                Profile(
                    id: identifier, container: container, environment: environment, mode: mode, slot: slot,
                    scopes: scopes, policy: policy))
        }
        return profiles
    }
}
