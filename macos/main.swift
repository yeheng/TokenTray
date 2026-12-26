import AppKit
import SwiftUI
import UserNotifications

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
    struct MenuPin: Codable, Hashable {
        let item: String
        let window: String
    }
    @Published var pin: MenuPin? {
        didSet {
            preferences.set(pin.flatMap { try? JSONEncoder().encode($0) }, forKey: "menuPin")
            setIcon()
        }
    }
    @Published var detailID: String?
    @Published var alerts: QuotaAlerts {
        didSet {
            if alerts.threshold == .off {
                preferences.removeObject(forKey: "quotaAlerts")
            } else if let data = try? JSONEncoder().encode(alerts) {
                preferences.set(data, forKey: "quotaAlerts")
            }
        }
    }
    @Published var requestingAlerts = false
    @Published var alertProblem: String?
    func clearOverviewSelection(_ id: String) {
        forgetAlerts(for: id)
        if pin?.item == id { pin = nil }
        if detailID == id { detailID = nil }
    }
    @Published var pane = Pane.overview {
        didSet {
            draftKeys.removeAll()
            detailID = nil
            if pane == .usage && oldValue != .usage { reload(opening: true) }
        }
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
            setIcon()
        }
    }
    @Published var overviewOrder: [String] {
        didSet { preferences.set(overviewOrder, forKey: "overviewOrder"); setIcon() }
    }
    var draggingOverview: String?
    @Published var subscriptions: [String: Subscription] = [:] {
        didSet { setIcon(); scheduleExpiry(); scheduleRefreshTimer() }
    }
    @Published private(set) var sourceIDs: [String] {
        didSet {
            preferences.set(sourceIDs, forKey: "overviewSources")
            setIcon()
            scheduleExpiry()
            scheduleRefreshTimer()
        }
    }
    static let refreshIntervals: [Double] = [10, 30, 60, 300, 0]
    static func refreshLabel(_ seconds: Double) -> String {
        if seconds <= 0 { return "关闭" }
        if seconds < 60 { return "\(Int(seconds.rounded())) 秒" }
        let minutes = seconds / 60
        return minutes == minutes.rounded() ? "\(Int(minutes)) 分钟" : "\(Int(seconds.rounded())) 秒"
    }
    @Published var refreshInterval: Double {
        didSet {
            preferences.set(refreshInterval, forKey: "refreshInterval")
            nextLocal = Date().addingTimeInterval(refreshInterval)
            scheduleRefreshTimer()
        }
    }

    init(preferences: UserDefaults = .standard, credentials: CredentialStore = KeychainStore()) {
        self.preferences = preferences
        self.credentials = credentials
        alerts = preferences.data(forKey: "quotaAlerts").flatMap {
            try? JSONDecoder().decode(QuotaAlerts.self, from: $0)
        } ?? QuotaAlerts()
        pin = preferences.data(forKey: "menuPin").flatMap { try? JSONDecoder().decode(MenuPin.self, from: $0) }
        profiles = Profile.load(from: preferences)
        overviewOrder = preferences.stringArray(forKey: "overviewOrder") ?? []
        sourceIDs = preferences.stringArray(forKey: "overviewSources") ?? []
        if let stored = preferences.object(forKey: "refreshInterval") as? NSNumber {
            let value = stored.doubleValue
            refreshInterval = value.isFinite && value >= 1 ? value : 0
        } else {
            refreshInterval = 30
        }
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
        checkAlerts()
    }

    func removeSource(_ id: String) {
        clearOverviewSelection("source:\(id)")
        loginWindows[id]?.cancel()
        sourceIDs.removeAll { $0 == id }
        if catalog.first(where: { $0.id == id })?.loginUrl != nil {
            removeSession(id)
        } else if id != "codex-rollout" {
            removeSecret(id)
        }
    }

    nonisolated private static func secretAccount(_ source: String) -> String { "secret:\(source)" }
    nonisolated private static func sessionAccount(_ source: String) -> String { "session:\(source)" }

    func needsCredential(_ source: Snapshot.Source) -> Bool {
        source.needsAuthorization || preferences.bool(forKey: "needsCredential:\(source.id)")
    }

    func submitKey(_ source: Snapshot.Source, draft: String, automatic: Bool = false,
                   done: @escaping (Bool) -> Void) {
        let id = source.id
        guard !source.fetching, !pendingKeys.contains(id) else { return }
        if draft.isEmpty && (needsCredential(source) ||
            history[id]?.due(at: Date(), cadence: source.cadence, force: true) == false) { return }
        guard draft.isEmpty ? savedKeys.contains(id) :
                draft.utf8.count <= 4096 && draft.utf8.allSatisfy({ (33...126).contains($0) }) else {
            problem = "密钥格式无效，请检查空格或换行"
            return
        }
        draftKeys[id] = nil
        pendingKeys.insert(id)
        let token = revision[id, default: 0]
        let credentials = self.credentials
        credentialQueue.async {
            let account = Self.secretAccount(id)
            let key = draft.isEmpty ? credentials.read(account) : draft
            let saved = draft.isEmpty || credentials.write(account, draft)
            DispatchQueue.main.async {
                guard self.revision[id, default: 0] == token else { return }
                self.pendingKeys.remove(id)
                guard !automatic || self.refreshInterval > 0 else { return }
                guard let key else {
                    self.savedKeys.remove(id)
                    self.credentialProblem = "无法从钥匙串读取密钥，请重新输入"
                    done(false)
                    return
                }
                if saved {
                    self.savedKeys.insert(id)
                    if !draft.isEmpty {
                        self.preferences.removeObject(forKey: "needsCredential:\(id)")
                        self.credentialProblem = nil
                    }
                } else {
                    self.preferences.set(true, forKey: "needsCredential:\(id)")
                    self.savedKeys.remove(id)
                    self.credentialProblem = "无法保存密钥，本次仅查询，不会自动刷新"
                }
                if !draft.isEmpty {
                    self.history[id] = nil
                    self.forgetAlerts(for: "source:\(id)")
                }
                done(self.send("refresh_source", source: id, key: key))
            }
        }
    }

    private func deleteCredential(_ account: String) {
        let credentials = self.credentials
        credentialQueue.async {
            if !credentials.delete(account) {
                DispatchQueue.main.async {
                    self.credentialProblem = "钥匙串删除失败，请在“钥匙串访问”中检查 TokenTray 凭据"
                }
            }
        }
    }

    private func resetSource(_ id: String) {
        forgetAlerts(for: "source:\(id)")
        preferences.set(true, forKey: "needsCredential:\(id)")
        revision[id, default: 0] += 1
        draftKeys[id] = nil
        pendingKeys.remove(id)
        history[id] = nil
        send("reset_source", source: id)
    }

    func removeSecret(_ source: String) {
        savedKeys.remove(source)
        resetSource(source)
        deleteCredential(Self.secretAccount(source))
    }

    func removeSession(_ source: String) {
        savedSessions.remove(source)
        sessionCache[source] = nil
        resetSource(source)
        deleteCredential(Self.sessionAccount(source))
    }

    private func ready(_ source: Snapshot.Source) -> Bool {
        let id = source.id
        guard !source.fetching, !needsCredential(source), !pendingKeys.contains(id),
              loginWindows[id] == nil, sourceIDs.contains(id) else { return false }
        return source.loginUrl != nil ? savedSessions.contains(id) : savedKeys.contains(id)
    }

    func canRefresh(_ source: Snapshot.Source, force: Bool) -> Bool {
        guard ready(source), force || refreshInterval > 0 else { return false }
        return history[source.id, default: RefreshHistory()]
            .due(at: Date(), cadence: max(refreshInterval, source.cadence), force: force)
    }

    var hasSavedSources: Bool { addedSources.contains { canRefresh($0, force: true) } }

    func refreshSavedSource(_ source: Snapshot.Source, force: Bool = true) {
        guard canRefresh(source, force: force) else { return }
        if source.loginUrl != nil {
            send("refresh_source", source: source.id)
        } else {
            submitKey(source, draft: "", automatic: !force) { _ in }
        }
    }

    func refreshSavedSources(force: Bool = false) {
        for source in addedSources { refreshSavedSource(source, force: force) }
    }

    private func saveSession(_ id: String, _ json: String) {
        sessionCache[id] = json
        savedSessions.remove(id)
        let token = revision[id, default: 0]
        let credentials = self.credentials
        credentialQueue.async {
            let saved = credentials.write(Self.sessionAccount(id), json)
            DispatchQueue.main.async {
                guard self.sessionCache[id] == json, self.revision[id, default: 0] == token else { return }
                if saved {
                    self.savedSessions.insert(id)
                    if self.catalog.first(where: { $0.id == id })?.needsAuthorization == false {
                        self.preferences.removeObject(forKey: "needsCredential:\(id)")
                    }
                    self.credentialProblem = nil
                } else {
                    self.preferences.set(true, forKey: "needsCredential:\(id)")
                    self.credentialProblem = "无法保存登录会话，本次仅查询，不会自动刷新"
                }
            }
        }
    }

    func acceptSession(source: String, cookies: String) -> Bool {
        guard let count = applySession(source: source, cookies: cookies), count > 0,
              let canonical = coreSession(source) else { return false }
        history[source] = nil
        forgetAlerts(for: "source:\(source)")
        saveSession(source, canonical)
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
            let id = source.id
            guard let json = coreSession(id), json != sessionCache[id] else { continue }
            if json != "[]" {
                saveSession(id, json)
            } else if sessionCache.removeValue(forKey: id) != nil {
                preferences.set(true, forKey: "needsCredential:\(id)")
                savedSessions.remove(id)
                deleteCredential(Self.sessionAccount(id))
            }
        }
    }

    func loadCredentials() {
        guard !credentialsLoaded, let snapshot else { return }
        credentialsLoaded = true
        let sources = snapshot.accounts.flatMap(\.sources).filter { !needsCredential($0) }
        let keyIDs = Set(sources.filter { $0.secretLabel != nil }.map(\.id))
        let sessionIDs = Set(sources.filter { $0.loginUrl != nil }.map(\.id))
        let tokens = revision
        let credentials = self.credentials
        credentialQueue.async {
            let keys = keyIDs.filter { credentials.read(Self.secretAccount($0)) != nil }
            let sessions = sessionIDs.compactMap { id in
                credentials.read(Self.sessionAccount(id)).map { (id, $0) }
            }
            DispatchQueue.main.async {
                self.savedKeys.formUnion(keys.filter { self.revision[$0] == tokens[$0] })
                for (id, cookies) in sessions where self.revision[id] == tokens[id] && self.sessionCache[id] == nil {
                    if let count = self.applySession(source: id, cookies: cookies), count > 0 {
                        self.savedSessions.insert(id)
                        self.sessionCache[id] = self.coreSession(id)
                    } else {
                        self.deleteCredential(Self.sessionAccount(id))
                    }
                }
                self.refreshSavedSources()
            }
        }
    }

    var history: [String: RefreshHistory] = [:]
    private var revision: [String: Int] = [:]
    @Published private(set) var pendingKeys: Set<String> = []
    @Published var credentialProblem: String?
    @Published var localSource = ""
    @Published var usagePeriod = "1"
    @Published var chart = UsageChart.Kind.bars
    @Published var snapshot: Snapshot?
    @Published var problem: String?
    @Published var draftKeys: [String: String] = [:]
    var engine: OpaquePointer?
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var expiry: Timer?
    private var refreshTimer: Timer?
    private var nextLocal = Date.distantPast
    private var hasLaunched = false

    private func scheduleRefreshTimer() {
        guard hasLaunched else { return }
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard refreshInterval > 0 else { return }
        var next = nextLocal
        let now = Date()
        for source in addedSources where ready(source) {
            if let entry = history[source.id] {
                let due = entry.next(cadence: max(refreshInterval, source.cadence))
                next = min(next, due)
            }
        }
        for profile in profiles where profile.automatic && profile.connected && !profile.expired {
            if subscriptions[profile.id]?.busy != true, let due = history[profile.id]?.next(cadence: 300) {
                next = min(next, due)
            }
        }
        let timer = Timer(fireAt: max(now, next), interval: 0, target: self, selector: #selector(scheduledRefresh),
                          userInfo: nil, repeats: false)
        timer.tolerance = min(1, refreshInterval * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        verifyAlertPermission()
        ProcessInfo.processInfo.disableAutomaticTermination("menu bar app stays resident")
        ProcessInfo.processInfo.disableSuddenTermination()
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
        hasLaunched = true
        refresh()
        loadCredentials()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        expiry?.invalidate()
        let ptr = engine
        engine = nil
        tm_engine_free(ptr)
    }

    func popoverDidClose(_ notification: Notification) {
        detailID = nil
        draftKeys.removeAll()
    }

    @objc private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item.button {
            verifyAlertPermission()
            reload(opening: true)
            NSApp.activate(ignoringOtherApps: true)
            let bottom: NSRectEdge = button.isFlipped ? .maxY : .minY
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: bottom)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func showAlertTarget(_ target: String) {
        guard hasLaunched else { return }
        pane = .overview
        if !popover.isShown { toggle() }
        if overviewItems.contains(where: { $0.id == target }) { detailID = target }
    }

    func checkAlerts() {
        guard hasLaunched, alerts.threshold != .off else { return }
        for request in alertRequests(at: Date()) {
            UNUserNotificationCenter.current().add(request) { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async {
                    guard let self, self.alerts.threshold != .off else { return }
                    self.alertProblem = "额度提醒发送失败，请检查系统通知设置"
                    self.verifyAlertPermission()
                }
            }
        }
    }

    func menuStatus(at now: Date) -> (symbol: String, summary: String) {
        let selected: OverviewItem?
        if let pin {
            selected = overviewItems.first { $0.id == pin.item }
        } else if let profile = overviewProfiles.first {
            selected = .profile(profile)
        } else {
            selected = addedSources.first { source in
                snapshot?.dashboard.widgets.contains { $0.source == source.id } == true
            }.map(OverviewItem.source)
        }
        switch selected {
        case .profile(let profile):
            let label = "\(profile.provider.name) · \(profile.name)"
            guard let reply = subscriptions[profile.id], reply.status == "ok",
                  let window = reply.windows?.first(where: { pin == nil || $0.id == pin?.window }) else {
                return ("circle.dashed", label + " · 暂无有效读数")
            }
            let title = label + " · " + window.title
            if let reset = window.reset, reset <= now.timeIntervalSince1970 {
                return ("circle.dashed", title + "已重置")
            }
            if reply.isStale(at: now) { return ("circle.dashed", title + "数据陈旧") }
            let symbol = window.used >= 90 ? "exclamationmark.circle.fill" :
                window.used >= 70 ? "circle.lefthalf.filled" : "circle"
            return (symbol, title + "剩余 " + QuotaMeter.remainingText(window.used))
        case .source(let source):
            guard let row = snapshot?.dashboard.widgets.first(where: {
                $0.source == source.id && (pin == nil || $0.balance == pin?.window)
            }), let balance = source.balances.first(where: { $0.id == row.balance }) else {
                return ("circle.dashed", source.label + " · 暂无有效读数")
            }
            let title = "\(source.label) · \(row.title)"
            let nowMs = now.timeIntervalSince1970 * 1000
            if let reset = balance.resetsAt, Double(reset) <= nowMs {
                return ("circle.dashed", title + "已重置")
            }
            if let stamp = balance.observedAt, let age = source.staleAfterMs, nowMs - Double(stamp) > Double(age) {
                return ("circle.dashed", title + "数据陈旧")
            }
            guard row.state == "ok" else {
                return ("circle.dashed", title + (row.state == "stale" ? "数据陈旧" : "暂无有效读数"))
            }
            let symbol: String
            switch row.severity {
            case "warn": symbol = "circle.lefthalf.filled"
            case "critical", "exhausted": symbol = "exclamationmark.circle.fill"
            default: symbol = "circle"
            }
            return (symbol, row.a11ySummary)
        case nil:
            return ("circle.dashed", pin == nil ? "TokenTray" : "关注的来源暂不可用")
        }
    }

    private func setIcon() {
        guard let item else { return }
        let status = menuStatus(at: Date())
        item.button?.toolTip = status.summary
        item.button?.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: status.summary)
    }

    func reload(opening: Bool = false) {
        guard let engine else { return }
        do {
            let usage = pane == .usage && (opening || popover.isShown)
            let view = try Snapshot.decode(takeJSON(usage ? tm_snapshot_json(engine) : tm_overview_json(engine)))
            for source in view.accounts.flatMap(\.sources) where !source.fetching && source.cadenceMs != nil {
                if let stamp = source.fetchedAt {
                    if source.needsAuthorization && !preferences.bool(forKey: "needsCredential:\(source.id)") {
                        preferences.set(true, forKey: "needsCredential:\(source.id)")
                    }
                    history[source.id, default: RefreshHistory()].record(source.health,
                        at: Date(timeIntervalSince1970: Double(stamp) / 1000),
                        cadence: source.cadence, retryAt: source.retryAt)
                }
            }
            snapshot = view
            problem = nil
            checkAlerts()
            syncSessions(view)
            scheduleExpiry()
            scheduleRefreshTimer()
        } catch {
            snapshot = nil
            problem = error.localizedDescription
        }
        setIcon()
    }

    private func scheduleExpiry() {
        expiry?.invalidate()
        guard hasLaunched, let snapshot else { return }
        var deadlines = subscriptions.values.compactMap(\.staleAt)
        if let midnight = Calendar.current.dateInterval(of: .day, for: Date())?.end {
            deadlines.append(midnight)
        }
        for reply in subscriptions.values {
            deadlines += (reply.windows ?? []).compactMap { $0.reset.map(Date.init(timeIntervalSince1970:)) }
        }
        deadlines += history.values.compactMap(\.retry)
        for source in addedSources {
            for balance in source.balances {
                if let reset = balance.resetsAt {
                    deadlines.append(Date(timeIntervalSince1970: Double(reset) / 1000))
                }
                if let stamp = balance.observedAt, let age = source.staleAfterMs {
                    deadlines.append(Date(timeIntervalSince1970: Double(stamp + age + 1) / 1000))
                }
            }
        }
        let generated = Date(timeIntervalSince1970: Double(snapshot.generatedAt) / 1000)
        if let next = deadlines.filter({ $0 > generated }).min() {
            expiry = Timer.scheduledTimer(timeInterval: max(0.01, next.timeIntervalSinceNow),
                target: self, selector: #selector(clockTick), userInfo: nil, repeats: false)
        }
    }

    @objc private func clockTick() { reload() }
    @objc func refresh() {
        nextLocal = .distantPast
        scheduledRefresh()
    }

    @objc private func scheduledRefresh() {
        guard refreshInterval > 0 else { reload(); return }
        if nextLocal <= Date() {
            nextLocal = Date().addingTimeInterval(refreshInterval)
            send("refresh_local")
        }
        updateSubscriptions()
        refreshSavedSources()
        scheduleRefreshTimer()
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
            struct Response: Decodable { let error, status: String?; let expected, received: Int? }
            let result = try JSONDecoder().decode(Response.self, from: reply)
            if result.error == "version_mismatch" {
                throw Snapshot.Failure.command("命令版本不匹配，收到 v\(result.received ?? 0)，需要 v\(result.expected ?? 0)")
            }
            if result.error != nil { throw Snapshot.Failure.command("请求无效，请检查输入") }
            reload()
            return result.status != "busy"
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
        guard source.error == nil, source.allWindows.compactMap(\.hours).sorted() == Snapshot.Window.durations,
              source.calendarWindows?.map(\.period) == [.today, .month] else {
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
        precondition(sources[0].allWindows.compactMap(\.hours) == Snapshot.Window.durations)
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
        var calendarAgent = next
        var period = (next["windows"] as! [[String: Any]])[0]
        period["hours"] = nil
        period["bucket_starts"] = [sample.generatedAt - 60_000]
        period["buckets"] = [period["total"]!]
        period["period"] = "today"
        let today = period
        period["period"] = "month"
        calendarAgent["calendar_windows"] = [today, period]
        dashboard["agent_usage"] = [calendarAgent]
        fixture["dashboard"] = dashboard
        let current = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
        let periods = current.dashboard.agents[0].periods
        precondition(periods.map(\.id) == ["1", "3", "7", "24", "168", "720", "today", "month"])
        precondition(periods[6].label == "今天" && periods[7].bucketLabel == "每天")
        period["bucket_starts"] = [sample.generatedAt, sample.generatedAt]
        calendarAgent["calendar_windows"] = [today, period]
        dashboard["agent_usage"] = [calendarAgent]
        fixture["dashboard"] = dashboard
        do {
            _ = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
            fatalError("accepted malformed calendar buckets")
        } catch Snapshot.Failure.invalidReference {}
        dashboard["agent_usage"] = [next]
        var repeated = dashboard
        let widgets = dashboard["widgets"] as! [Any]
        repeated["widgets"] = widgets + [widgets[0]]
        fixture["dashboard"] = repeated
        do {
            _ = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
            fatalError("accepted ambiguous menu targets")
        } catch Snapshot.Failure.invalidReference {}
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
    let credits = sample.accounts[1].sources[0]
    precondition(credits.balances[0].measure?.pct == nil && credits.balances[0].confidence == .derived)
    precondition(credits.console?.host == "openrouter.ai" && credits.adapterVersion == 1)
    precondition(credits.scopeLabel == "范围未核实" && windows[0].confidence == .reported)
    do {
        _ = try Snapshot.decode(Data(#"{"schema_version":2}"#.utf8))
        fatalError("accepted an incompatible snapshot")
    } catch Snapshot.Failure.mismatch(2) {}
    guard let engine = tm_engine_new() else { fatalError("engine creation failed") }
    let initial = try Snapshot.decode(takeJSON(tm_snapshot_json(engine)))
    let overview = try Snapshot.decode(takeJSON(tm_overview_json(engine)))
    precondition(overview.dashboard.agents.isEmpty && !initial.dashboard.agents.isEmpty)
    precondition(overview.accounts.flatMap(\.sources).map(\.id) == initial.accounts.flatMap(\.sources).map(\.id))
    precondition(initial.accounts.prefix(2).map(\.id) == ["codex-local", "openrouter"] && initial.dashboard.widgets.isEmpty)
    let keyed = initial.accounts.flatMap(\.sources).filter { $0.secretLabel != nil }
    precondition(keyed.first?.secretLabel == "Billing 只读密钥")
    precondition(keyed.contains { $0.id == "deepseek" && $0.secretLabel == "API Key" })
    guard let cookie = HTTPCookie(properties: [
        .name: "WorkosCursorSessionToken", .value: "test-only", .domain: "cursor.com",
        .path: "/", .secure: "TRUE"
    ]), let encoded = BrowserLogin.encode([cookie], domains: ["cursor.com"]) else {
        fatalError("cookie encoding failed")
    }
    let cookieReply = try takeJSON(tm_session_set(engine, "cursor", encoded))
    precondition(BrowserLogin.encode([cookie], domains: ["example.com"]) == nil)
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
        let start = Date(timeIntervalSince1970: 1_000)
        let window = Tray.MenuPin(item: "profile:test", window: "week")
        var rule = QuotaAlerts(.critical)
        func crossed(_ used: Double, _ second: Double, reset: Double? = 300) -> Bool {
            rule.crossed(window, used: used, observed: start + second,
                         reset: reset.map { start + $0 }, now: start + second)
        }
        precondition(!crossed(89.9, 0) && crossed(90, 1))
        precondition(!crossed(91, 1) && !crossed(70, 2) && !crossed(95, 3, reset: 301))
        precondition(!crossed(98, 301, reset: 301))
        precondition(!crossed(0, 302, reset: 600) && crossed(100, 303, reset: 600))
        rule = QuotaAlerts(.warning)
        precondition(!crossed(80, 0, reset: nil) && !crossed(69, 2, reset: nil))
        precondition(!crossed(75, 1, reset: nil) && crossed(70, 3, reset: nil))
        precondition(!crossed(75, 4, reset: nil))
        var history = RefreshHistory()
        history.record("ok", at: start, cadence: 90)
        precondition(!history.due(at: start + 89, cadence: 90, force: false))
        precondition(history.due(at: start + 90, cadence: 90, force: false))
        history.record("rate_limited", at: start + 90, cadence: 90, retryAt: 1_500_000)
        precondition(!history.due(at: start + 499, cadence: 90, force: true))
        precondition(history.due(at: start + 500, cadence: 90, force: false))
        history.record("rate_limited", at: start + 500, cadence: 90)
        precondition(!history.due(at: start + 800, cadence: 90, force: false))
        precondition(history.due(at: start + 900, cadence: 90, force: false))
        history.record("ok", at: start + 900, cadence: 90)
        precondition(history.next(cadence: 90) == start + 990)
        let sub = Subscription(status: "ok", observedAt: 1_000_000, fetchedAt: 1_200_000)
        precondition(!sub.isStale(at: start + 599) && sub.isStale(at: start + 600))
        precondition(tray.refreshInterval == 30 && Tray.refreshLabel(30) == "30 秒"
            && Tray.refreshLabel(300) == "5 分钟" && Tray.refreshLabel(0) == "关闭")
        tray.refreshInterval = 60
        precondition(Tray(preferences: defaults, credentials: store).refreshInterval == 60)
        tray.refreshInterval = 30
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
        restored.subscriptions[work] = Subscription(status: "ok", windows: [
            .init(id: "5h", title: "5 小时窗口", used: 95, reset: nil, derived: false),
            .init(id: "week", title: "周窗口", used: 40, reset: 1_300, derived: false)
        ], observedAt: 1_000_000, fetchedAt: 1_100_000)
        precondition(restored.menuStatus(at: start).symbol == "exclamationmark.circle.fill")
        precondition(restored.alerts.threshold == .off && restored.alertRequests(at: start).isEmpty)
        restored.finishAlertAuthorization(.warning, granted: false, error: nil)
        precondition(restored.alerts.threshold == .off && restored.alertProblem != nil)
        restored.setAlertThreshold(.off)
        precondition(restored.alertProblem == nil)
        restored.finishAlertAuthorization(.warning, granted: true, error: nil)
        precondition(restored.alertRequests(at: start).isEmpty)
        restored.pin = .init(item: "profile:\(work)", window: "week")
        precondition(restored.menuStatus(at: start).symbol == "circle")
        precondition(restored.menuStatus(at: start + 300).symbol == "circle.dashed")
        restored.subscriptions[work]?.windows?.reverse()
        restored.moveOverview("profile:\(personal)", to: "profile:\(work)")
        precondition(!restored.rename(work, to: " ") && !restored.rename(work, to: " 个人 "))
        precondition(!restored.rename(work, to: String(repeating: "长", count: 25)))
        precondition(restored.rename(work, to: " 团队 "))
        precondition(restored.menuStatus(at: start).summary.contains("团队 · 周窗口"))
        restored.subscriptions[work] = Subscription(status: "ok", windows: [
            .init(id: "week", title: "周窗口", used: 74, reset: 1_300, derived: false),
            .init(id: "5h", title: "5 小时窗口", used: 98, reset: nil, derived: false)
        ], observedAt: 1_001_000, fetchedAt: 1_001_000)
        let requests = restored.alertRequests(at: start + 1)
        precondition(requests.count == 1 && requests[0].content.title == "Codex · 周窗口")
        precondition(requests[0].content.userInfo["item"] as? String == "profile:\(work)")
        precondition(requests[0].content.body.contains("74%") && !requests[0].content.body.contains("团队"))
        precondition(restored.alertRequests(at: start + 1).isEmpty)
        let renamed = Tray(preferences: defaults, credentials: store)
        precondition(renamed.pin == restored.pin && renamed.profiles.first { $0.id == work }?.name == "团队")
        precondition(renamed.alerts == restored.alerts)
        renamed.subscriptions = restored.subscriptions
        renamed.subscriptions[work]?.observedAt = 1_002_000
        precondition(renamed.alertRequests(at: start + 2).isEmpty)
        restored.subscriptions[work]?.windows?.removeFirst()
        precondition(restored.menuStatus(at: start).symbol == "circle.dashed")
        restored.remove(work)
        precondition(restored.alerts == QuotaAlerts(.warning))
        precondition(restored.pin == nil && Tray(preferences: defaults, credentials: store).pin == nil)
        restored.pin = .init(item: "source:codex-rollout", window: "week")
        precondition(restored.menuStatus(at: start).symbol == "circle.dashed")
        restored.snapshot = sample
        let sampleTime = Date(timeIntervalSince1970: Double(sample.generatedAt) / 1000)
        let local = Tray.MenuPin(item: "source:codex-rollout", window: "5h")
        precondition(!restored.alerts.crossed(local, used: 60, observed: sampleTime - 90,
                                             reset: sampleTime + 2520, now: sampleTime))
        precondition(restored.alertRequests(at: sampleTime + 3601).isEmpty)
        let localRequests = restored.alertRequests(at: sampleTime)
        precondition(localRequests.count == 1 && localRequests[0].content.body.contains("78%"))
        precondition(restored.alertRequests(at: sampleTime).isEmpty)
        restored.setAlertThreshold(.off)
        precondition(defaults.object(forKey: "quotaAlerts") == nil)
        precondition(restored.menuStatus(at: sampleTime).summary.contains("周窗口"))
        precondition(restored.menuStatus(at: sampleTime + 3600).symbol == "circle.dashed")
        restored.pin = .init(item: "source:codex-rollout", window: "5h")
        precondition(restored.menuStatus(at: sampleTime + 2600).summary.contains("已重置"))
        restored.pin = .init(item: "source:credits", window: "credit")
        precondition(restored.menuStatus(at: sampleTime).summary.contains("$42.18"))
        restored.snapshot = initial
        restored.draftKeys["credits"] = "test"
        for id in restored.sourceIDs { restored.removeSource(id) }
        for profile in restored.profiles { restored.remove(profile.id) }
        precondition(restored.draftKeys.isEmpty && restored.overviewEmpty)
        let removed = Tray(preferences: defaults, credentials: store)
        precondition(removed.sourceIDs.isEmpty && removed.profiles.isEmpty && removed.pin == nil)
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
        let api = keyed.first { $0.id == "siliconflow" }!
        persisted.addSource(api)
        persisted.refreshInterval = 0
        persisted.engine = nil
        persisted.refresh()
        precondition(persisted.pendingKeys.isEmpty && !persisted.canRefresh(api, force: false))
        precondition(persisted.canRefresh(api, force: true))
        persisted.refreshInterval = 30
        let failed = Snapshot.Source(id: api.id, label: api.label, message: "", scope: api.scope,
            health: "auth_required", host: api.host, secretLabel: api.secretLabel, loginUrl: nil,
            loginDomains: nil, fetchedAt: now, cadenceMs: 300_000, staleAfterMs: nil, retryAt: nil,
            fetching: false, balances: [], adapterVersion: 1, consoleUrl: "https://user@example.com")
        precondition(failed.console == nil)
        precondition(!persisted.canRefresh(failed, force: true) && !persisted.canRefresh(failed, force: false))
        var lateCallback = false
        persisted.submitKey(api, draft: "") { _ in lateCallback = true }
        precondition(persisted.pendingKeys.contains(api.id))
        persisted.removeSource(api.id)
        persisted.addSource(api)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        precondition(!lateCallback && !persisted.savedKeys.contains(api.id) && persisted.pendingKeys.isEmpty)
        persisted.engine = engine
        _ = try! takeJSON(tm_session_set(engine, "cursor", "[]"))
        persisted.reload()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        precondition(!persisted.savedSessions.contains("cursor"))
        precondition(store.read("secret:siliconflow") == nil && store.read("session:cursor") == nil)
        persisted.removeSession("cursor")
        let clearedJar = String(decoding: try! takeJSON(tm_session_json(engine, "cursor")), as: UTF8.self)
        precondition(clearedJar == "[]")
        // Simulate a stale entry left by a failed Keychain deletion.
        precondition(store.write("secret:siliconflow", "test-only"))
        let restarted = Tray(preferences: defaults, credentials: store)
        restarted.snapshot = initial
        restarted.loadCredentials()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        precondition(restarted.needsCredential(api) && !restarted.savedKeys.contains(api.id))
    }
    tm_engine_free(engine)
    print("Swift fixtures, overview, quota alerts, scheduling, credential lifecycle, version rejection and Rust ABI passed")
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = Tray()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
