import SwiftUI
import UniformTypeIdentifiers

extension Color {
    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let paper = adaptive(0xFBFCFB, 0x171D1C)
    static let ink = adaptive(0x172721, 0xF0F6F4)
    static let subdued = adaptive(0x56645F, 0xACBDB7)
    static let rule = adaptive(0xDCE4E0, 0x394542)
    static let jade = adaptive(0x007564, 0x60D6BF)
    static let caution = adaptive(0x995300, 0xFFC074)
    static let critical = adaptive(0xB0431E, 0xFF9779)
    static let cacheRead = adaptive(0x4863A1, 0x8EAFF3)
    static let tokenOutput = adaptive(0xB16B14, 0xF4B762)
    static let cacheWrite = adaptive(0x925598, 0xCA94D4)
    static let track = adaptive(0xDFE7E4, 0x3E4D49)
}

struct QuotaMeter: View {
    let title: String
    let used: Double
    let reset: String
    var stale = false

    static func remaining(_ used: Double) -> Double { min(100, max(0, 100 - used)) }

    static func remainingText(_ used: Double) -> String {
        let value = remaining(used)
        if value > 0 && value < 0.1 { return "<0.1%" }
        return value.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    static func resetText(_ date: Date) -> String {
        let calendar = Calendar.current
        let day = calendar.isDateInToday(date) ? "今天" : calendar.isDateInTomorrow(date) ? "明天" :
            date.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
        return day + " " + date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) + " 重置"
    }

    var body: some View {
        let remaining = Self.remaining(used)
        let accent: Color = stale ? .subdued : used >= 90 ? .critical : used >= 70 ? .caution : .jade
        let value = Self.remainingText(used)
        let detail = "已用 " + used.formatted() + "%"
        return VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title.replacingOccurrences(of: "小时窗口", with: "小时")).fontWeight(.medium)
                if !reset.isEmpty { Text(reset).font(.callout).foregroundStyle(Color.subdued) }
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if used >= 90 {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(accent)
                    }
                    Text(used >= 100 ? "已耗尽" : "剩余").font(.callout).foregroundStyle(Color.subdued)
                    Text(value).font(.system(size: 17, weight: .semibold)).foregroundStyle(accent)
                }.fixedSize()
            }
            Canvas { context, size in
                let ticks = 34
                let step = (size.width + 2) / CGFloat(ticks)
                var scale = Path()
                for index in 0..<ticks {
                    let rect = CGRect(x: CGFloat(index) * step, y: 0, width: step - 2, height: size.height)
                    scale.addRoundedRect(in: rect, cornerSize: CGSize(width: 1.4, height: 1.4))
                }
                context.fill(scale, with: .color(.track))
                context.clip(to: scale)
                let width = size.width * remaining / 100
                context.fill(Path(CGRect(x: 0, y: 0, width: width, height: size.height)), with: .color(accent))
            }.frame(height: 9).accessibilityHidden(true)
            if used > 100 {
                Text(detail).font(.callout).foregroundStyle(accent).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .monospacedDigit().help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，剩余 \(value)，\(detail)，\(reset)")
    }
}

private struct OverviewDrop: DropDelegate {
    let tray: Tray
    let target: String

    func dropEntered(info: DropInfo) {
        guard let dragging = tray.draggingOverview, dragging != target else { return }
        tray.moveOverview(dragging, to: target)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        tray.draggingOverview = nil
        return true
    }
}

private struct OverviewDropTarget: ViewModifier {
    @ObservedObject var tray: Tray
    let item: Tray.OverviewItem

    func body(content: Content) -> some View {
        let target = item.id
        let ids = tray.overviewItems.map(\.id)
        let index = ids.firstIndex(of: target) ?? 0
        content
            .id(target)
            .onDrop(of: [.text], delegate: OverviewDrop(tray: tray, target: target))
            .contextMenu {
                Button(tray.detailID == target ? "收起来源详情" : "来源详情与菜单栏关注") {
                    tray.detailID = tray.detailID == target ? nil : target
                }
                if tray.pin?.item == target {
                    Button("取消菜单栏关注") { tray.pin = nil }
                }
                Divider()
                Button("上移") { tray.shiftOverview(target, by: -1) }.disabled(index <= 0)
                Button("下移") { tray.shiftOverview(target, by: 1) }.disabled(index >= ids.count - 1)
                Divider()
                Button("置顶") { if let first = ids.first { tray.moveOverview(target, to: first) } }.disabled(index <= 0)
                Button("置底") { if let last = ids.last { tray.moveOverview(target, to: last) } }.disabled(index >= ids.count - 1)
            }
        if tray.detailID == target { SourceDetails(tray: tray, item: item) }
    }
}

private extension View {
    func overviewDropTarget(tray: Tray, item: Tray.OverviewItem) -> some View {
        modifier(OverviewDropTarget(tray: tray, item: item))
    }
}

