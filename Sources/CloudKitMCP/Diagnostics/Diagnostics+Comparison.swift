import Foundation

extension Diagnostics {
    /// Validate both selectors and bindings before either independent observation can be dispatched.
    func compare(_ input: JSON) async throws -> JSON {
        let (first, firstScope) = try checked(input["left"], .lookupRecords)
        let (second, secondScope) = try checked(input["right"], .lookupRecords)
        let leftInput = try exact(input["leftZone"], firstScope)
        let rightInput = try exact(input["rightZone"], secondScope)
        guard let names = input["recordNames"].values, names.allSatisfy({ Self.validName($0.text ?? "") }) else {
            throw Failure.invalid
        }
        let left = try await session.snapshot(first, firstScope)
        let right = try await session.snapshot(second, secondScope)
        let leftZone = try resolved(input["leftZone"], leftInput, left)
        let rightZone = try resolved(input["rightZone"], rightInput, right)
        async let one = observe(left, leftZone, names)
        async let two = observe(right, rightZone, names)
        let (lhs, rhs) = await (one, two)
        let afterLeft = try await session.snapshot(first, firstScope)
        let afterRight = try await session.snapshot(second, secondScope)
        let matching = first.binding == second.binding
        let verified =
            matching && leftZone == rightZone && afterLeft.bound && afterRight.bound && left.epoch == afterLeft.epoch
            && right.epoch == afterRight.epoch
        let same = afterLeft.alias == afterRight.alias
        var limitations: [JSON] = []
        if lhs.side["status"] == "rejected" { limitations.append("Left view failed independently.") }
        if rhs.side["status"] == "rejected" { limitations.append("Right view failed independently.") }
        var conclusions: [JSON] = []
        if !matching {
            conclusions.append([
                "category": "environmentMismatch", "confidence": "high", "recordSelector": "all",
                "evidence": ["The selected container or environment differs between the two explicit views."],
                "limitations": .array(limitations),
                "nextStep":
                    "Select matching container and environment contexts, or explicitly interpret this as a cross-environment diagnostic.",
            ])
        } else {
            var seen = Set<JSON>()
            for (index, name) in names.enumerated() where seen.insert(name).inserted {
                conclusions.append(
                    try Self.conclusion(
                        Handles.digest(name), lhs.records[index], rhs.records[index], verified && limitations.isEmpty,
                        same, limitations))
            }
        }
        return [
            "left": lhs.side, "right": rhs.side, "samePrincipal": .bool(same),
            "identityMapping": verified ? "verified" : "explicitUnverified",
            "observationWindows": ["left": lhs.window, "right": rhs.window], "conclusions": .array(conclusions),
        ]
    }

    // MARK: - Private

    /// One failure cannot erase the independently observed side.
    private func observe(_ view: Session.View, _ zone: JSON, _ names: [JSON]) async -> (
        side: JSON, records: [JSON], window: JSON
    ) {
        let start = Self.now
        do {
            let response = try await records(view, zone, names)
            guard let items = response["data"].values, items.count == names.count else { throw Failure.malformed }
            return (["status": "fulfilled"], items, ["from": start, "to": Self.now])
        } catch {
            return (
                ["status": "rejected", "errorCode": Failure.safe(error).code],
                Array(repeating: .missing, count: names.count), ["from": start, "to": Self.now]
            )
        }
    }

    /// Distinguish exact absence, missing evidence and permission failures.
    private static func conclusion(
        _ selector: JSON, _ left: JSON, _ right: JSON, _ verified: Bool, _ same: Bool, _ issues: [JSON]
    ) -> JSON {
        var limits = issues
        if same {
            limits.append(
                "Both profiles resolve to the same authenticated principal; this is not an owner-versus-participant observation."
            )
        }
        func result(_ category: JSON, _ confidence: JSON, _ evidence: JSON, _ next: JSON) -> JSON {
            [
                "category": category, "confidence": confidence, "recordSelector": selector, "evidence": [evidence],
                "limitations": .array(limits), "nextStep": next,
            ]
        }
        if !verified {
            return result(
                "inconclusive", "low", "Record correspondence or principal identity is not verified.",
                "Verify owner-aware zone and principal correspondence before interpreting visibility.")
        }
        if same {
            return result(
                "inconclusive", "high", "Both profiles resolve to the same authenticated principal.",
                "Use two independently authenticated principals before interpreting this as an owner-versus-participant comparison."
            )
        }
        let states = [left["outcome"], right["outcome"]]
        if states.contains("inaccessible") || states.contains("unknown") {
            return result(
                "inconclusive", "low", "At least one view returned an inaccessible or unknown per-record observation.",
                "Restore authorization or provider compatibility and repeat the exact lookup before interpreting visibility or absence."
            )
        }
        if states == ["present", "present"] {
            limits.insert(
                "Observations are not transactional and change-tag comparability does not prove full payload equality.",
                at: 0)
            if left["changeTag"] != .missing && left["changeTag"] == right["changeTag"] {
                return result(
                    "matchingObservedMetadata", "medium",
                    "Both authorized views observed the corresponding record with the same available change tag.",
                    "Use app-local evidence if the client still appears stale.")
            }
            return result(
                "inconclusive", "low",
                "Both authorized views observed the corresponding record, but available metadata differs or is incomplete.",
                "Compare bounded selected fields or collect client-side synchronization evidence.")
        }
        if states.contains("present") {
            limits.insert("This does not establish upload failure or global nonexistence.", at: 0)
            return result(
                "visibilityMismatch", "medium",
                "The record was present in one authorized view and explicitly not found in the other.",
                "Inspect sharing permission and perform exact lookup in the non-observing view; use client logs to assess upload state."
            )
        }
        limits.insert("Remote absence alone cannot establish whether a client upload failed.", at: 0)
        return result(
            "uploadFailureNotEstablished", "high",
            "Neither bounded remote observation positively established the record in both views.",
            "Collect the originating client's upload queue, CKSyncEngine state, and privacy-safe logs.")
    }
}
