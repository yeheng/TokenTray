import AppKit
import SwiftUI

@MainActor
final class Tray: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    enum Pane { case overview, usage, accounts }
    @Published var pane = Pane.overview {
        didSet { draftKeys.removeAll() }
    }
    private let preferences: UserDefaults
    @Published var profiles: [Profile] {
        didSet {
            if let data = try? JSONEncoder().encode(profiles) {
                preferences.set(data, forKey: "profiles")
            }
        }
    }
    @Published var subscriptions: [String: Subscription] = [:] {
        didSet { setIcon() }
    }
    @Published private(set) var sourceIDs: [String] {
        didSet {
            preferences.set(sourceIDs, forKey: "overviewSources")
            setIcon()
        }
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        profiles = Profile.load(from: preferences)
        sourceIDs = preferences.stringArray(forKey: "overviewSources") ?? []
        super.init()
    }

    var overviewProfiles: [Profile] { profiles.filter(\.connected) }
    var catalog: [Snapshot.Source] {
        snapshot?.accounts.flatMap(\.sources).filter { $0.secretLabel != nil || $0.id == "codex-rollout" } ?? []
    }
    var addedSources: [Snapshot.Source] {
        let sources = catalog
        return sourceIDs.compactMap { id in sources.first { $0.id == id } }
    }
    var overviewEmpty: Bool { overviewProfiles.isEmpty && addedSources.isEmpty }

    func addSource(_ source: Snapshot.Source) {
        guard !sourceIDs.contains(source.id), catalog.contains(where: { $0.id == source.id }) else { return }
        sourceIDs.append(source.id)
    }

    func removeSource(_ id: String) {
        draftKeys[id] = nil
        sourceIDs.removeAll { $0 == id }
    }

    var lastQuery: [String: Date] = [:]
    @Published var localSource = ""
    @Published var hours = 1
    @Published var chart = UsageChart.Kind.bars
    @Published var snapshot: Snapshot?
    @Published var problem: String?
    @Published var draftKeys: [String: String] = [:]
    private var engine: OpaquePointer?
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
        let first = snapshot?.dashboard.widgets.first { sourceIDs.contains($0.source) }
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

    func send(_ command: String, source: String? = nil, key: String? = nil) {
        guard let engine else { return }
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
        } catch {
            problem = error.localizedDescription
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
    MainActor.assumeIsolated {
        let suite = "TokenTray.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tray = Tray(preferences: defaults)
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
        let restored = Tray(preferences: defaults)
        restored.snapshot = initial
        precondition(restored.overviewProfiles.count == 2)
        precondition(restored.addedSources.map(\.id) == ["credits", "codex-rollout"])
        restored.draftKeys["credits"] = "test"
        for id in restored.sourceIDs { restored.removeSource(id) }
        for profile in restored.profiles { restored.remove(profile.id) }
        precondition(restored.draftKeys.isEmpty && restored.overviewEmpty)
        let removed = Tray(preferences: defaults)
        precondition(removed.sourceIDs.isEmpty && removed.profiles.isEmpty)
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
