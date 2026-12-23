import Foundation

/// Account-relative diagnostics. This actor owns all process-bound handles.
actor Diagnostics {
    let profiles: [Profile]
    let session: Session
    var handles = Handles()

    init(profiles: [Profile], session: Session) {
        self.profiles = profiles
        self.session = session
    }

    /// Enforce the advertised schema, including the legacy safe-integer refinement.
    func call(_ name: String, _ arguments: JSON, schema: JSON) async throws -> JSON {
        guard Contract.accepts(arguments, schema: schema), let fieldsByName = arguments.fields else {
            throw Failure.invalid
        }
        let input = JSON.object(fieldsByName.filter { schema["properties"][$0.key] != .missing })
        if name == "get_context" { return try context(input["profileId"]) }
        if name == "recover_session" {
            let profile = try Profile.select(profiles, input["profileId"])
            switch input["action"] {
            case "status": return await session.recovery.status(profile)
            case "cancel": return try await session.recovery.cancel(profile, attempt: input["attemptId"])
            case "start": return await session.recovery.start(profile)
            default: throw Failure.invalid
            }
        }
        if name == "compare_views" { return try await compare(input) }
        let operation: Operation
        switch name {
        case "probe_access": operation = .probeCurrentUser
        case "list_zones": operation = .listZones
        case "get_zone": operation = .lookupZones
        case "get_records", "read_record_fields", "get_share": operation = .lookupRecords
        case "query_records": operation = .queryRecords
        case "list_subscriptions": operation = .listSubscriptions
        case "get_database_changes": operation = .getDatabaseChanges
        case "get_zone_changes": operation = .getZoneChanges
        default: throw Failure.invalid
        }
        let (profile, scope) = try checked(input["view"], operation)
        let explicit = try exact(input["zone"], scope)
        let fields = name == "read_record_fields" ? input["fields"].strings : []
        guard fields.allSatisfy({ profile.policy["readablePayloadFields"].strings.contains($0) }) else {
            throw Failure.invalid
        }
        if input["recordNames"].strings.contains(where: { !Self.validName($0) }) { throw Failure.invalid }
        if name == "get_share", !Self.validName(input["recordName"].text ?? "") { throw Failure.invalid }
        if operation == .getZoneChanges, explicit["zoneName"] == "_defaultZone" { throw Self.unsupported }
        let query = operation == .queryRecords ? try filters(profile, input) : JSON.missing
        let view = try await session.snapshot(profile, scope)
        let zone = try resolved(input["zone"], explicit, view)
        switch operation {
        case .probeCurrentUser:
            let body = try await session.read(operation, view, [:])
            let principal = body["userRecordName"]
            let found = principal.bounded(1024)
            let accepted =
                profile.mode == "api-token-public" && body["serverErrorCode"] == "AUTHENTICATION_REQUIRED"
                && body["redirectURL"].bounded(16384)
            return envelope(
                view,
                [
                    "accessible": .bool(found), "apiTokenAccepted": .bool(accepted),
                    "userAuthenticationRequired": .bool(accepted), "principalObserved": .bool(found),
                    "principalAlias": found
                        ? session.alias("account", profile.container, principal.text ?? "") : .missing,
                    "capability": Self.capability(found),
                ])
        case .listZones, .lookupZones:
            return try await zones(view, zone, operation)
        case .lookupRecords:
            if name == "get_share" { return try await share(view, zone, input["recordName"]) }
            return try await records(view, zone, input["recordNames"].values ?? [], fields)
        case .queryRecords: return try await queryRecords(view, zone, input, query)
        case .listSubscriptions: return try await subscriptions(view)
        case .getDatabaseChanges, .getZoneChanges: return try await changes(view, zone, input["start"], operation)
        }
    }

    static let unsupported = Failure(
        "unsupportedCapability", "Zone-change diagnostics require an explicit custom record zone.",
        next: "Select a discovered custom zone or use database-change diagnostics.")

    /// Resolve scope and closed operation registry before reading any credential.
    func checked(_ selector: JSON, _ operation: Operation) throws -> (Profile, String) {
        let profile = try Profile.select(profiles, selector["profileId"])
        guard let scope = selector["scope"].text, profile.scopes.contains(scope) else { throw Failure.invalid }
        try operation.validate(mode: profile.mode, scope: scope)
        return (profile, scope)
    }

    /// Permit exact identifiers but reject ASCII control characters.
    static func validName(_ name: String) -> Bool { !name.isEmpty && !name.utf8.contains { $0 < 32 || $0 == 127 } }

    /// Shared views always require the actual zone owner.
    func exact(_ selector: JSON, _ scope: String) throws -> JSON {
        if selector == .missing || selector["handle"] != .missing { return .missing }
        guard let name = selector["zoneName"].text, Self.validName(name),
            scope != "shared" || selector["ownerRecordName"] != .missing
        else { throw Failure.invalid }
        let owner = selector["ownerRecordName"].text ?? "_defaultOwner"
        guard Self.validName(owner) else { throw Failure.invalid }
        return ["zoneName": .string(name), "ownerRecordName": .string(owner)]
    }

    /// Resolve only a previously issued owner-aware identity.
    func resolved(_ selector: JSON, _ explicit: JSON, _ view: Session.View) throws -> JSON {
        if selector["handle"] != .missing { return try handles.resolve(selector["handle"], zoneContext(view)) }
        return explicit
    }

    /// Zone selectors can only cross operations within the exact original view.
    func zoneContext(_ view: Session.View) -> JSON { ["view": view.identity, "operation": "zone"] }

    /// Preserve the effect of a completed rotation when projecting a malformed provider response.
    func project(_ view: Session.View, _ action: () throws -> JSON) throws -> JSON {
        do { return try action() } catch {
            var failure = Failure.safe(error)
            if view.profile.mode == "web-user" && failure.details["sessionEffect"] == "unchanged" {
                failure.details["sessionEffect"] = "rotated"
            }
            throw failure
        }
    }

    /// Remote results separate coverage from execution and local authentication effects.
    func envelope(
        _ view: Session.View, _ data: JSON, status: JSON = "ok", completeness: JSON = "completeForRequest",
        limitations: JSON = []
    ) -> JSON {
        let partial = data["errors"].values?.isEmpty == false
        return [
            "status": partial ? "partial" : status, "execution": "completed", "remoteDataEffect": "none",
            "sessionEffect": view.profile.mode == "web-user" ? "rotated" : "unchanged",
            "completeness": partial ? "partial" : completeness, "context": view.context, "observedAt": Self.now,
            "limitations": limitations, "data": data,
        ]
    }
    static var now: JSON { .string(Date().ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))) }

    /// Reorder exact responses and apply one payload budget across all requested names.
    func records(_ view: Session.View, _ zone: JSON, _ names: [JSON], _ fields: [String] = []) async throws -> JSON {
        let body = try await session.read(.lookupRecords, view, Self.lookup(zone, names, fields))
        return try project(view) {
            var projection = Projection(view.profile, zone)
            let ordered = try projection.ordered(body, names: names)
            return envelope(view, .array(try ordered.map { try projection.record($0, fields) }))
        }
    }

    // MARK: - Private

    /// Offline policy never reads storage and never exposes a credential reference.
    private func context(_ selector: JSON) throws -> JSON {
        let selected = selector == .missing ? profiles : [try Profile.select(profiles, selector)]
        let entries = selected.map { profile -> JSON in
            [
                "id": .string(profile.id), "containerId": .string(profile.container),
                "environment": .string(profile.environment), "backend": "web-services",
                "authenticationMode": .string(profile.mode), "allowedScopes": .array(profile.scopes.map(JSON.string)),
                "recordPolicy": profile.policy,
            ]
        }
        return [
            "status": "ok", "authenticationAttempted": false, "remoteProbeAttempted": false,
            "sessionRecovery": [
                "mode": session.recovery.mode, "tool": "recover_session",
                "guidanceResource": "cloudkit://troubleshooting",
            ], "profiles": .array(entries), "capabilityState": Self.capability(false),
            "limitations": [
                "Live CloudKit capability and current authorization are established only by an explicit probe or diagnostic call."
            ],
        ]
    }

    /// Avoid interpreting documentation as evidence of live authorization.
    private static func capability(_ authorized: Bool) -> JSON {
        ["documented": true, "implemented": true, "liveVerified": false, "currentlyAuthorized": .bool(authorized)]
    }

    /// Issue only opaque zone handles and process-local owner aliases.
    private func zones(_ view: Session.View, _ zone: JSON, _ operation: Operation) async throws -> JSON {
        let exact = operation == .lookupZones
        let body = try await session.read(operation, view, exact ? ["zones": [zone]] : [:])
        return try project(view) {
            let array = try Projection.collection(body["zones"], exact ? 1 : 100)
            if exact {
                guard let first = array.first else { return envelope(view, ["outcome": "notFoundInView"]) }
                if first["serverErrorCode"].bounded(128) {
                    return envelope(view, ["outcome": Projection.outcome(first["serverErrorCode"])])
                }
            }
            let zones = try array.map(Projection.identity)
            let issued = try handles.issue("zone", zones.map { (zoneContext(view), $0) })
            let entries = zip(zones, issued).map { identity, handle -> JSON in
                [
                    "handle": handle, "outcome": exact ? "present" : .missing,
                    "zoneName": view.profile.policy["discloseZoneNames"] == true ? identity["zoneName"] : .missing,
                    "ownerAlias": session.alias(
                        "owner", view.profile.container, identity["ownerRecordName"].text ?? ""),
                ]
            }
            return envelope(view, exact ? entries[0] : .array(entries))
        }
    }

    /// Use explicit desired keys, even when requesting metadata only.
    private static func lookup(_ zone: JSON, _ names: [JSON], _ fields: [String] = []) -> JSON {
        [
            "zoneID": zone, "records": .array(names.map { ["recordName": $0] }),
            "desiredKeys": .array(fields.map(JSON.string)), "numbersAsStrings": true,
        ]
    }

    /// Request share metadata only through a proven exact-record reference.
    private func share(_ view: Session.View, _ zone: JSON, _ name: JSON) async throws -> JSON {
        let projection = Projection(view.profile, zone)
        let first = try await session.read(.lookupRecords, view, Self.lookup(zone, [name]))
        return try await followShare(view, zone, projection, name, first)
    }

    /// Keep a first-read rotation visible even if a second lookup fails locally.
    private func followShare(_ view: Session.View, _ zone: JSON, _ projection: Projection, _ name: JSON, _ first: JSON)
        async throws -> JSON
    {
        do {
            let record = try projection.ordered(first, names: [name])[0]
            if record == .missing {
                return envelope(
                    view, ["outcome": "unknown"], status: "unavailable", completeness: "notEstablished",
                    limitations: ["The exact selected record was omitted from the provider response."])
            }
            if record["serverErrorCode"].bounded(128) {
                return envelope(
                    view, ["outcome": Projection.outcome(record["serverErrorCode"])], status: "unavailable",
                    limitations: ["The selected record lookup returned a per-item provider error."])
            }
            let reference = record["share"]["recordName"]
            guard reference.bounded(1024) else {
                return envelope(
                    view, ["outcome": "unavailable"], status: "unavailable", completeness: "notEstablished",
                    limitations: ["The selected record did not expose a proven share-record reference in this view."])
            }
            let second = try await session.read(.lookupRecords, view, Self.lookup(zone, [reference]))
            let result = try Projection.share(projection.ordered(second, names: [reference])[0])
            return result["outcome"] == "present"
                ? envelope(view, result) : envelope(view, result, status: "unavailable", completeness: "notEstablished")
        } catch { return try project(view) { throw error } }
    }

    /// Predicate data and notification targets are never returned.
    private func subscriptions(_ view: Session.View) async throws -> JSON {
        let body = try await session.read(.listSubscriptions, view, [:])
        return try project(view) {
            var entries: [JSON] = []
            var errors: [JSON] = []
            for item in try Projection.collection(body["subscriptions"], 100) {
                if item["serverErrorCode"].bounded(128) {
                    errors.append(["outcome": Projection.outcome(item["serverErrorCode"])])
                } else {
                    let type = item["subscriptionType"]
                    entries.append([
                        "type": ["query", "zone", "database"].contains(type) ? type : "unknown",
                        "zonePresent": .bool(item["zoneID"].fields?.isEmpty == false),
                        "predicatePresent": .bool(item["query"].fields?.isEmpty == false),
                    ])
                }
            }
            return envelope(
                view, ["subscriptions": .array(entries), "errors": .array(errors)],
                limitations: [
                    "Provider-visible subscription metadata does not establish client registration or notification delivery."
                ])
        }
    }
}
