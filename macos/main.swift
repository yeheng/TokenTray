import AppKit
import Combine
import UserNotifications

@MainActor
final class Tray: NSObject, ObservableObject {
    static var running: Tray?
    private var changes: AnyCancellable?
    private(set) var usageRevision = 0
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
    private let preferences: UserDefaults
    private let credentials: CredentialStore
    private let credentialQueue = DispatchQueue(label: "tokentray.credentials", qos: .utility)
    @Published private(set) var savedKeys: Set<String> = []
    @Published private(set) var savedSessions: Set<String> = []
    private var sessionCache: [String: String] = [:]
    private var credentialsLoaded = false
    private var legacySources: Set<String> = [] {
        didSet {
            if oldValue != legacySources { preferences.set(Array(legacySources), forKey: "legacySources") }
        }
    }
    var importable: Set<String> {
        legacySources.intersection(sourceIDs).subtracting(savedKeys).subtracting(savedSessions)
            .subtracting(pendingKeys).filter { !preferences.bool(forKey: "needsCredential:\($0)") }
    }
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

    init(preferences: UserDefaults = .standard, credentials: CredentialStore = EncryptedStore()) {
        self.preferences = preferences
        self.credentials = credentials
        if let data = preferences.data(forKey: "modelPrices") {
            if let saved = try? JSONDecoder().decode([String: ModelPrice].self, from: data),
               saved.values.allSatisfy(\.valid), tm_valid_prices(String(decoding: data, as: UTF8.self)) {
                customPrices = saved
            } else {
                priceWarning = "无法读取自定义价格，暂用内置单价"
            }
        }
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
        // Snapshot pre-upgrade source IDs once. Newly added sources never touch Keychain.
        if let previous = preferences.stringArray(forKey: "legacySources") {
            legacySources = Set(previous)
        } else {
            legacySources = Set(sourceIDs.filter { $0 != "codex-rollout" })
            preferences.set(Array(legacySources), forKey: "legacySources")
        }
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
        pendingKeys.insert(id)
        let token = revision[id, default: 0]
        let credentials = self.credentials
        credentialQueue.async {
            let account = Self.secretAccount(id)
            let key = draft.isEmpty ? (try? credentials.read(account)) : draft
            let saved = draft.isEmpty || credentials.write(account, draft)
            DispatchQueue.main.async {
                guard self.revision[id, default: 0] == token else { return }
                self.pendingKeys.remove(id)
                guard !automatic || self.refreshInterval > 0 else { return }
                guard let key else {
                    self.savedKeys.remove(id)
                    self.credentialProblem = "无法读取本机加密密钥，请检查凭据文件"
                    done(false)
                    return
                }
                if saved {
                    self.savedKeys.insert(id)
                    if !draft.isEmpty {
                        self.legacySources.remove(id)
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
                    self.credentialProblem = "未能删除本机加密凭据，已暂停此来源的自动刷新"
                }
            }
        }
    }

    private func resetSource(_ id: String) {
        legacySources.remove(id)
        forgetAlerts(for: "source:\(id)")
        preferences.set(true, forKey: "needsCredential:\(id)")
        revision[id, default: 0] += 1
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
              sourceIDs.contains(id) else { return false }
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
                    self.legacySources.remove(id)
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

    func importLegacy(_ source: Snapshot.Source) throws {
        let id = source.id
        guard importable.contains(id), !source.fetching,
              source.secretLabel != nil || source.loginUrl != nil else { throw Snapshot.Failure.invalidReference }
        let session = source.loginUrl != nil
        let account = session ? Self.sessionAccount(id) : Self.secretAccount(id)
        let token = revision[id, default: 0]
        pendingKeys.insert(id)
        credentialQueue.async {
            let value = LegacyImport.read(account)
            DispatchQueue.main.async {
                guard self.revision[id, default: 0] == token else { return }
                self.pendingKeys.remove(id)
                guard self.importable.contains(id) else { return }
                guard let value, !value.isEmpty else {
                    self.credentialProblem = "未能导入旧凭据，请重新授权"
                    return
                }
                if session {
                    if !self.acceptSession(source: id, cookies: value) {
                        self.credentialProblem = "旧会话不可用，请重新登录"
                    }
                } else {
                    self.submitKey(source, draft: value) { _ in }
                }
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
            let keys: Set<String>
            let sessions: [(String, String)]
            do {
                keys = try keyIDs.filter { try credentials.read(Self.secretAccount($0)) != nil }
                sessions = try sessionIDs.compactMap { id in
                    try credentials.read(Self.sessionAccount(id)).map { (id, $0) }
                }
            } catch {
                DispatchQueue.main.async {
                    self.credentialProblem = "无法解密本机凭据，请检查设备密钥和凭据文件后重启。原文件已保留。"
                }
                return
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
    @Published private(set) var customPrices: [String: ModelPrice] = [:]
    @Published private(set) var priceWarning: String?

    func savePrice(_ price: ModelPrice?, for name: String) throws {
        var prices = customPrices
        prices[name] = price
        let data = try JSONEncoder().encode(prices)
        guard tm_valid_prices(String(decoding: data, as: UTF8.self)) else {
            throw Snapshot.Failure.command("模型或价格无效")
        }
        preferences.set(data, forKey: "modelPrices")
        customPrices = prices
        priceWarning = nil
        usageRevision += 1
    }

    @Published var snapshot: Snapshot?
    @Published var problem: String?
    var engine: OpaquePointer?
    private var item: NSStatusItem!
    private weak var panel: NSWindow?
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

    func start() {
        UNUserNotificationCenter.current().delegate = self
        verifyAlertPermission()
        ProcessInfo.processInfo.disableAutomaticTermination("menu bar app stays resident")
        ProcessInfo.processInfo.disableSuddenTermination()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.toolTip = "TokenTray"
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        setIcon()
        changes = objectWillChange.debounce(for: .milliseconds(25), scheduler: RunLoop.main)
            .sink { tm_changed() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.didWakeNotification, object: nil)
        hasLaunched = true
        refresh()
        loadCredentials()
    }

    @objc private func toggle() {
        guard panel?.attachedSheet == nil else { return }
        if NSApp.currentEvent?.type == .rightMouseUp, let button = item.button {
            tm_hide(false)
            let menu = NSMenu()
            menu.addItem(withTitle: "打开 TokenTray", action: #selector(show), keyEquivalent: "").target = self
            menu.addItem(withTitle: "退出", action: #selector(quit), keyEquivalent: "q").target = self
            menu.popUp(positioning: nil, at: .zero, in: button)
        } else { presentPanel(toggle: true) }
    }

    @objc private func quit() { tm_quit() }

    @objc private func show() { presentPanel(toggle: false) }

    private func configurePanel(_ window: NSWindow) {
        panel = window
        window.collectionBehavior.insert([.fullScreenAuxiliary, .transient])
        window.isExcludedFromWindowsMenu = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.cornerRadius = 12
        window.contentView?.layer?.masksToBounds = true
    }

    private func presentPanel(toggle: Bool) {
        guard let button = item.button, let bar = button.window, let screen = bar.screen else { return }
        if !toggle || panel?.isVisible != true {
            verifyAlertPermission()
            reload()
        }
        let icon = bar.convertToScreen(button.convert(button.bounds, to: nil))
        let work = screen.visibleFrame.insetBy(dx: 8, dy: 0)
        // Tauri uses a top-left origin across all displays.
        let origin = Double(CGDisplayPixelsHigh(CGMainDisplayID()))
        let anchor = TrayAnchor(center: icon.midX, top: origin - min(icon.minY, work.maxY) + 5,
                                left: work.minX, right: work.maxX, bottom: origin - work.minY - 8)
        let ok = tm_show(anchor, toggle, { handle in
            guard let handle else { return }
            MainActor.assumeIsolated {
                Tray.running?.configurePanel(Unmanaged<NSWindow>.fromOpaque(handle).takeUnretainedValue())
            }
        }, {
            DispatchQueue.main.async {
                guard let panel = Tray.running?.panel, panel.isVisible, !panel.isKeyWindow,
                      panel.attachedSheet == nil else { return }
                tm_hide(true)
            }
        })
        if !ok {
            let alert = NSAlert()
            alert.messageText = "无法打开 TokenTray 面板"
            alert.runModal()
        }
    }

    func showAlertTarget(_ target: String) {
        guard hasLaunched else { return }
        show()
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

    func reload() {
        guard let engine else { return }
        do {
            let view = try Snapshot.decode(takeJSON(tm_overview_json(engine)))
            if snapshot?.dashboard.usageFetching == true && view.dashboard.usageFetching != true {
                usageRevision += 1
            }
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

    @objc private func clockTick() { usageRevision += 1; reload() }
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
            // A cached scan can finish before the first overview read.
            if (command == "refresh_local" || command == "refresh_codex") && snapshot?.dashboard.usageFetching == false {
                usageRevision += 1
            }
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
        let stamp = sample.generatedAt - 60_000
        func trend(_ parts: [Int], _ cost: String) -> [String: Any] {
            ["parts": [parts], "costs": [cost], "first": stamp, "last": stamp, "records": 1]
        }
        period["first_observed_at"] = stamp
        period["trend"] = trend([13000, 20100, 4950, 0], "0.2706400000")
        var models = period["models"] as! [[String: Any]]
        models[0]["trend"] = trend([5000, 19100, 3950, 0], "0.2416400000")
        models[1]["trend"] = trend([8000, 1000, 1000, 0], "0.0290000000")
        period["models"] = models
        period["period"] = "month"
        calendarAgent["calendar_windows"] = [today, period]
        dashboard["agent_usage"] = [calendarAgent]
        fixture["dashboard"] = dashboard
        let current = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
        let periods = current.dashboard.agents[0].periods
        precondition(periods.map(\.id) == ["1", "3", "7", "24", "168", "720", "today", "month"])
        precondition(periods[6].label == "今天" && periods[7].bucketLabel == "每天")
        let selected = periods[7].filtered(by: "gpt-5.4")
        precondition(selected.valid && selected.buckets == [10000] && selected.hitRate == 1.0 / 9)
        precondition(selected.estimatedUsd == "0.0290000000" && selected.models?.count == 1)
        period["trend"] = trend([13000, 20100, 4950], "0.2706400000")
        calendarAgent["calendar_windows"] = [today, period]
        dashboard["agent_usage"] = [calendarAgent]
        fixture["dashboard"] = dashboard
        do {
            _ = try Snapshot.decode(JSONSerialization.data(withJSONObject: fixture))
            fatalError("accepted incomplete Token components")
        } catch Snapshot.Failure.invalidReference {}
        period = today
        period["period"] = "month"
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
    let encoded = #"[{"name":"WorkosCursorSessionToken","value":"test-only","domain":"cursor.com","path":"/","secure":true,"http_only":false}]"#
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
        let builtins = initial.dashboard.builtinPrices!
        precondition(builtins["gpt-5.4"]?.standard == [25000, 2500, 150000, nil, nil])
        precondition(builtins["gpt-5.4"]?.long?[0] == 50000)
        precondition(ModelPrice.parse(["2.5", "0.0001", "30", "0", ""]) == [25000, 1, 300000, 0, nil])
        for invalid in ["-1", "NaN", "1.2abc", "0.00001", "429496.7296"] {
            precondition(ModelPrice.parse([invalid]) == nil)
        }
        let custom = ModelPrice(standard: [10000, 0, 20000, nil, nil], long: nil)
        tray.engine = engine
        try! tray.savePrice(custom, for: "glm-test")
        precondition(Tray(preferences: defaults, credentials: store).customPrices["glm-test"] == custom)
        do {
            try tray.savePrice(custom, for: "unknown")
            fatalError("accepted an ambiguous price")
        } catch {
            precondition(tray.customPrices == ["glm-test": custom])
        }
        try! tray.savePrice(nil, for: "glm-test")
        precondition(Tray(preferences: defaults, credentials: store).customPrices.isEmpty)
        tray.engine = nil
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
        for id in restored.sourceIDs { restored.removeSource(id) }
        for profile in restored.profiles { restored.remove(profile.id) }
        precondition(restored.overviewEmpty)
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
        let publicState = try! persisted.webRequest(#"{"op":"state"}"#)
        precondition(publicState.contains("siliconflow") && !publicState.contains("test-only") &&
                     !publicState.contains("WorkosCursorSessionToken"))
        precondition((try? persisted.webRequest(#"{"op":"interval","value":-1}"#)) == nil)
        precondition((try? persisted.webRequest(#"{"op":"session"}"#)) == nil)
        let restoredJar = String(decoding: try! takeJSON(tm_session_json(engine, "cursor")), as: UTF8.self)
        precondition(restoredJar.contains("WorkosCursorSessionToken"))
        let api = keyed.first { $0.id == "siliconflow" }!
        persisted.addSource(api)
        precondition(persisted.importable.isEmpty)
        precondition((try? persisted.webRequest(#"{"op":"importLegacy","id":"siliconflow"}"#)) == nil)
        precondition((try? persisted.webRequest(#"{"op":"saveToken","id":"siliconflow","token":""}"#)) == nil)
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
        // Simulate a stale entry left by a failed encrypted-store deletion.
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
        guard let engine = tm_engine_new() else { fatalError("无法启动核心") }
        Tray.running = Tray()
        Tray.running?.engine = engine
        tm_subscribe(engine, {
            DispatchQueue.main.async { Tray.running?.reload() }
        })
        tm_run(engine, { MainActor.assumeIsolated { Tray.running?.start() } }, { request in
            let reply: String? = MainActor.assumeIsolated {
                guard let request, let tray = Tray.running else { return nil }
                do { return try tray.webRequest(String(cString: request)) }
                catch {
                    let failure = ["error": error.localizedDescription]
                    guard let data = try? JSONEncoder().encode(failure) else { return nil }
                    return String(decoding: data, as: UTF8.self)
                }
            }
            return reply.flatMap { strdup($0) }
        })
        Tray.running = nil
        tm_engine_free(engine)
    }
}
