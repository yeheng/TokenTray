import SwiftUI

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
    let name: String
    var connected = false
    var automatic = false
    var expired = false

    static func load() -> [Profile] {
        guard let data = UserDefaults.standard.data(forKey: "profiles"),
              let list = try? JSONDecoder().decode([Profile].self, from: data),
              Set(list.map(\.id)).count == list.count else { return [] }
        return list
    }
}

struct Subscription: Decodable {
    struct Window: Decodable {
        let title: String
        let used: Double
        let reset: TimeInterval?
    }
    let status: String
    var windows: [Window]?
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
            return try JSONDecoder().decode(Self.self, from: reply)
        } catch { return Subscription(status: "read_error") }
    }
}

extension Tray {
    func updateSubscriptions(force: Bool = false) {
        for profile in profiles where profile.connected && !profile.expired {
            let due = Date().timeIntervalSince(lastQuery[profile.id] ?? .distantPast) >= 300
            if force || (profile.automatic && due) { perform("refresh", profile) }
        }
    }

    func perform(_ action: String, _ profile: Profile) {
        let id = profile.id
        guard subscriptions[id]?.busy != true else { return }
        subscriptions[id] = Subscription(status: action)
        lastQuery[id] = Date()
        DispatchQueue.global(qos: .utility).async {
            let result = Subscription.run(profile, action)
            DispatchQueue.main.async {
                guard let index = self.profiles.firstIndex(where: { $0.id == id }) else { return }
                self.subscriptions[id] = result
                if action == "logout" {
                    if result.status == "disconnected" {
                        self.remove(id)
                    } else {
                        self.subscriptions[id] = Subscription(status: "logout_failed")
                    }
                } else if result.status == "connected" {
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
        profiles.removeAll { $0.id == id }
        subscriptions[id] = nil
        lastQuery[id] = nil
    }
}

struct Accounts: View {
    @ObservedObject var tray: Tray
    let muted: Color
    @State private var provider = Profile.Provider.codex
    @State private var name = ""
    @State private var automatic = true
    @State private var adding = false
    @State private var removing: String?

    private var label: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { tray.profiles.contains { $0.provider == provider && $0.name == label } }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("平台", selection: $provider) {
                ForEach(Profile.Provider.allCases, id: \.self) { Text($0.name).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("账号备注，最多 24 个字", text: $name).textFieldStyle(.roundedBorder)
                .onChange(of: name) { name = String($0.prefix(24)) }
            if duplicate { Text("同平台已有此备注").font(.callout) }
            Toggle("每 5 分钟自动查询额度", isOn: $automatic).toggleStyle(.checkbox)
            Text("通过官方 CLI 在浏览器中登录。每个账号使用独立目录，不切换终端中的账号。")
                .foregroundStyle(muted).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !tray.profiles.isEmpty { Button("取消") { adding = false } }
                Spacer()
                Button("登录 \(provider.name)") {
                    let profile = Profile(provider: provider, name: label, automatic: automatic)
                    tray.profiles.append(profile)
                    name = ""
                    adding = false
                    tray.perform("login", profile)
                }.disabled(label.isEmpty || label.count > 24 || duplicate)
            }
        }.padding(.vertical, 14)
    }

    private func account(_ profile: Profile) -> some View {
        let id = profile.id
        let reply = tray.subscriptions[id] ?? Subscription(status: profile.connected && !profile.expired ? "connected" : "auth_required")
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(profile.name).font(.headline).lineLimit(1).help(profile.name)
                Text(profile.provider.name).foregroundStyle(muted).font(.callout)
                Spacer()
                if reply.busy {
                    ProgressView().controlSize(.small)
                } else {
                    if !profile.connected || profile.expired {
                        Button("重新登录") { tray.perform("login", profile) }
                    } else {
                        Button("刷新") { tray.perform("refresh", profile) }
                    }
                    Menu {
                        if profile.connected && !profile.expired {
                            Button("重新登录") { tray.perform("login", profile) }
                            Button(profile.automatic ? "暂停自动刷新" : "每 5 分钟自动刷新") {
                                if let i = tray.profiles.firstIndex(where: { $0.id == id }) {
                                    tray.profiles[i].automatic.toggle()
                                    tray.updateSubscriptions()
                                }
                            }
                        }
                        Button("移除账号…", role: .destructive) { removing = id }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("管理账号")
                }
            }
            if removing == id {
                HStack {
                    Text("移除此账号？").font(.callout)
                    Spacer()
                    Button("取消") { removing = nil }
                    Button(profile.connected ? "退出并移除" : "确认移除", role: .destructive) {
                        removing = nil
                        if profile.connected { tray.perform("logout", profile) }
                        else { tray.remove(id) }
                    }
                }
            } else if let windows = reply.windows, reply.status == "ok" {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 10) {
                        ForEach(windows, id: \.title) { w in
                            let reset = w.reset.map(Date.init(timeIntervalSince1970:))
                            let expired = reset.map { $0 <= context.date } ?? false
                            VStack(spacing: 4) {
                                HStack {
                                    Text(w.title)
                                    Spacer()
                                    if expired { Text("已重置，请刷新").foregroundStyle(muted) }
                                    else { Text("已用 \(w.used.formatted(.number.precision(.fractionLength(0...1))))%").fontWeight(.semibold) }
                                }
                                if !expired {
                                    ProgressView(value: min(w.used, 100), total: 100)
                                        .tint(w.used >= 90 ? .orange : .accentColor).accessibilityHidden(true)
                                    if let reset {
                                        Text("\(reset.formatted(.dateTime.month().day().hour().minute())) 重置")
                                            .frame(maxWidth: .infinity, alignment: .leading).font(.callout).foregroundStyle(muted)
                                    }
                                }
                            }.accessibilityElement(children: .combine)
                        }
                    }
                }
                if let stamp = tray.lastQuery[id] {
                    Text("\(stamp, style: .time) 更新 · \(profile.automatic ? "每 5 分钟刷新" : "手动刷新")")
                        .font(.callout).foregroundStyle(muted)
                }
            } else {
                Text(reply.message).font(.callout).foregroundStyle(muted)
            }
        }.padding(.vertical, 14)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if adding || tray.profiles.isEmpty { form }
            else {
                ForEach(tray.profiles) { profile in
                    account(profile)
                    Divider()
                }
                Button { adding = true } label: { Label("添加账号", systemImage: "plus") }.padding(.vertical, 12)
            }
        }
    }
}
