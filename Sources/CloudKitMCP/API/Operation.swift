import Foundation
import HTTPTypes

/// Closed Web Services registry. Paths and verbs cannot be supplied by clients.
enum Operation: String, CaseIterable, Sendable {
    case getDatabaseChanges = "changes/database"
    case getZoneChanges = "changes/zone"
    case listSubscriptions = "subscriptions/list"
    case listZones = "zones/list"
    case lookupRecords = "records/lookup"
    case lookupZones = "zones/lookup"
    case probeCurrentUser = "users/caller"
    case queryRecords = "records/query"

    var method: HTTPRequest.Method {
        [.listZones, .listSubscriptions, .probeCurrentUser].contains(self) ? .get : .post
    }

    /// Reject unsupported views before touching the credential directory.
    func validate(mode: String, scope: String) throws {
        if self == .probeCurrentUser && mode == "server-key" { throw Failure.storage }
        if self == .getDatabaseChanges || self == .getZoneChanges {
            guard mode == "web-user" else { throw Failure.storage }
            if scope == "public" {
                throw Failure(
                    "unsupportedCapability", "The selected operation is not supported for this database scope.")
            }
        }
        if scope == "shared" && [.listZones, .lookupZones, .listSubscriptions].contains(self) {
            throw Failure(
                "unverifiedCapability",
                "This operation and database scope have not passed the required live capability gate.")
        }
        guard ["public", "private", "shared"].contains(scope), mode == "web-user" || scope == "public" else {
            throw Failure.scope
        }
    }
}
