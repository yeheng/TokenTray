import SwiftUI

struct OverviewTitle: View {
    @ObservedObject var tray: Tray
    let target: String
    let title: String

    var body: some View {
        let expanded = tray.detailID == target
        let pinned = tray.pin?.item == target
        let hint = expanded ? "收起来源详情" : "查看来源详情与菜单栏关注"
        Button {
            tray.detailID = expanded ? nil : target
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.headline)
                Image(systemName: pinned ? "pin.fill" : expanded ? "chevron.up" : "info.circle")
                    .font(.callout).foregroundStyle(pinned || expanded ? Color.jade : .subdued)
            }.frame(minHeight: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(hint)
            .accessibilityLabel(title + (pinned ? "，已在菜单栏关注" : ""))
            .accessibilityHint(hint)
    }
}

struct SourceDetails: View {
    @ObservedObject var tray: Tray
    let item: Tray.OverviewItem

    private func timestamp(_ ms: Int64?) -> String {
        guard let ms else { return "暂无记录" }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
    }

    private func metric(_ id: String, title: String, origin: String) -> some View {
        let pin = Tray.MenuPin(item: item.id, window: id)
        let selected = tray.pin == pin
        return HStack(spacing: 6) {
            Text(title).foregroundStyle(Color.ink)
            Text(origin)
            Spacer(minLength: 0)
            Button {
                tray.pin = selected ? nil : pin
            } label: {
                Label(selected ? "取消关注" : "菜单栏关注", systemImage: selected ? "pin.slash" : "pin")
                    .fixedSize()
            }.buttonStyle(.borderless)
                .accessibilityLabel((selected ? "取消菜单栏关注" : "在菜单栏关注") + title)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            switch item {
            case .profile(let profile):
                let reply = tray.subscriptions[profile.id]
                let reader = switch profile.provider {
                case .codex: "Codex App Server"
                case .claude: "Claude Code · /usage 缓存"
                case .grok: "Grok Build · ACP 账单接口"
                }
                LabeledContent("数据来源", value: reader)
                LabeledContent("账号范围", value: "独立登录 · " + profile.name)
                LabeledContent("最近读取", value: timestamp(reply?.fetchedAt))
                LabeledContent("数据观测", value: timestamp(reply?.observedAt))
                ForEach(reply?.windows ?? []) { window in
                    metric(window.id, title: window.title, origin: window.derived ? "本地计算" : "平台报告")
                }
            case .source(let source):
                let rows = tray.snapshot?.dashboard.widgets.filter { $0.source == source.id } ?? []
                LabeledContent("数据来源", value: source.host ?? "~/.codex/sessions")
                LabeledContent("统计范围", value: source.scopeLabel)
                LabeledContent("读取器", value: "\(source.id) · v\(source.adapterVersion)")
                LabeledContent("最近读取", value: timestamp(source.fetchedAt))
                ForEach(rows, id: \.balance) { row in
                    if let balance = source.balances.first(where: { $0.id == row.balance }) {
                        let origin = balance.confidence == .derived ? "本地计算" :
                            source.id == "codex-rollout" ? "日志记录" : "平台报告"
                        metric(row.balance, title: row.title, origin: origin)
                        LabeledContent("数据观测", value: timestamp(balance.observedAt))
                    }
                }
                if let url = source.console {
                    Link(destination: url) {
                        Label("打开平台控制台", systemImage: "arrow.up.right.square")
                    }.help(url.host ?? "")
                }
            }
        }
        .font(.callout).foregroundStyle(Color.subdued)
        .fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
    }
}
