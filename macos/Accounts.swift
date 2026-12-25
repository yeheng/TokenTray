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

    static func load(from preferences: UserDefaults) -> [Profile] {
        guard let data = preferences.data(forKey: "profiles"),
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

struct KeyQuery: View {
    @ObservedObject var tray: Tray
    let source: Snapshot.Source
    let muted: Color
    let button: String
    let onSubmit: () -> Void

    private func query() {
        guard !source.fetching else { return }
        let draft = tray.draftKeys[source.id] ?? ""
        guard !draft.isEmpty || tray.savedKeys.contains(source.id) else { return }
        tray.submitKey(source, draft: draft) { ok in
            if ok { onSubmit() }
        }
    }

    var body: some View {
        if source.loginUrl != nil {
            let session = tray.savedSessions.contains(source.id)
            VStack(alignment: .leading, spacing: 6) {
                Text("网页登录").fontWeight(.medium)
                Text(session ? "会话已保存到 macOS 钥匙串。"
                    : "登录会打开独立窗口，只收集该来源声明的 Cookie 并保存到 macOS 钥匙串。")
                    .font(.callout).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(session ? "重新登录" : "登录") {
                        tray.login(source) { onSubmit() }
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(source.fetching)
                    if session {
                        Button("移除已保存会话") { tray.removeSession(source.id) }
                            .buttonStyle(.link).foregroundStyle(muted)
                    }
                }
            }
        } else {
            let saved = tray.savedKeys.contains(source.id)
            let draft = Binding(get: { tray.draftKeys[source.id] ?? "" }, set: { tray.draftKeys[source.id] = $0 })
            VStack(alignment: .leading, spacing: 6) {
                Text(source.secretLabel ?? "API Key").fontWeight(.medium)
                HStack(spacing: 8) {
                    SecureField(source.secretLabel ?? "API Key", text: draft,
                                prompt: Text(saved ? "已保存，可直接查询" : "粘贴密钥").foregroundColor(muted))
                        .textFieldStyle(.roundedBorder).onSubmit { query() }
                    Button(button) { query() }.buttonStyle(.borderedProminent)
                        .disabled((draft.wrappedValue.isEmpty && !saved) || source.fetching)
                }.controlSize(.large)
                HStack(spacing: 6) {
                    Text(saved ? "已保存到 macOS 钥匙串 · 留空使用已保存密钥" : "将保存到 macOS 钥匙串")
                    if source.scope == "unknown" { Text("· 作用域未核实") }
                    if saved {
                        Spacer(minLength: 8)
                        Button("移除已保存的密钥") { tray.removeSecret(source.id) }
                            .buttonStyle(.link)
                    }
                }.font(.callout).foregroundStyle(muted)
            }
        }
    }
}

struct ReorderHandle: View {
    @ObservedObject var tray: Tray
    let target: String

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.subdued.opacity(0.75))
            .frame(width: 18, height: 22).contentShape(Rectangle())
            .onDrag {
                tray.draggingOverview = target
                return NSItemProvider(object: target as NSString)
            }
            .help("拖动调整顺序")
            .accessibilityLabel("调整顺序")
            .accessibilityHint("拖动，或使用上下文菜单上移、下移、置顶、置底")
    }
}

struct AccountRow: View {
    @ObservedObject var tray: Tray
    let profile: Profile
    let muted: Color
    let managing: Bool
    @State private var removing = false

    var body: some View {
        let id = profile.id
        let status = !profile.connected ? "login_failed" : profile.expired ? "session_expired" : "connected"
        let reply = tray.subscriptions[id] ?? Subscription(status: status)
        return VStack(alignment: .leading, spacing: managing ? 5 : 12) {
            HStack(spacing: 8) {
                if !managing { ReorderHandle(tray: tray, target: "profile:\(id)") }
                Text(profile.provider.name).font(.system(size: 15, weight: .semibold)).fixedSize()
                Text(profile.name).font(.callout).foregroundStyle(muted)
                    .lineLimit(1).truncationMode(.middle).help(profile.name)
                Spacer(minLength: 0)
                if reply.busy {
                    ProgressView().controlSize(.small)
                } else {
                    if !profile.connected || profile.expired {
                        Button("重新登录") { tray.perform("login", profile) }.buttonStyle(.borderless).foregroundStyle(Color.jade)
                    } else if !managing, reply.status == "ok", let stamp = tray.lastQuery[id] {
                        Button { tray.perform("refresh", profile) } label: {
                            Text("\(stamp, style: .time) 更新").monospacedDigit().font(.callout)
                                .foregroundStyle(muted).fixedSize()
                        }.buttonStyle(.plain).help("刷新此账号").accessibilityHint("刷新此账号")
                    } else {
                        Button { tray.perform("refresh", profile) } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 24, height: 24).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(muted)
                            .help("刷新此账号").accessibilityLabel("刷新\(profile.name)")
                    }
                    if managing {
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
                            Button("移除账号…", role: .destructive) { removing = true }
                        } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("管理账号")
                    }
                }
            }
            if removing {
                HStack {
                    Text("移除此账号？").font(.callout)
                    Spacer()
                    Button("取消") { removing = false }
                    Button(profile.connected ? "退出并移除" : "确认移除", role: .destructive) {
                        removing = false
                        if profile.connected { tray.perform("logout", profile) }
                        else { tray.remove(id) }
                    }
                }
            } else if managing && ["ok", "connected"].contains(reply.status) {
                HStack(spacing: 6) {
                    Circle().fill(Color.jade).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(profile.automatic ? "已连接 · 每 5 分钟刷新" : "已连接 · 手动刷新")
                        .font(.callout).foregroundStyle(muted)
                }
            } else if let windows = reply.windows, reply.status == "ok" {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 12) {
                        ForEach(windows, id: \.title) { w in
                            let reset = w.reset.map(Date.init(timeIntervalSince1970:))
                            if let reset, reset <= context.date {
                                HStack {
                                    Text(w.title)
                                    Spacer()
                                    Text("已重置，请刷新").foregroundStyle(muted)
                                }
                            } else {
                                QuotaMeter(title: w.title, used: w.used, reset: reset.map(QuotaMeter.resetText) ?? "")
                            }
                        }
                    }
                }
            } else {
                Text(reply.message).font(.callout).foregroundStyle(muted)
            }
        }.padding(.vertical, managing ? 12 : 16)
    }
}