struct Panel: View {
    @ObservedObject var tray: Tray
    @State private var querying: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func tab(_ pane: Tray.Pane, _ title: String) -> some View {
        let selected = tray.pane == pane
        return Button {
            tray.pane = pane
        } label: {
            Text(title).font(.system(size: 14, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.jade : .subdued)
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    Capsule().fill(Color.jade).frame(width: selected ? 30 : 0, height: 2)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
                }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var header: some View {
        let usage = tray.pane == .usage
        let local = tray.pane == .overview && tray.sourceIDs.contains("codex-rollout")
        let refresh = usage ? "刷新本机记录" : "刷新额度"
        return HStack(spacing: 4) {
            tab(.overview, "概览")
            tab(.usage, "用量")
            tab(.accounts, "账号")
            Spacer()
            Button {
                if usage, let agents = tray.snapshot?.dashboard.agents {
                    let source = agents.first { $0.source == tray.localSource } ?? agents.first
                    tray.send("refresh_local", source: source?.source)
                } else {
                    tray.updateSubscriptions(force: true)
                    if local { tray.send("refresh_codex") }
                    tray.refreshSavedSources(force: true)
                }
            } label: {
                Image(systemName: "arrow.clockwise").frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .disabled(usage ? tray.snapshot?.dashboard.usageFetching == true :
                        !local && !tray.overviewProfiles.contains { !$0.expired } && !tray.hasSavedSources)
            .buttonStyle(.plain).accessibilityLabel(refresh)
            .keyboardShortcut("r", modifiers: []).help("\(refresh) (R)")
            Menu {
                Button("管理账号") { tray.pane = .accounts }
                if tray.pin != nil {
                    Button("取消菜单栏关注") { tray.pin = nil }
                }
                Divider()
                Menu(tray.requestingAlerts ? "正在申请通知权限…" : "额度提醒 · " + tray.alerts.threshold.label) {
                    ForEach(QuotaAlerts.Threshold.allCases, id: \.self) { threshold in
                        Button {
                            tray.setAlertThreshold(threshold)
                        } label: {
                            if threshold == tray.alerts.threshold {
                                Label(threshold.label, systemImage: "checkmark")
                            } else { Text(threshold.label) }
                        }
                    }
                    Divider()
                    Text("概览中各额度窗口分别提醒")
                }.disabled(tray.requestingAlerts)
                Menu("后台自动刷新间隔") {
                    ForEach(Tray.refreshIntervals, id: \.self) { seconds in
                        Button {
                            tray.refreshInterval = seconds
                        } label: {
                            if tray.refreshInterval == seconds {
                                Label(Tray.refreshLabel(seconds), systemImage: "checkmark")
                            } else {
                                Text(Tray.refreshLabel(seconds))
                            }
                        }
                    }
                    if !Tray.refreshIntervals.contains(tray.refreshInterval) {
                        Divider()
                        Button("当前：\(Tray.refreshLabel(tray.refreshInterval))") {}
                            .disabled(true)
                    }
                }
                Divider()
                Button("退出 TokenTray") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("更多操作").help("更多操作")
        }.padding(.horizontal, 9)
    }

    private func sourceSection(_ source: Snapshot.Source, rows: [Snapshot.Widget]) -> some View {
        let sameTime = rows.allSatisfy { $0.freshness == rows.first?.freshness }
        let local = source.id == "codex-rollout"
        let credential = source.secretLabel != nil || source.loginUrl != nil
        let saved = source.loginUrl != nil ? tray.savedSessions.contains(source.id)
            : source.secretLabel != nil && tray.savedKeys.contains(source.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                ReorderHandle(tray: tray, target: "source:\(source.id)")
                OverviewTitle(tray: tray, target: "source:\(source.id)", title: source.label)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if source.fetching || tray.pendingKeys.contains(source.id) {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(local ? "正在读取本机记录" : "正在查询余额")
                } else if tray.needsCredential(source) && credential {
                    if source.loginUrl != nil {
                        Button("重新登录") { tray.login(source) { querying = nil } }.buttonStyle(.borderless)
                    } else {
                        Button(querying == source.id ? "取消" : "更新密钥") {
                            tray.draftKeys.removeAll()
                            querying = querying == source.id ? nil : source.id
                        }.buttonStyle(.borderless)
                    }
                } else if credential {
                    Button {
                        if saved {
                            querying = nil
                            tray.refreshSavedSource(source)
                        } else {
                            tray.draftKeys.removeAll()
                            querying = querying == source.id ? nil : source.id
                        }
                    } label: {
                        Image(systemName: querying == source.id ? "xmark" : "arrow.clockwise")
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(saved || querying == source.id ? Color.jade : .subdued)
                        .disabled(saved && !tray.canRefresh(source, force: true))
                        .help(saved ? "刷新" : source.loginUrl != nil ? "登录并刷新" : "查询")
                        .accessibilityLabel(saved ? "刷新\(source.label)" :
                            source.loginUrl != nil ? "登录\(source.label)" : "查询\(source.label)")
                } else if sameTime, let time = rows.first?.freshness {
                    Text(time).font(.callout).foregroundStyle(Color.subdued).multilineTextAlignment(.trailing)
                }
            }.help(source.host ?? "~/.codex/sessions")

            if !source.fetching, source.health == "rate_limited", let retry = tray.history[source.id]?.retry, retry > Date() {
                Text("查询频繁，\(retry, style: .time) 后可重试").font(.callout).foregroundStyle(Color.subdued)
            } else if !source.message.isEmpty && !source.fetching && (source.fetchedAt != nil || source.health != "auth_required") {
                let empty = source.health == "no_data" || source.health == "auth_required"
                let message = local && source.health == "no_data"
                    ? "\(source.message)，使用 Codex 后可刷新" : source.message
                Label(message, systemImage: empty ? (local ? "clock" : "key") : "exclamationmark.circle")
                    .font(.callout).foregroundStyle(empty ? Color.subdued : .critical)
            }
            ForEach(rows, id: \.balance) { row in
                let balance = source.balances.first { $0.id == row.balance }
                if let used = balance?.measure?.pct, row.state != "no_data" {
                    QuotaMeter(title: row.title, used: used, reset: row.secondary, stale: row.state != "ok")
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.title)
                        Spacer()
                        Text(row.primary).font(.title2.weight(.semibold)).monospacedDigit()
                    }.accessibilityElement(children: .ignore).accessibilityLabel(row.a11ySummary)
                    if !row.secondary.isEmpty { Text(row.secondary).font(.callout).foregroundStyle(Color.subdued) }
                }
                if !sameTime || (!local && row.balance == rows.last?.balance) {
                    Text(row.freshness).font(.callout).foregroundStyle(Color.subdued)
                }
            }
            if querying == source.id, credential {
                KeyQuery(tray: tray, source: source, muted: .subdued, button: "查询") { querying = nil }
            }
        }.padding(.vertical, 16)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = tray.credentialProblem {
                Label(message, systemImage: "key").foregroundStyle(Color.critical).padding(.top, 12)
            }
            if let message = tray.alertProblem {
                HStack(alignment: .top) {
                    Label(message, systemImage: "bell.slash").fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { tray.alertProblem = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("关闭提醒提示")
                }.foregroundStyle(Color.caution).padding(.top, 12)
            }
            if let message = tray.problem {
                Label(message, systemImage: "exclamationmark.circle").foregroundStyle(Color.critical).padding(.top, 12)
            }
            if tray.pane == .accounts {
                Accounts(tray: tray, muted: .subdued)
            } else if let snapshot = tray.snapshot, tray.pane == .usage {
                UsageChart(tray: tray, snapshot: snapshot, muted: .subdued, border: .rule)
            } else if tray.pane == .overview {
                if tray.overviewEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("还没有订阅或余额来源").font(.title3.weight(.semibold))
                        Text("添加账号后，在这里查看剩余额度和重置时间。")
                            .foregroundStyle(Color.subdued).fixedSize(horizontal: false, vertical: true)
                        Button { tray.pane = .accounts } label: {
                            Label(tray.profiles.isEmpty ? "添加账号或来源" : "管理账号", systemImage: tray.profiles.isEmpty ? "plus" : "person.crop.circle")
                        }.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 6)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 24)
                } else {
                    ForEach(tray.overviewItems) { item in
                        if item.id != tray.overviewItems.first?.id {
                            Divider().overlay(Color.rule)
                        }
                        switch item {
                        case .profile(let profile):
                            AccountRow(tray: tray, profile: profile, muted: .subdued, managing: false)
                                .overviewDropTarget(tray: tray, item: item)
                        case .source(let source):
                            sourceSection(source, rows: tray.snapshot?.dashboard.widgets.filter {
                                $0.source == source.id
                            } ?? []).overviewDropTarget(tray: tray, item: item)
                        }
                    }
                }
            }
        }.padding(.horizontal, 17).fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.rule)
            ViewThatFits(in: .vertical) {
                content
                ScrollViewReader { scroller in
                    ScrollView { content }
                        .onAppear {
                            if let target = tray.detailID { scroller.scrollTo(target, anchor: .top) }
                        }
                        .onChange(of: tray.detailID) { target in
                            if let target { scroller.scrollTo(target, anchor: .top) }
                        }
                }
            }
        }
        .frame(width: 340).frame(maxHeight: 420)
        .fixedSize(horizontal: true, vertical: true)
        .onChange(of: tray.pane) { _ in querying = nil }
        .foregroundStyle(Color.ink).background(Color.paper).tint(.jade)
    }
}
