// Slice of `GET /v1/omlx-ecg/status`, served by the steering middleware.
// The route is not under /admin/api, so it is not part of OMLXClient's
// surface; SteeringScreen fetches it directly.

import Foundation

struct SteeringStatusDTO: Decodable, Equatable, Sendable {
    struct AliasInfo: Decodable, Equatable, Sendable {
        let baseModel: String?
        let ready: Bool?
    }

    struct LogEvent: Decodable, Equatable, Sendable {
        let ts: String?
        let event: String?
        let detail: String?
    }

    let version: String?
    let omlx: String?
    let sweep: Bool?
    /// The folder the running server reads profiles from.
    let profilesDir: String?
    let failed: [String: String]?
    /// Why the aliases are not ready yet, when the server knows.
    let reason: String?
    /// Machine-readable form of `reason`, so the app can localise it.
    let reasonKind: String?
    let reasonParam: String?
    let patched: [String]?
    let aliases: [String: AliasInfo]?
    let stats: [String: Int]?
    /// Unix time when the current counting window began.
    let startedAt: Double?
    let logFile: String?
    let recentErrors: [LogEvent]?

    var requests: Int { stats?["requests"] ?? 0 }

    var readyAliases: [String] {
        (aliases ?? [:]).filter { $0.value.ready == true }.map(\.key).sorted()
    }
}
