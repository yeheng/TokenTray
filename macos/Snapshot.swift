import Foundation

struct Snapshot: Decodable {
    struct Account: Decodable, Identifiable {
        let id: String
        let sources: [Source]
    }
    struct Source: Decodable, Identifiable {
        let id, label, message, scope, health: String
        let host, secretLabel: String?
        let fetching: Bool
        let balances: [Balance]
    }
    struct Balance: Decodable {
        let id: String
        struct Measure: Decodable { let pct: Double? }
        let measure: Measure?
        let resetsAt: Int64?
    }
    struct Dashboard: Decodable {
        let widgets: [Widget]
        let tokenUsage: TokenUsage?
    }
    struct TokenUsage: Decodable {
        let source: String
        let error: String?
        let windows: [Window]
    }
    struct Window: Decodable {
        let hours: Int
        let total, uncached, cached, output: UInt64
        let buckets: [UInt64]
        let observedAt: Int64?
    }
    struct Widget: Decodable {
        let account, source, balance, title, primary, secondary, freshness, state, severity: String
        let a11ySummary: String
    }
    let generatedAt: Int64
    let accounts: [Account]
    let dashboard: Dashboard

    static let version = 4
    enum Failure: LocalizedError {
        case mismatch(Int), invalidReference, command(String)
        var errorDescription: String? {
            switch self {
            case .mismatch(let actual): return "快照版本不匹配，收到 v\(actual)，需要 v\(Snapshot.version)"
            case .invalidReference: return "无法确认数值来源"
            case .command(let message): return message
            }
        }
    }

    static func decode(_ data: Data) throws -> Self {
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let header = try decoder.decode(Header.self, from: data)
        guard header.schemaVersion == version else { throw Failure.mismatch(header.schemaVersion) }
        let snapshot = try decoder.decode(Self.self, from: data)
        if let usage = snapshot.dashboard.tokenUsage {
            guard usage.source == "codex-rollout",
                  snapshot.accounts.flatMap(\.sources).contains(where: { $0.id == usage.source }),
                  usage.windows.allSatisfy({ $0.buckets.count == 12 && [1, 3].contains($0.hours) })
            else { throw Failure.invalidReference }
        }
        for widget in snapshot.dashboard.widgets {
            guard let account = snapshot.accounts.first(where: { $0.id == widget.account }),
                  let source = account.sources.first(where: { $0.id == widget.source }),
                  source.balances.contains(where: { $0.id == widget.balance })
            else { throw Failure.invalidReference }
        }
        return snapshot
    }
}

func takeJSON(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Data {
    guard let pointer else { throw Snapshot.Failure.command("核心未返回数据") }
    defer { tm_string_free(pointer) }
    return Data(bytes: pointer, count: strlen(pointer))
}
