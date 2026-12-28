import Foundation

struct Profile: Codable, Identifiable {
    enum Provider: String, Codable, CaseIterable {
        case codex, claude, grok
        var name: String {
            switch self {
            case .codex: return "Codex"
            case .claude: return "Claude Code"
            case .grok: return "Grok Build"
            }
        }
    }
    var id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    let provider: Provider
    var name: String
    var connected = false
    var automatic = false
    var expired = false

    static func load(from preferences: UserDefaults) -> [Profile] {
        guard let data = preferences.data(forKey: "profiles"),
              let list = try? JSONDecoder().decode([Profile].self, from: data),
              Set(list.map(\.id)).count == list.count else { return [] }
        return list
    }
}

struct Subscription: Codable {
    struct Window: Codable, Identifiable {
        let id: String
        let title: String
        let used: Double
        let reset: TimeInterval?
        let derived: Bool
    }
    let status: String
    var windows: [Window]?
    var observedAt: Int64?
    var fetchedAt: Int64?
    var observed: Date? { observedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var staleAt: Date? { observed?.addingTimeInterval(600) }
    func isStale(at date: Date) -> Bool { staleAt.map { date >= $0 } ?? true }
    var busy: Bool { ["login", "refresh", "logout"].contains(status) }
    var message: String {
        switch status {
        case "login": return "请在浏览器中完成登录"
        case "refresh": return "正在查询订阅额度…"
        case "logout": return "正在退出登录…"
        case "connected": return "已连接，刷新查看额度"
        case "missing_cli": return "未找到 CLI，请先安装官方客户端"
        case "auth_required", "session_expired": return "登录已失效，请重新登录"
        case "login_failed": return "登录未完成，请重试"
        case "timeout": return "操作超时，请重试"
        case "network_error": return "查询失败，请检查网络或登录状态"
        case "rate_limited": return "查询频繁，请稍后再试"
        case "schema_changed": return "无法识别额度格式，请检查 CLI 版本"
        case "stale": return "额度缓存已过期，请稍后刷新"
        case "no_data": return "未获得此账号的订阅额度"
        case "logout_failed": return "退出未完成，已保留账号，请重试"
        default: return "请检查 CLI 和账号目录权限"
        }
    }

    static func run(_ profile: Profile, _ action: String) -> Subscription {
        struct Request: Encodable {
            let id, action: String
            let provider: Profile.Provider
        }
        do {
            let request = Request(id: profile.id, action: action, provider: profile.provider)
            let data = try JSONEncoder().encode(request)
            let reply = try takeJSON(tm_subscription_json(String(decoding: data, as: UTF8.self)))
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(Self.self, from: reply)
        } catch { return Subscription(status: "read_error") }
    }
}

extension Tray {
    func nameError(_ name: String, provider: Profile.Provider, except id: String? = nil) -> String? {
        if name.isEmpty { return "请输入备注" }
        if name.count > 24 { return "备注最多 24 个字" }
        if profiles.contains(where: { $0.id != id && $0.provider == provider && $0.name == name }) {
            return "同平台已有此备注"
        }
        return nil
    }

    func rename(_ id: String, to draft: String) -> Bool {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = profiles.firstIndex(where: { $0.id == id }),
              nameError(name, provider: profiles[index].provider, except: id) == nil else { return false }
        profiles[index].name = name
        return true
    }

    func updateSubscriptions(force: Bool = false) {
        guard force || refreshInterval > 0 else { return }
        for profile in profiles where profile.connected && !profile.expired {
            if force || (profile.automatic && history[profile.id, default: RefreshHistory()]
                .due(at: Date(), cadence: 300, force: false)) { perform("refresh", profile) }
        }
    }

    func perform(_ action: String, _ profile: Profile) {
        let id = profile.id
        guard subscriptions[id]?.busy != true else { return }
        if action == "refresh", history[id]?.due(at: Date(), cadence: 300, force: true) == false { return }
        subscriptions[id] = Subscription(status: action)
        DispatchQueue.global(qos: .utility).async {
            let result = Subscription.run(profile, action)
            DispatchQueue.main.async {
                guard let index = self.profiles.firstIndex(where: { $0.id == id }) else { return }
                if action == "refresh" {
                    self.history[id, default: RefreshHistory()].record(result.status, at: Date(), cadence: 300)
                }
                self.subscriptions[id] = result
                if result.status == "ok" { self.checkAlerts() }
                if action == "logout" {
                    if result.status == "disconnected" {
                        self.remove(id)
                    } else {
                        self.subscriptions[id] = Subscription(status: "logout_failed")
                    }
                } else if result.status == "connected" {
                    self.forgetAlerts(for: "profile:\(id)")
                    self.history[id] = nil
                    self.profiles[index].expired = false
                    self.profiles[index].connected = true
                    self.perform("refresh", self.profiles[index])
                } else if ["auth_required", "session_expired"].contains(result.status) {
                    self.profiles[index].expired = true
                }
            }
        }
    }

    func remove(_ id: String) {
        clearOverviewSelection("profile:\(id)")
        profiles.removeAll { $0.id == id }
        subscriptions[id] = nil
        history[id] = nil
    }
}
