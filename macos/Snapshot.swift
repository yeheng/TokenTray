import Foundation

struct Snapshot: Decodable {
    struct Account: Decodable, Identifiable {
        let id: String
        let sources: [Source]
    }
    struct Source: Codable, Identifiable {
        let id, label, message, scope, health: String
        let host, secretLabel, loginUrl: String?
        let loginDomains: [String]?
        let fetchedAt: Int64?
        let cadenceMs, staleAfterMs, retryAt: Int64?
        let fetching: Bool
        let balances: [Balance]
        let adapterVersion: Int
        let consoleUrl: String?
        var console: URL? {
            guard let url = consoleUrl.flatMap(URL.init(string:)), url.scheme == "https",
                  url.host != nil, url.user == nil, url.password == nil else { return nil }
            return url
        }
        var scopeLabel: String {
            if id == "codex-rollout" { return "本机记录，不区分账号" }
            switch scope {
            case "personal": return "个人"
            case "organization": return "组织"
            default: return "范围未核实"
            }
        }
        var needsAuthorization: Bool {
            health == "session_expired" || (health == "auth_required" && fetchedAt != nil)
        }
        var cadence: TimeInterval { Double(cadenceMs ?? 300_000) / 1000 }
    }
    struct Balance: Codable {
        enum Confidence: String, Codable { case reported, derived }
        let id: String
        struct Measure: Codable { let pct: Double? }
        let measure: Measure?
        let resetsAt: Int64?
        let observedAt: Int64?
        let confidence: Confidence
    }
    struct Dashboard: Decodable {
        let widgets: [Widget]
        let tokenUsage: TokenUsage?
        let agentUsage: [TokenUsage]?
        let usageFetching: Bool?
        let builtinPrices: [String: ModelPrice]?
        var agents: [TokenUsage] { agentUsage ?? tokenUsage?.all ?? [] }
    }
    struct TokenUsage: Decodable {
        let source: String
        let label: String?
        let fetchedAt: Int64?
        let error: String?
        let windows: [Window]
        let extendedWindows: [Window]?
        let calendarWindows: [Window]?
        let pricingAsOf: String?
        var allWindows: [Window] { windows + (extendedWindows ?? []) }
        var periods: [Window] { allWindows + (calendarWindows ?? []) }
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
    struct Window: Decodable, Identifiable {
        enum Period: String, Decodable { case today, month }
        struct Trend: Decodable {
            // Same component order as the core: fresh input, cache read, output, cache write.
            let parts: [[UInt64]]
            let costs: [String]?
            let writeUsd: String?
            let records: UInt64
            let sessions, subagent: UInt64?
            let first, last: Int64?

            func valid(count: Int, total: UInt64, price: String?) -> Bool {
                guard parts.count == count, (subagent ?? 0) <= total, (sessions ?? 0) <= records,
                      (records == 0) == (total == 0), (first == nil) == (last == nil),
                      (first ?? 0) <= (last ?? 0) else { return false }
                var rest = total
                for row in parts {
                    guard row.count == 4 else { return false }
                    for n in row {
                        guard n <= rest else { return false }
                        rest -= n
                    }
                }
                guard rest == 0 else { return false }
                guard let costs else { return price == nil && writeUsd == nil }
                guard costs.count == count, let price, let amount = Decimal(string: price) else { return false }
                var sum: Decimal = 0
                for cost in costs {
                    guard let value = Decimal(string: cost), value >= 0 else { return false }
                    sum += value
                }
                if let writeUsd {
                    guard let writes = Decimal(string: writeUsd), writes >= 0, writes <= sum else { return false }
                }
                return sum == amount
            }

            var totals: [UInt64] {
                (0..<4).map { index in parts.reduce(0) { $0 + $1[index] } }
            }
        }
        struct Model: Decodable {
            let trend: Trend?
            enum Basis: String, Decodable { case log, rates, mixed, unpriced }
            let name: String
            let tokens: UInt64
            let estimatedUsd: String?
            let basis: Basis?
            func basisLabel(custom: Bool) -> String? {
                switch basis {
                case .log: return "日志费用"
                case .rates: return custom ? "自定义单价" : "内置单价"
                case .mixed: return custom ? "日志与自定义单价" : "日志与单价"
                case .unpriced: return "未计价"
                case nil: return nil
                }
            }
        }
        let trend: Trend?
        let models: [Model]?
        let partial: Bool?
        let estimatedUsd: String?
        static let durations = [1, 3, 7, 24, 168, 720]
        let hours: Int?
        let period: Period?
        let bucketStarts: [Int64]?
        var id: String { period?.rawValue ?? String(hours ?? 0) }
        var label: String {
            guard let hours else { return period == .today ? "今天" : "本月" }
            return hours > 24 ? "最近 \(hours / 24) 天" : "最近 \(hours) 小时"
        }
        let firstObservedAt: Int64?
        var minutesPerBucket: Int { (hours ?? 0) * 60 / buckets.count }
        var bucketLabel: String {
            if let period { return period == .month ? "每天" : "每小时" }
            switch minutesPerBucket {
            case 1440: return "每 24 小时"
            case 60: return "每小时"
            default: return "每 \(minutesPerBucket) 分钟"
            }
        }
        var average: String {
            let unit: String, count: Int
            if let hours {
                (unit, count) = hours > 24 ? ("日均", hours / 24)
                    : hours > 3 ? ("每小时", hours) : ("每分钟", hours * 60)
            } else {
                (unit, count) = (period == .month ? "日均" : "每小时", buckets.count)
            }
            let value = Double(total) / Double(count)
            return unit + " " + value.formatted(.number.precision(.fractionLength(0...1)))
        }
        let total, uncached, cached, output: UInt64
        let cacheWrite: UInt64?
        let buckets: [UInt64]
        var hitRate: Double? {
            total > output ? Double(cached) / Double(total - output) : nil
        }

