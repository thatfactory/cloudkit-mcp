import Foundation

extension Diagnostics {
    /// Resolve only allowlisted typed predicates. IN accepts homogeneous lists exclusively.
    func filters(_ profile: Profile, _ input: JSON) throws -> JSON {
        guard profile.policy["allowedTypes"].values?.contains(input["recordType"]) == true,
            let filters = input["filters"].values
        else { throw Failure.invalid }
        let converted = try filters.map { filter -> JSON in
            guard profile.policy["queryableFields"].values?.contains(filter["fieldName"]) == true else {
                throw Failure.invalid
            }
            let field = filter["fieldValue"]
            let value: JSON
            if filter["comparator"] == "IN" {
                guard let list = field["values"].values, Set(list.map { $0["kind"] }).count == 1 else {
                    throw Failure.invalid
                }
                value = .array(try list.map(Self.scalar))
            } else {
                value = try Self.scalar(field)
            }
            return [
                "comparator": filter["comparator"], "fieldName": filter["fieldName"], "fieldValue": ["value": value],
            ]
        }
        return ["recordType": input["recordType"], "filterBy": .array(converted)]
    }

    /// Bind provider continuation to the exact zone, query and normalized page size.
    func queryRecords(_ view: Session.View, _ zone: JSON, _ input: JSON, _ query: JSON) async throws -> JSON {
        let limit = input["limit"].int ?? 50
        let selector: JSON = [
            "recordType": input["recordType"], "filters": input["filters"], "limit": .integer(limit), "zone": zone,
        ]
        let context: JSON = [
            "view": view.identity, "operation": "queryRecords", "selector": try Handles.digest(selector),
        ]
        let cursor = try handles.resolve(input["continuationHandle"], context)
        let request: JSON = [
            "query": query, "zoneID": zone, "resultsLimit": .integer(limit), "desiredKeys": [],
            "numbersAsStrings": true, "continuationMarker": cursor["token"],
        ]
        let body = try await session.read(.queryRecords, view, request)
        return try project(view) {
            var projection = Projection(view.profile, zone)
            let records = try Projection.collection(body["records"], limit).map { try projection.record($0) }
            let marker = body["continuationMarker"]
            var continuation: JSON = .missing
            if marker != .missing && marker != .null {
                let next = try Self.next(marker, true, cursor)
                continuation = try handles.issue("query", [(context, next)])[0]
            }
            return envelope(
                view,
                [
                    "records": .array(records),
                    "page": [
                        "completeness": continuation == .missing ? "completeForRequest" : "partial",
                        "continuationHandle": continuation,
                    ],
                ],
                limitations: [
                    "CloudKit query indexes update asynchronously; an empty result does not establish authoritative absence. Use exact-name lookup when possible."
                ])
        }
    }

    /// Keep a terminal sync token for future observations, distinct from an in-flight traversal.
    func changes(_ view: Session.View, _ zone: JSON, _ start: JSON, _ operation: Operation) async throws -> JSON {
        guard zone["zoneName"] != "_defaultZone" else { throw Self.unsupported }
        let context: JSON = ["view": view.identity, "operation": .string(operation.rawValue), "zone": zone]
        let cursor = try handles.resolve(start["handle"], context)
        let coverage: JSON = cursor == .missing ? "beginning" : "sinceIssuedCursor"
        let request: JSON =
            operation == .getDatabaseChanges
            ? ["resultsLimit": 50, "syncToken": cursor["token"]]
            : [
                "zones": [
                    [
                        "zoneID": zone, "syncToken": cursor["token"], "desiredKeys": [], "numberAsStrings": true,
                        "resultsLimit": 50,
                    ]
                ]
            ]
        let body = try await session.read(operation, view, request)
        return try project(view) {
            if operation == .getDatabaseChanges {
                return try databasePage(view, body, context, cursor, coverage)
            }
            guard let page = try Projection.collection(body["zones"], 1).first, try Projection.identity(page) == zone
            else { throw Failure.malformed }
            if page["serverErrorCode"].bounded(128) {
                return envelope(
                    view,
                    [
                        "changes": [], "errors": [Self.zoneError(page)], "coverage": coverage,
                        "completion": "notEstablished", "stopReason": "zoneError",
                        "continuationAvailable": .bool(cursor != .missing), "continuationHandle": start["handle"],
                    ])
            }
            let next = try Self.next(page["syncToken"], page["moreComing"], cursor)
            var projection = Projection(view.profile, zone)
            let changes = try Projection.collection(page["records"], 50).map { try projection.record($0) }
            let continuation = try handles.issue("zoneCursor", [(context, next)])[0]
            return envelope(
                view,
                [
                    "changes": .array(changes), "errors": [], "coverage": coverage, "moreComing": page["moreComing"],
                    "continuationHandle": continuation,
                ])
        }
    }

    // MARK: - Private

    /// A timestamp must survive an exact calendar round trip.
    private static func scalar(_ field: JSON) throws -> JSON {
        let value = field["value"]
        switch field["kind"] {
        case "timestamp":
            guard let raw = value.text else { throw Failure.invalid }
            let style = Date.ISO8601FormatStyle(includingFractionalSeconds: raw.utf8.count != 20)
            guard let parsed = try? style.parse(raw), style.format(parsed) == raw else { throw Failure.invalid }
            return .integer(Int((parsed.timeIntervalSince1970 * 1000).rounded()))
        case "string":
            guard let text = value.text, text.utf8.count <= 4096 else { throw Failure.invalid }
            return value
        case "number", "boolean": return value
        default: throw Failure.invalid
        }
    }

    /// Detect repeated active markers and short cycles without retaining the prior raw tokens.
    private static func next(_ token: JSON, _ more: JSON, _ cursor: JSON) throws -> JSON {
        guard token.bounded(8192), more == false || more == true else { throw Failure.malformed }
        let digest = try Handles.digest(token)
        var history = more == true ? cursor["history"].values ?? [] : []
        guard !history.contains(digest) else { throw Failure.malformed }
        history.append(digest)
        return ["token": token, "history": .array(Array(history.suffix(16)))]
    }

    /// An error observation is never a retrievable zone handle.
    private static func zoneError(_ item: JSON) -> JSON {
        ["zoneHandle": Handles.opaque("zone-error"), "outcome": Projection.outcome(item["serverErrorCode"])]
    }

    /// Publish all changed-zone selectors together with their cursor or none of them.
    private func databasePage(_ view: Session.View, _ body: JSON, _ context: JSON, _ cursor: JSON, _ coverage: JSON)
        throws -> JSON
    {
        let next = try Self.next(body["syncToken"], body["moreComing"], cursor)
        var zones: [JSON] = []
        var deleted: [JSON] = []
        var errors: [JSON] = []
        for item in try Projection.collection(body["zones"], 100) {
            let zone = try Projection.identity(item)
            if item["serverErrorCode"].bounded(128) {
                errors.append(Self.zoneError(item))
            } else {
                guard !zones.contains(zone) else { throw Failure.malformed }
                zones.append(zone)
                deleted.append(.bool(item["deleted"] == true))
            }
        }
        let issued = try handles.issue("change", zones.map { (zoneContext(view), $0) } + [(context, next)])
        let changed = zip(issued, deleted).map { handle, flag -> JSON in ["handle": handle, "deleted": flag] }
        return envelope(
            view,
            [
                "changedZones": .array(changed), "errors": .array(errors), "coverage": coverage,
                "moreComing": body["moreComing"], "continuationHandle": issued[zones.count],
            ])
    }
}
