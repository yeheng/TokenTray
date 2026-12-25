import AppKit
import SwiftUI

@MainActor
final class Tray: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    @Published var showingUsage = false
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
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.toolTip = "TokenTray"
        popover.delegate = self
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: Panel(tray: self))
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
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func setIcon() {
        let first = snapshot?.dashboard.widgets.first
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
    @objc func refresh() { send("refresh_codex") }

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

if CommandLine.arguments.dropFirst() == ["--check-codex"] {
    enum Check { static let completed = DispatchSemaphore(value: 0) }
    guard let engine = tm_engine_new() else { fatalError("engine creation failed") }
    defer { tm_engine_free(engine) }
    tm_subscribe(engine, { Check.completed.signal() })
    let command = #"{"schema_version":\#(Snapshot.version),"command":"refresh_codex"}"#
    let reply = try takeJSON(tm_command_json(engine, command, nil))
    guard try JSONDecoder().decode([String:String].self, from: reply)["status"] == "started",
          Check.completed.wait(timeout: .now() + 10) == .success else {
        throw Snapshot.Failure.command("未收到刷新通知")
    }
    let view = try Snapshot.decode(takeJSON(tm_snapshot_json(engine)))
    guard view.dashboard.widgets.contains(where: { $0.source == "codex-rollout" && $0.state != "no_data" }) else {
        throw Snapshot.Failure.command("未找到有效的本机 Codex 额度窗口")
    }
    guard let usage = view.dashboard.tokenUsage, usage.windows.count == 2 else {
        throw Snapshot.Failure.command("无法读取 Token 用量")
    }
    for period in usage.windows {
        precondition(period.total == period.buckets.reduce(0, +))
        precondition(period.total == period.uncached + period.cached + period.output)
    }
    print("Codex refresh, callback, Token windows and Swift snapshot passed")
} else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--check" {
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let sample = try Snapshot.decode(data)
    precondition(sample.dashboard.widgets.count == 3)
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
    tm_engine_free(engine)
    print("Swift fixture, version rejection and Rust ABI passed")
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = Tray()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