        func filtered(by name: String) -> Self {
            guard let model = models?.first(where: { $0.name == name }), let series = model.trend else { return self }
            let parts = series.totals
            return Self(trend: series, models: [model], partial: model.estimatedUsd == nil,
                        estimatedUsd: model.estimatedUsd, hours: hours, period: period, bucketStarts: bucketStarts,
                        firstObservedAt: series.first, total: model.tokens, uncached: parts[0], cached: parts[1],
                        output: parts[2], cacheWrite: parts[3], buckets: series.parts.map { $0.reduce(0, +) },
                        observedAt: series.last)
        }

        var valid: Bool {
            func matches(_ values: [UInt64]) -> Bool {
                var rest = total
                for value in values {
                    guard value <= rest else { return false }
                    rest -= value
                }
                return rest == 0
            }
            if let trend {
                guard trend.valid(count: buckets.count, total: total, price: estimatedUsd),
                      trend.totals == [uncached, cached, output, cacheWrite ?? 0],
                      trend.parts.map({ $0.reduce(0, +) }) == buckets,
                      trend.first == firstObservedAt, trend.last == observedAt else { return false }
            }
            if let models {
                guard matches(models.map(\.tokens)), Set(models.map(\.name)).count == models.count,
                      partial == models.contains(where: { $0.estimatedUsd == nil }) else { return false }
                var sum: Decimal?
                for model in models {
                    guard model.tokens > 0, !model.name.isEmpty, model.name.utf8.count <= 80 else { return false }
                    if let detail = model.trend {
                        guard detail.valid(count: buckets.count, total: model.tokens, price: model.estimatedUsd),
                              let first = detail.first, let last = detail.last,
                              first >= (firstObservedAt ?? 0), last <= (observedAt ?? 0) else { return false }
                    }
                    if let basis = model.basis, (basis == .unpriced) != (model.estimatedUsd == nil) { return false }
                    if let cost = model.estimatedUsd {
                        guard let amount = Decimal(string: cost), amount >= 0 else { return false }
                        sum = (sum ?? 0) + amount
                    }
                }
                if let trend {
                    var remaining = trend.parts
                    for model in models {
                        guard let detail = model.trend else { return false }
                        for i in buckets.indices {
                            for j in 0..<4 {
                                guard remaining[i][j] >= detail.parts[i][j] else { return false }
                                remaining[i][j] -= detail.parts[i][j]
                            }
                        }
                    }
                }
                guard sum == estimatedUsd.flatMap({ Decimal(string: $0) }) else { return false }
            }
            if let firstObservedAt {
                guard let observedAt, firstObservedAt <= observedAt else { return false }
            }
            if let hours {
                guard period == nil, bucketStarts == nil,
                      buckets.count == [1: 12, 3: 12, 7: 14, 24: 24, 168: 7, 720: 30][hours] else { return false }
            } else {
                guard let period, let starts = bucketStarts, starts.count == buckets.count,
                      (1...(period == .month ? 31 : 25)).contains(starts.count), starts[0] >= 0,
                      zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }),
                      firstObservedAt.map({ $0 >= starts[0] }) ?? true else { return false }
            }
            return matches(buckets)
                && matches([uncached, cached, output, cacheWrite ?? 0])
        }
        let observedAt: Int64?
    }
    struct Widget: Codable {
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
        let sources = snapshot.accounts.flatMap(\.sources)
        guard Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ Set($0.balances.map(\.id)).count == $0.balances.count })
        else { throw Failure.invalidReference }
        if let prices = snapshot.dashboard.builtinPrices, !prices.values.allSatisfy(\.valid) {
            throw Failure.invalidReference
        }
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
                        ? (agent.fetchedAt != nil && agent.windows.map(\.hours) == Window.durations.map(Optional.some))
                        : agent.windows.isEmpty
                else { throw Failure.invalidReference }
                if let calendar = agent.calendarWindows {
                    guard agent.error == nil, calendar.map(\.period) == [.today, .month],
                          calendar.allSatisfy({ $0.valid && ($0.bucketStarts?.last ?? .max) <= snapshot.generatedAt
                              && ($0.observedAt ?? 0) <= snapshot.generatedAt }),
                          calendar[0].bucketStarts?.first == calendar[1].bucketStarts?.last
                    else { throw Failure.invalidReference }
                }
            }
        } else if let usage = snapshot.dashboard.tokenUsage {
            guard usage.source == "codex-rollout",
                  snapshot.accounts.flatMap(\.sources).contains(where: { $0.id == usage.source }),
                  Set(usage.all.map(\.source)).count == usage.all.count,
                  usage.all.dropFirst().allSatisfy({ ["claude-code", "grok-build"].contains($0.source) && $0.otherSources == nil })
            else { throw Failure.invalidReference }
            for item in usage.all {
                let hours = item.allWindows.compactMap(\.hours).sorted()
                guard item.calendarWindows == nil, item.allWindows.count == hours.count, item.allWindows.allSatisfy(\.valid),
                      item.error == nil ? (item.windows.compactMap(\.hours).sorted() == [1, 3]
                            && (hours == [1, 3] || hours == Window.durations)) : hours.isEmpty
                else { throw Failure.invalidReference }
            }
        }
        var seen = [String: Set<String>]()
        for widget in snapshot.dashboard.widgets {
            guard seen[widget.source, default: []].insert(widget.balance).inserted,
                  let account = snapshot.accounts.first(where: { $0.id == widget.account }),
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
