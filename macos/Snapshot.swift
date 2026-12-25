import Foundation

struct Snapshot: Decodable {
    struct Account: Decodable, Identifiable {
        let id: String
        let sources: [Source]
    }
    struct Source: Decodable, Identifiable {
        let id, label, message, scope, health: String
        let host, secretLabel, loginUrl: String?
        let fetchedAt: Int64?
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
        let agentUsage: [TokenUsage]?
        let usageFetching: Bool?
        var agents: [TokenUsage] { agentUsage ?? tokenUsage?.all ?? [] }
    }
    struct TokenUsage: Decodable {
        let source: String
        let label: String?
        let fetchedAt: Int64?
        let error: String?
        let windows: [Window]
        let extendedWindows: [Window]?
        var allWindows: [Window] { windows + (extendedWindows ?? []) }
        let otherSources: [TokenUsage]?
        var all: [TokenUsage] { [self] + (otherSources ?? []) }
        var name: String {
            if let label { return label }
            switch source {
            case "claude-code": return "Claude Code"
            case "grok-build": return "Grok Build"
            case "codex-rollout": return "Codex"
            default: return source
            }
        }
    }
    struct Window: Decodable {
        struct Model: Decodable {
            let name: String
            let tokens: UInt64
            let estimatedUsd: String?
        }
        let models: [Model]?
        let partial: Bool?
        let estimatedUsd: String?
        static let durations = [1, 3, 7, 24, 168, 720]
        static func label(_ hours: Int) -> String {
            hours > 24 ? "最近 \(hours / 24) 天" : "最近 \(hours) 小时"
        }
        let hours: Int
        let firstObservedAt: Int64?
        var minutesPerBucket: Int { hours * 60 / buckets.count }
        var bucketLabel: String {
            switch minutesPerBucket {
            case 1440: return "每 24 小时"
            case 60: return "每小时"
            default: return "每 \(minutesPerBucket) 分钟"
            }
        }
        var average: String {
            let (unit, count) = hours > 24 ? ("日均", hours / 24)
                : hours > 3 ? ("每小时", hours) : ("每分钟", hours * 60)
            let value = Double(total) / Double(count)
            return unit + " " + value.formatted(.number.precision(.fractionLength(0...1)))
        }
        let total, uncached, cached, output: UInt64
        let cacheWrite: UInt64?
        let buckets: [UInt64]
        var valid: Bool {
            func matches(_ values: [UInt64]) -> Bool {
                var rest = total
                for value in values {
                    guard value <= rest else { return false }
                    rest -= value
                }
                return rest == 0
            }
            if let models {
                guard matches(models.map(\.tokens)), Set(models.map(\.name)).count == models.count,
                      partial == models.contains(where: { $0.estimatedUsd == nil }) else { return false }
                var sum: Decimal?
                for model in models {
                    guard model.tokens > 0, !model.name.isEmpty, model.name.utf8.count <= 80 else { return false }
                    if let cost = model.estimatedUsd {
                        guard let amount = Decimal(string: cost), amount >= 0 else { return false }
                        sum = (sum ?? 0) + amount
                    }
                }
                guard sum == estimatedUsd.flatMap({ Decimal(string: $0) }) else { return false }
            }
            if let firstObservedAt {
                guard let observedAt, firstObservedAt <= observedAt else { return false }
            }
            let count = [1: 12, 3: 12, 7: 14, 24: 24, 168: 7, 720: 30][hours]
            return buckets.count == count && matches(buckets)
                && matches([uncached, cached, output, cacheWrite ?? 0])
        }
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
        let sourceIDs = snapshot.accounts.flatMap(\.sources).map(\.id)
        guard Set(sourceIDs).count == sourceIDs.count else { throw Failure.invalidReference }
        if let agents = snapshot.dashboard.agentUsage {
            guard !agents.isEmpty, Set(agents.map(\.source)).count == agents.count else {
                throw Failure.invalidReference
            }
            for agent in agents {
                guard let label = agent.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      label.count <= 40, !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      agent.source.range(of: #"^[a-z][a-z0-9-]{0,63}\z"#, options: .regularExpression) != nil,
                      agent.otherSources == nil, agent.extendedWindows == nil,
                      agent.windows.allSatisfy(\.valid),
                      agent.error == nil
                        ? (agent.fetchedAt != nil && agent.windows.map(\.hours).sorted() == Window.durations)
                        : agent.windows.isEmpty
                else { throw Failure.invalidReference }
            }
        } else if let usage = snapshot.dashboard.tokenUsage {
            guard usage.source == "codex-rollout",
                  snapshot.accounts.flatMap(\.sources).contains(where: { $0.id == usage.source }),
                  Set(usage.all.map(\.source)).count == usage.all.count,
                  usage.all.dropFirst().allSatisfy({ ["claude-code", "grok-build"].contains($0.source) && $0.otherSources == nil })
            else { throw Failure.invalidReference }
            for item in usage.all {
                let hours = item.allWindows.map(\.hours).sorted()
                guard item.allWindows.allSatisfy(\.valid),
                      item.error == nil ? (item.windows.map(\.hours).sorted() == [1, 3]
                            && (hours == [1, 3] || hours == Window.durations)) : hours.isEmpty
                else { throw Failure.invalidReference }
            }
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
