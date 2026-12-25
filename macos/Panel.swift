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
    let target: String

    func body(content: Content) -> some View {
        let ids = tray.overviewItems.map(\.id)
        let index = ids.firstIndex(of: target) ?? 0
        content
            .onDrop(of: [.text], delegate: OverviewDrop(tray: tray, target: target))
            .contextMenu {
                Button("上移") { tray.shiftOverview(target, by: -1) }.disabled(index <= 0)
                Button("下移") { tray.shiftOverview(target, by: 1) }.disabled(index >= ids.count - 1)
                Divider()
                Button("置顶") { if let first = ids.first { tray.moveOverview(target, to: first) } }.disabled(index <= 0)
                Button("置底") { if let last = ids.last { tray.moveOverview(target, to: last) } }.disabled(index >= ids.count - 1)
            }
    }
}

private extension View {
    func overviewDropTarget(tray: Tray, target: String) -> some View {
        modifier(OverviewDropTarget(tray: tray, target: target))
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
                }
            } label: {
                Image(systemName: "arrow.clockwise").frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .disabled(usage ? tray.snapshot?.dashboard.usageFetching == true :
                        !local && !tray.overviewProfiles.contains { !$0.expired })
            .buttonStyle(.plain).accessibilityLabel(refresh)
            .keyboardShortcut("r", modifiers: []).help("\(refresh) (R)")
            Menu {
                Button("管理账号") { tray.pane = .accounts }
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
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                ReorderHandle(tray: tray, target: "source:\(source.id)")
                Text(source.label).font(.headline).layoutPriority(1)
                Spacer(minLength: 0)
                if source.fetching {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(local ? "正在读取本机记录" : "正在查询余额")
                } else if credential {
                    Button(querying == source.id ? "取消" : (source.loginUrl != nil ? "登录" : "查询")) {
                        tray.draftKeys.removeAll()
                        querying = querying == source.id ? nil : source.id
                    }.buttonStyle(.borderless).foregroundStyle(Color.jade)
                } else if sameTime, let time = rows.first?.freshness {
                    Text(time).font(.callout).foregroundStyle(Color.subdued).multilineTextAlignment(.trailing)
                }
            }.help(source.host ?? "~/.codex/sessions")

            if !source.message.isEmpty && !source.fetching && (source.fetchedAt != nil || source.health != "auth_required") {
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
                                .overviewDropTarget(tray: tray, target: item.id)
                        case .source(let source):
                            sourceSection(source, rows: tray.snapshot?.dashboard.widgets.filter {
                                $0.source == source.id
                            } ?? []).overviewDropTarget(tray: tray, target: item.id)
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
                ScrollView { content }
            }
        }
        .frame(width: 340).frame(maxHeight: 420)
        .fixedSize(horizontal: true, vertical: true)
        .onChange(of: tray.pane) { _ in querying = nil }
        .foregroundStyle(Color.ink).background(Color.paper).tint(.jade)
    }
}