struct Accounts: View {
    private enum Choice: Hashable {
        case subscription(Profile.Provider)
        case source(String)
    }

    @ObservedObject var tray: Tray
    let muted: Color
    @State private var choice = Choice.subscription(.codex)
    @State private var name = ""
    @State private var automatic = true
    @State private var adding = false

    private var label: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasEntries: Bool { !tray.profiles.isEmpty || !tray.addedSources.isEmpty }

    private func finish() {
        name = ""
        choice = .subscription(.codex)
        tray.draftKeys.removeAll()
        adding = false
    }

    private func add(_ source: Snapshot.Source) {
        tray.addSource(source)
        finish()
        tray.pane = .overview
    }

    private var form: some View {
        let available = tray.catalog.filter { !tray.sourceIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("添加账号或来源").font(.title3.weight(.semibold))
                Spacer()
                if hasEntries { Button("取消") { finish() }.buttonStyle(.borderless) }
            }
            Picker("平台", selection: $choice) {
                Section("订阅登录") {
                    ForEach(Profile.Provider.allCases, id: \.self) {
                        Text($0.name).tag(Choice.subscription($0))
                    }
                }
                if !available.isEmpty {
                    Section("其他来源") {
                        ForEach(available) { Text($0.label).tag(Choice.source($0.id)) }
                    }
                }
            }.pickerStyle(.menu).controlSize(.large).onChange(of: choice) { _ in tray.draftKeys.removeAll() }

            switch choice {
            case .subscription(let provider):
                let duplicate = tray.profiles.contains { $0.provider == provider && $0.name == label }
                HStack {
                    Text("备注")
                    TextField("备注", text: $name, prompt: Text("账号名称，最多 24 个字").foregroundColor(muted))
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                        .onChange(of: name) { name = String($0.prefix(24)) }
                }
                if duplicate { Text("同平台已有此备注").font(.callout).foregroundStyle(Color.critical) }
                Toggle("每 5 分钟自动查询额度", isOn: $automatic).toggleStyle(.checkbox)
                Text("登录会打开浏览器。每个账号使用独立目录，终端中的账号保持不变。")
                    .foregroundStyle(muted).font(.callout).fixedSize(horizontal: false, vertical: true)
                Button("登录 \(provider.name)") {
                    let profile = Profile(provider: provider, name: label, automatic: automatic)
                    tray.profiles.append(profile)
                    finish()
                    tray.perform("login", profile)
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(label.isEmpty || label.count > 24 || duplicate)
            case .source(let id):
                if let source = available.first(where: { $0.id == id }) {
                    if source.secretLabel != nil || source.loginUrl != nil {
                        if let host = source.host { Text(host).font(.callout).foregroundStyle(muted) }
                        KeyQuery(tray: tray, source: source, muted: muted, button: "添加并查询") { add(source) }
                    } else {
                        Text("显示本机日志里的额度记录，无法区分登录账号。").foregroundStyle(muted).font(.callout)
                        Button("添加到概览") { add(source) }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
            }
        }.padding(.vertical, 16)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if adding || !hasEntries {
                form
            } else {
                HStack {
                    Text("已添加 \(tray.profiles.count + tray.addedSources.count) 项").foregroundStyle(muted)
                    Spacer()
                    Button { adding = true } label: { Label("添加账号或来源", systemImage: "plus") }
                        .buttonStyle(.borderless).foregroundStyle(Color.jade).fontWeight(.semibold)
                }.padding(.vertical, 12)
                ForEach(tray.profiles) { profile in
                    Divider()
                    AccountRow(tray: tray, profile: profile, muted: muted, managing: true)
                }
                ForEach(tray.addedSources) { source in
                    Divider()
                    HStack {
                        Text(source.label).font(.headline)
                        Spacer()
                        Button("移除") { tray.removeSource(source.id) }.buttonStyle(.borderless).foregroundStyle(muted).disabled(source.fetching)
                    }.padding(.vertical, 16)
                }
            }
        }
    }
}
