import AppKit

private struct Request: Decodable {
    let op: String
    let id, name, provider, target: String?
    let enabled: Bool?
    let value: Int?
    let standard, long: [String]?
}

// No credential values, session cookies, file paths or arbitrary URLs cross the bridge.
private struct WebState: Encodable {
    let profiles: [Profile]
    let subscriptions: [String: Subscription]
    let messages: [String: String]
    let catalog: [Snapshot.Source]
    let sourceIDs, order: [String]
    let widgets: [Snapshot.Widget]
    let saved, needsAuth, refreshable, pending: Set<String>
    let pin: Tray.MenuPin?
    let detailID: String?
    let interval: Double
    let threshold: Int
    let requestingAlerts: Bool
    let problems: [String]
    let customPrices: [String: ModelPrice]
    let usageRevision: Int
    let scanning: Bool
    let updated: Int64?
}

extension Tray {
    private func enterKey(_ source: Snapshot.Source) throws {
        guard let window = NSApp.keyWindow, let label = source.secretLabel,
              !source.fetching, !pendingKeys.contains(source.id) else { throw Snapshot.Failure.invalidReference }
        let dialog = NSAlert()
        dialog.messageText = source.label + " · " + label
        dialog.informativeText = "密钥将存入 macOS 钥匙串，仅用于查询此来源。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = label
        dialog.accessoryView = field
        dialog.window.initialFirstResponder = field
        dialog.addButton(withTitle: "保存并查询")
        dialog.addButton(withTitle: "取消")
        dialog.beginSheetModal(for: window) { result in
            defer { field.stringValue = "" }
            guard result == .alertFirstButtonReturn, !field.stringValue.isEmpty,
                  self.sourceIDs.contains(source.id) else { return }
            self.submitKey(source, draft: field.stringValue) { _ in }
        }
    }

    func webRequest(_ json: String) throws -> String {
        let input = try JSONDecoder().decode(Request.self, from: Data(json.utf8))
        let id = input.id ?? ""
        let name = (input.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = Snapshot.Failure.command("操作无效，请刷新后重试")
        switch input.op {
        case "state":
            let state = WebState(
                profiles: profiles, subscriptions: subscriptions, messages: subscriptions.mapValues(\.message),
                catalog: catalog, sourceIDs: sourceIDs, order: overviewItems.map(\.id),
                widgets: snapshot?.dashboard.widgets ?? [], saved: savedKeys.union(savedSessions),
                needsAuth: Set(catalog.filter(needsCredential).map(\.id)),
                refreshable: Set(addedSources.filter { canRefresh($0, force: true) }.map(\.id)),
                pending: pendingKeys, pin: pin, detailID: detailID, interval: refreshInterval,
                threshold: alerts.threshold.rawValue, requestingAlerts: requestingAlerts,
                problems: [problem, alertProblem, credentialProblem, priceWarning].compactMap { $0 },
                customPrices: customPrices, usageRevision: usageRevision,
                scanning: snapshot?.dashboard.usageFetching ?? false, updated: snapshot?.generatedAt)
            return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        case "handled": detailID = nil
        case "move": moveOverview(id, to: input.target ?? "")
        case "unpin": pin = nil
        case "pin":
            guard let item = overviewItems.first(where: { $0.id == id }), let target = input.target else { throw invalid }
            switch item {
            case .source(let source):
                guard source.balances.contains(where: { $0.id == target }) else { throw invalid }
            case .profile(let profile):
                guard subscriptions[profile.id]?.windows?.contains(where: { $0.id == target }) == true else { throw invalid }
            }
            pin = MenuPin(item: id, window: target)
        case "refresh":
            updateSubscriptions(force: true)
            if sourceIDs.contains("codex-rollout") { send("refresh_codex") }
            refreshSavedSources(force: true)
            reload()
        case "scan": send("refresh_local", source: input.id)
        case "interval":
            guard let value = input.value, Self.refreshIntervals.contains(Double(value)) else { throw invalid }
            refreshInterval = Double(value)
        case "threshold":
            guard let value = input.value, let threshold = QuotaAlerts.Threshold(rawValue: value) else { throw invalid }
            setAlertThreshold(threshold)
        case "price":
            guard let fields = input.standard, let standard = ModelPrice.parse(fields),
                  let extended = ModelPrice.parse(input.long ?? []) else {
                throw Snapshot.Failure.command("请填写非负单价，最多四位小数")
            }
            let price = ModelPrice(standard: standard, long: input.long == nil ? nil : extended)
            guard price.valid else { throw Snapshot.Failure.command("每档至少填一项价格") }
            try savePrice(price, for: id)
        case "resetPrice": try savePrice(nil, for: id)
        case "create":
            guard let provider = Profile.Provider(rawValue: input.provider ?? "") else { throw invalid }
            if let error = nameError(name, provider: provider) { throw Snapshot.Failure.command(error) }
            let profile = Profile(provider: provider, name: name, automatic: input.enabled ?? false)
            profiles.append(profile)
            perform("login", profile)
        case "rename", "automatic", "login", "query", "remove":
            guard let index = profiles.firstIndex(where: { $0.id == id }), subscriptions[id]?.busy != true else { throw invalid }
            let profile = profiles[index]
            switch input.op {
            case "rename":
                if let error = nameError(name, provider: profile.provider, except: id) { throw Snapshot.Failure.command(error) }
                _ = rename(id, to: name)
            case "automatic":
                guard let enabled = input.enabled else { throw invalid }
                profiles[index].automatic = enabled
                updateSubscriptions()
            case "login": perform("login", profile)
            case "query": perform("refresh", profile)
            default:
                if profile.connected { perform("logout", profile) } else { remove(id) }
            }
        case "add":
            guard let source = catalog.first(where: { $0.id == id }) else { throw invalid }
            addSource(source)
            if id == "codex-rollout" { send("refresh_codex") }
        case "drop", "forget", "connect", "fetch", "console":
            guard let source = addedSources.first(where: { $0.id == id }) else { throw invalid }
            switch input.op {
            case "drop": removeSource(id)
            case "forget":
                if source.loginUrl != nil { removeSession(id) }
                else if source.secretLabel != nil { removeSecret(id) }
            case "connect":
                if source.loginUrl != nil { login(source) {} } else { try enterKey(source) }
            case "fetch":
                if id == "codex-rollout" { send("refresh_codex") } else { refreshSavedSource(source) }
            default:
                guard let url = source.console, NSWorkspace.shared.open(url) else { throw invalid }
            }
        case "quit": tm_quit()
        default: throw invalid
        }
        return "{}"
    }
}
