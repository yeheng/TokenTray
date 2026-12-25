import AppKit
import SwiftUI

@MainActor
final class Tray: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    enum Pane { case overview, usage, accounts }
    enum OverviewItem: Identifiable {
        case profile(Profile)
        case source(Snapshot.Source)
        var id: String {
            switch self {
            case .profile(let profile): return "profile:\(profile.id)"
            case .source(let source): return "source:\(source.id)"
            }
        }
    }
    @Published var pane = Pane.overview {
        didSet { draftKeys.removeAll() }
    }
    private let preferences: UserDefaults
    private let credentials: CredentialStore
    private let credentialQueue = DispatchQueue(label: "tokentray.credentials", qos: .utility)
    @Published private(set) var savedKeys: Set<String> = []
    @Published private(set) var savedSessions: Set<String> = []
    private var sessionCache: [String: String] = [:]
    private var credentialsLoaded = false
    private var loginWindows: [String: BrowserLogin] = [:]
    @Published var profiles: [Profile] {
        didSet {
            if let data = try? JSONEncoder().encode(profiles) {
                preferences.set(data, forKey: "profiles")
            }
        }
    }
    @Published var overviewOrder: [String] {
        didSet { preferences.set(overviewOrder, forKey: "overviewOrder") }
    }
    var draggingOverview: String?
    @Published var subscriptions: [String: Subscription] = [:] {
        didSet { setIcon() }
    }
    @Published private(set) var sourceIDs: [String] {
        didSet {
            preferences.set(sourceIDs, forKey: "overviewSources")
            setIcon()
        }
    }

    init(preferences: UserDefaults = .standard, credentials: CredentialStore = KeychainStore()) {
        self.preferences = preferences
        self.credentials = credentials
        profiles = Profile.load(from: preferences)
        overviewOrder = preferences.stringArray(forKey: "overviewOrder") ?? []
        sourceIDs = preferences.stringArray(forKey: "overviewSources") ?? []
        super.init()
    }

    var catalog: [Snapshot.Source] {
        snapshot?.accounts.flatMap(\.sources).filter {
            $0.secretLabel != nil || $0.loginUrl != nil || $0.id == "codex-rollout"
        } ?? []
    }
    private var resolvedOverviewOrder: [String] {
        let known = profiles.map { "profile:\($0.id)" } + sourceIDs.map { "source:\($0)" }
        let valid = Set(known)
        var seen = Set<String>()
        var order = overviewOrder.filter { valid.contains($0) && seen.insert($0).inserted }
        for key in known where seen.insert(key).inserted { order.append(key) }
        return order
    }
    var addedSources: [Snapshot.Source] {
        let sources = catalog
        return resolvedOverviewOrder.compactMap { key in
            guard key.hasPrefix("source:") else { return nil }
            let id = String(key.dropFirst("source:".count))
            return sourceIDs.contains(id) ? sources.first { $0.id == id } : nil
        }
    }
    var overviewItems: [OverviewItem] {
        let profiles = Dictionary(self.profiles.filter(\.connected).map { ("profile:\($0.id)", $0) },
                                 uniquingKeysWith: { first, _ in first })
        let sources = Dictionary(addedSources.map { ("source:\($0.id)", $0) },
                                 uniquingKeysWith: { first, _ in first })
        return resolvedOverviewOrder.compactMap { key in
            profiles[key].map(OverviewItem.profile) ?? sources[key].map(OverviewItem.source)
        }
    }
    var overviewProfiles: [Profile] {
        overviewItems.compactMap { item in
            if case .profile(let profile) = item { return profile }
            return nil
        }
    }
    var overviewEmpty: Bool { overviewProfiles.isEmpty && addedSources.isEmpty }

    private func setOverviewOrder(_ visible: [String]) {
        let shown = Set(visible)
        overviewOrder = visible + resolvedOverviewOrder.filter { !shown.contains($0) }
    }

    func moveOverview(_ id: String, to target: String) {
        var visible = overviewItems.map(\.id)
        guard let from = visible.firstIndex(of: id), let to = visible.firstIndex(of: target), from != to else { return }
        visible.remove(at: from)
        visible.insert(id, at: to)
        setOverviewOrder(visible)
    }

    func shiftOverview(_ id: String, by offset: Int) {
        var visible = overviewItems.map(\.id)
        guard let from = visible.firstIndex(of: id) else { return }
        let to = from + offset
        guard visible.indices.contains(to) else { return }
        visible.swapAt(from, to)
        setOverviewOrder(visible)
    }

    func addSource(_ source: Snapshot.Source) {
        guard !sourceIDs.contains(source.id), catalog.contains(where: { $0.id == source.id }) else { return }
        sourceIDs.append(source.id)
    }

    func removeSource(_ id: String) {
        draftKeys[id] = nil
        removeSecret(id)
        removeSession(id)
        sourceIDs.removeAll { $0 == id }
    }

    nonisolated private static func secretAccount(_ source: String) -> String { "secret:\(source)" }
    nonisolated private static func sessionAccount(_ source: String) -> String { "session:\(source)" }

    func submitKey(_ source: Snapshot.Source, draft: String, done: @escaping (Bool) -> Void) {
        let id = source.id
        guard draft.utf8.allSatisfy({ $0 != 0 }) else { return }
        draftKeys[id] = nil
        let credentials = self.credentials
        if draft.isEmpty {
            guard savedKeys.contains(id) else { return }
            credentialQueue.async {
                let key = credentials.read(Self.secretAccount(id))
                DispatchQueue.main.async {
                    guard let key else {
                        self.savedKeys.remove(id)
                        self.problem = "无法从钥匙串读取密钥，请重新输入"
                        done(false)
                        return
                    }
                    done(self.send("refresh_source", source: id, key: key))
                }
            }
            return
        }
        credentialQueue.async {
            let saved = credentials.write(Self.secretAccount(id), draft)
            DispatchQueue.main.async {
                if saved { self.savedKeys.insert(id) }
                let ok = self.send("refresh_source", source: id, key: draft)
                if ok && !saved { self.problem = "已查询，但无法保存密钥到 macOS 钥匙串" }
                done(ok)
            }
        }
    }

    func removeSecret(_ source: String) {
        savedKeys.remove(source)
        let credentials = self.credentials
        credentialQueue.async { credentials.delete(Self.secretAccount(source)) }
    }

    func removeSession(_ source: String) {
        savedSessions.remove(source)
        sessionCache[source] = nil
        _ = applySession(source: source, cookies: "[]")
        let credentials = self.credentials
        credentialQueue.async { credentials.delete(Self.sessionAccount(source)) }
    }

    func acceptSession(source: String, cookies: String) -> Bool {
        guard let count = applySession(source: source, cookies: cookies), count > 0 else { return false }
        let canonical = coreSession(source) ?? cookies
        sessionCache[source] = canonical
        savedSessions.insert(source)
        let credentials = self.credentials
        credentialQueue.async { _ = credentials.write(Self.sessionAccount(source), canonical) }
        send("refresh_source", source: source)
        return true
    }

    func login(_ source: Snapshot.Source, onSuccess: @escaping () -> Void) {
        guard loginWindows[source.id] == nil else { return }
        guard let flow = BrowserLogin(tray: self, source: source, onFinish: { [weak self] ok in
            self?.loginWindows[source.id] = nil
            if ok { onSuccess() }
        }) else {
            problem = "无法打开登录页面"
            return
        }
        loginWindows[source.id] = flow
        flow.open()
    }

    private func applySession(source: String, cookies: String) -> Int? {
        guard let engine else { return nil }
        struct Reply: Decodable { let error: String?; let count: Int? }
        guard let data = try? takeJSON(tm_session_set(engine, source, cookies)),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return reply.error == nil ? (reply.count ?? 0) : nil
    }

    private func coreSession(_ source: String) -> String? {
        guard let engine, let data = try? takeJSON(tm_session_json(engine, source)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func syncSessions(_ snapshot: Snapshot) {
        for source in snapshot.accounts.flatMap(\.sources) where source.loginUrl != nil {
            guard let json = coreSession(source.id), json != "[]", json != sessionCache[source.id] else {
                continue
            }
            sessionCache[source.id] = json
            savedSessions.insert(source.id)
            let credentials = self.credentials
            credentialQueue.async { _ = credentials.write(Self.sessionAccount(source.id), json) }
        }
    }

    func loadCredentials() {
        guard !credentialsLoaded, let snapshot else { return }
        credentialsLoaded = true
        let sources = snapshot.accounts.flatMap(\.sources)
        let keyIDs = Set(sources.filter { $0.secretLabel != nil }.map(\.id))
        let sessionIDs = Set(sources.filter { $0.loginUrl != nil }.map(\.id))
        let credentials = self.credentials
        credentialQueue.async {
            let keys = keyIDs.filter { credentials.read(Self.secretAccount($0)) != nil }
            let sessions = sessionIDs.compactMap { id in
                credentials.read(Self.sessionAccount(id)).map { (id, $0) }
            }
            DispatchQueue.main.async {
                self.savedKeys = keys
                for (id, cookies) in sessions {
                    if let count = self.applySession(source: id, cookies: cookies), count > 0 {
                        self.savedSessions.insert(id)
                        self.sessionCache[id] = self.coreSession(id) ?? cookies
                    } else {
                        let target = Self.sessionAccount(id)
                        self.credentialQueue.async { credentials.delete(target) }
                    }
                }
            }
        }
    }

    var lastQuery: [String: Date] = [:]
    @Published var localSource = ""
    @Published var hours = 1
    @Published var chart = UsageChart.Kind.bars
    @Published var snapshot: Snapshot?
    @Published var problem: String?
    @Published var draftKeys: [String: String] = [:]
    var engine: OpaquePointer?
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var expiry: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 菜单栏应用没有默认编辑菜单，快捷键通过响应链交给当前输入框。
        let menu = NSMenu()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.toolTip = "TokenTray"
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = false
        let host = NSHostingController(rootView: Panel(tray: self))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        setIcon()
        guard let ptr = tm_engine_new() else { problem = "无法启动核心"; return }
        engine = ptr
        tm_subscribe(ptr, {
            DispatchQueue.main.async { (NSApp.delegate as? Tray)?.reload() }
        })
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.didWakeNotification, object: nil)
        Timer.scheduledTimer(timeInterval: 30, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        refresh()
        loadCredentials()
    }

    func applicationWillTerminate(_ notification: Notification) {
        let ptr = engine
        engine = nil
        tm_engine_free(ptr)
    }

    func popoverDidClose(_ notification: Notification) {
        draftKeys.removeAll()
    }

    @objc private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item.button {
            reload()
            NSApp.activate(ignoringOtherApps: true)
            let bottom: NSRectEdge = button.isFlipped ? .maxY : .minY
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: bottom)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func setIcon() {
        guard let item else { return }
        if let profile = overviewProfiles.first {
            let window = subscriptions[profile.id]?.windows?.first
            let current = window.flatMap { w in
                (w.reset ?? .infinity) > Date().timeIntervalSince1970 ? w : nil
            }
            let icon = current.map { $0.used >= 90 ? "exclamationmark.circle.fill" :
                $0.used >= 70 ? "circle.lefthalf.filled" : "circle" } ?? "circle.dashed"
            let summary = "\(profile.provider.name) · \(profile.name)" + (current.map {
                " · \($0.title)剩余 \(QuotaMeter.remainingText($0.used))"
            } ?? "")
            item.button?.toolTip = summary
            item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: summary)
            return
        }
        let first = addedSources.compactMap { source in
            self.snapshot?.dashboard.widgets.first { $0.source == source.id }
        }.first
        let icon: String
        switch (first?.state, first?.severity) {
        case ("ok", "warn"): icon = "circle.lefthalf.filled"
        case ("ok", "critical"), ("ok", "exhausted"): icon = "exclamationmark.circle.fill"
        case ("ok", _): icon = "circle"
        default: icon = "circle.dashed"
        }
        item.button?.toolTip = first?.a11ySummary ?? "TokenTray"
        item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: first?.a11ySummary ?? "TokenTray")
    }

    func reload() {
        guard let engine else { return }
        expiry?.invalidate()
        do {
            let view = try Snapshot.decode(takeJSON(tm_snapshot_json(engine)))
            snapshot = view
            problem = nil
            syncSessions(view)
            let resets = view.accounts.flatMap(\.sources).flatMap(\.balances).compactMap(\.resetsAt)
            if let next = resets.filter({ $0 > view.generatedAt }).min() {
                expiry = Timer.scheduledTimer(timeInterval: Double(next - view.generatedAt) / 1000,
                    target: self, selector: #selector(clockTick), userInfo: nil, repeats: false)
            }
        } catch {
            snapshot = nil
            problem = error.localizedDescription
        }
        setIcon()
    }

    @objc private func clockTick() { reload() }
    @objc func refresh() {
        send("refresh_local")
        updateSubscriptions()
    }

    @discardableResult
    func send(_ command: String, source: String? = nil, key: String? = nil) -> Bool {
        guard let engine else { return false }
        do {
            struct Command: Encodable {
                let schema_version = Snapshot.version
                let command: String
                let source: String?
            }
            let data = try JSONEncoder().encode(Command(command: command, source: source))
            let json = String(decoding: data, as: UTF8.self)
            let reply = try takeJSON(tm_command_json(engine, json, key))
            struct Response: Decodable { let error: String?; let expected, received: Int? }
            let result = try JSONDecoder().decode(Response.self, from: reply)
            if result.error == "version_mismatch" {
                throw Snapshot.Failure.command("命令版本不匹配，收到 v\(result.received ?? 0)，需要 v\(result.expected ?? 0)")
            }
            if result.error != nil { throw Snapshot.Failure.command("请求无效，请检查输入") }
            reload()
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}

if CommandLine.arguments.dropFirst() == ["--check-codex"] || CommandLine.arguments.dropFirst() == ["--check-local"] {
    enum Check { static let completed = DispatchSemaphore(value: 0) }
    guard let engine = tm_engine_new() else { fatalError("engine creation failed") }
    defer { tm_engine_free(engine) }
    tm_subscribe(engine, { Check.completed.signal() })
    let local = CommandLine.arguments.last == "--check-local"
    let name = local ? "refresh_local" : "refresh_codex"
    let command = #"{"schema_version":\#(Snapshot.version),"command":"\#(name)"}"#
    let reply = try takeJSON(tm_command_json(engine, command, nil))
    guard try JSONDecoder().decode([String:String].self, from: reply)["status"] == "started",
          Check.completed.wait(timeout: .now() + 120) == .success else {
        throw Snapshot.Failure.command("未收到刷新通知")
    }
    let view = try Snapshot.decode(takeJSON(tm_snapshot_json(engine)))
    guard local || view.dashboard.widgets.contains(where: { $0.source == "codex-rollout" && $0.state != "no_data" }) else {
        throw Snapshot.Failure.command("未找到有效的本机 Codex 额度窗口")
    }
    let agents = view.dashboard.agents
    let sources = local ? agents : agents.filter { $0.source == "codex-rollout" }
    guard !sources.isEmpty else { throw Snapshot.Failure.invalidReference }
    for source in sources {
        guard source.error == nil, source.allWindows.map(\.hours).sorted() == Snapshot.Window.durations else {
            throw Snapshot.Failure.command("无法读取 \(source.source) 用量")
        }
    }
    print("Local refresh, callback, Token windows and Swift snapshot passed")
} else if (3...4).contains(CommandLine.arguments.count) && CommandLine.arguments[1] == "--check" {
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let sample = try Snapshot.decode(data)
    if CommandLine.arguments.count == 4 {
        let usageFile = URL(fileURLWithPath: CommandLine.arguments[3])
        var fixture = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var dashboard = fixture["dashboard"] as! [String: Any]
        dashboard["token_usage"] = try JSONSerialization.jsonObject(with: Data(contentsOf: usageFile))
        fixture["dashboard"] = dashboard
        let combined = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
        let sources = combined.dashboard.tokenUsage!.all
        precondition(sources.map(\.source) == ["codex-rollout", "claude-code", "grok-build"])
        precondition(sources[0].allWindows.map(\.hours) == Snapshot.Window.durations)
        precondition(sources[0].allWindows.map(\.minutesPerBucket) == [5, 15, 30, 60, 1440, 1440])
        precondition(sources[1].windows[0].cacheWrite == 2300)
        precondition(sources[0].windows[0].models?.first?.name == "gpt-6.3-astra")
        precondition(sources[0].windows[1].partial == true)
        precondition(sources[2].windows[0].estimatedUsd == nil)
        var next = dashboard["token_usage"] as! [String: Any]
        next["source"] = "fixture-agent"
        next["label"] = "Fixture Agent"
        next["other_sources"] = nil
        next["windows"] = (next["windows"] as! [Any]) + (next.removeValue(forKey: "extended_windows") as! [Any])
        dashboard["agent_usage"] = [next]
        fixture["dashboard"] = dashboard
        let generic = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
        precondition(generic.dashboard.agents.map(\.name) == ["Fixture Agent"])
        dashboard["agent_usage"] = [next, next]
        fixture["dashboard"] = dashboard
        do {
            _ = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
            fatalError("accepted duplicate agent identifiers")
        } catch Snapshot.Failure.invalidReference {}
        let invalid = Profile(id: "../", provider: .codex, name: "Test")
        precondition(Subscription.run(invalid, "refresh").status == "invalid_command")
    }
    precondition(sample.dashboard.widgets.count == 3)
    precondition([0, 38.5, 92, 100, 102].map(QuotaMeter.remaining) == [100, 61.5, 8, 0, 0])
    var duplicate = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    var accounts = duplicate["accounts"] as! [[String: Any]]
    accounts.append(["id": "other", "sources": accounts[0]["sources"]!])
    duplicate["accounts"] = accounts
    do {
        _ = try Snapshot.decode(JSONSerialization.data(withJSONObject: duplicate))
        fatalError("accepted ambiguous source identifiers")
    } catch Snapshot.Failure.invalidReference {}
    precondition(QuotaMeter.remainingText(99.99) == "<0.1%" && QuotaMeter.remainingText(103) == "0%")
    let windows = sample.accounts[0].sources[0].balances
    precondition(windows.map { $0.measure?.pct } == [78, 41])
    precondition(sample.accounts[1].sources[0].balances[0].measure?.pct == nil)
    do {
        _ = try Snapshot.decode(Data(#"{"schema_version":2}"#.utf8))
        fatalError("accepted an incompatible snapshot")
    } catch Snapshot.Failure.mismatch(2) {}
    guard let engine = tm_engine_new() else { fatalError("engine creation failed") }
    let initial = try Snapshot.decode(takeJSON(tm_snapshot_json(engine)))
    precondition(initial.accounts.prefix(2).map(\.id) == ["codex-local", "openrouter"] && initial.dashboard.widgets.isEmpty)
    let keyed = initial.accounts.flatMap(\.sources).filter { $0.secretLabel != nil }
    precondition(keyed.first?.secretLabel == "Billing 只读密钥")
    precondition(keyed.contains { $0.id == "deepseek" && $0.secretLabel == "API Key" })
    guard let cookie = HTTPCookie(properties: [
        .name: "WorkosCursorSessionToken", .value: "test-only", .domain: "cursor.com",
        .path: "/", .secure: "TRUE"
    ]), let encoded = BrowserLogin.encode([cookie]) else {
        fatalError("cookie encoding failed")
    }
    let cookieReply = try takeJSON(tm_session_set(engine, "cursor", encoded))
    let cookieReplyText = String(decoding: cookieReply, as: UTF8.self)
    precondition(cookieReplyText.contains("\"status\":\"ok\"") && cookieReplyText.contains("\"count\":1"),
                 "unexpected reply: \(cookieReplyText)")
    let cookieJar = try takeJSON(tm_session_json(engine, "cursor"))
    precondition(String(decoding: cookieJar, as: UTF8.self).contains("WorkosCursorSessionToken"))
    MainActor.assumeIsolated {
        let suite = "TokenTray.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryStore()
        let tray = Tray(preferences: defaults, credentials: store)
        tray.snapshot = initial
        tray.profiles = [Profile(provider: .claude, name: "未完成")]
        precondition(tray.overviewEmpty)
        tray.profiles += [Profile(provider: .codex, name: "工作", connected: true),
                          Profile(provider: .codex, name: "个人", connected: true, expired: true)]
        precondition(tray.overviewProfiles.map(\.name) == ["工作", "个人"] && tray.addedSources.isEmpty)
        tray.addSource(keyed[0])
        tray.addSource(keyed[0])
        precondition(tray.addedSources.map(\.id) == ["credits"])
        tray.draftKeys["credits"] = "test"
        tray.pane = .accounts
        precondition(tray.draftKeys.isEmpty)
        tray.addSource(initial.accounts[0].sources[0])
        let restored = Tray(preferences: defaults, credentials: store)
        restored.snapshot = initial
        precondition(restored.overviewProfiles.count == 2)
        precondition(restored.addedSources.map(\.id) == ["credits", "codex-rollout"])
        let work = restored.overviewProfiles[0].id, personal = restored.overviewProfiles[1].id
        precondition(restored.overviewItems.map(\.id) ==
            ["profile:\(work)", "profile:\(personal)", "source:credits", "source:codex-rollout"])
        restored.moveOverview("source:codex-rollout", to: "profile:\(work)")
        precondition(restored.overviewItems.map(\.id) ==
            ["source:codex-rollout", "profile:\(work)", "profile:\(personal)", "source:credits"])
        restored.shiftOverview("source:credits", by: -1)
        precondition(restored.overviewItems.map(\.id) ==
            ["source:codex-rollout", "profile:\(work)", "source:credits", "profile:\(personal)"])
        let ordered = Tray(preferences: defaults, credentials: store)
        ordered.snapshot = initial
        precondition(ordered.overviewItems.map(\.id) == restored.overviewItems.map(\.id))
        precondition(ordered.overviewProfiles.map(\.id) == [work, personal])
        restored.draftKeys["credits"] = "test"
        for id in restored.sourceIDs { restored.removeSource(id) }
        for profile in restored.profiles { restored.remove(profile.id) }
        precondition(restored.draftKeys.isEmpty && restored.overviewEmpty)
        let removed = Tray(preferences: defaults, credentials: store)
        precondition(removed.sourceIDs.isEmpty && removed.profiles.isEmpty)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        precondition(store.write("secret:siliconflow", "test-only"))
        precondition(store.write("session:cursor", "[{\"name\":\"WorkosCursorSessionToken\",\"value\":\"test-only\",\"domain\":\"cursor.com\",\"path\":\"/\",\"expires_at\":\(now + 3_600_000)}]"))
        let persisted = Tray(preferences: defaults, credentials: store)
        persisted.engine = engine
        persisted.snapshot = initial
        persisted.loadCredentials()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        precondition(persisted.addedSources.isEmpty && persisted.savedKeys.contains("siliconflow"))
        precondition(persisted.savedSessions.contains("cursor"))
        let restoredJar = String(decoding: try! takeJSON(tm_session_json(engine, "cursor")), as: UTF8.self)
        precondition(restoredJar.contains("WorkosCursorSessionToken"))
        persisted.removeSecret("siliconflow")
        persisted.removeSession("cursor")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        precondition(store.read("secret:siliconflow") == nil && store.read("session:cursor") == nil)
        let clearedJar = String(decoding: try! takeJSON(tm_session_json(engine, "cursor")), as: UTF8.self)
        precondition(clearedJar == "[]")
    }
    tm_engine_free(engine)
    print("Swift fixture, overview selection, version rejection and Rust ABI passed")
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = Tray()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
