import SwiftUI

struct Panel: View {
    @ObservedObject var tray: Tray
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func tone(_ light: Int, _ dark: Int) -> Color {
        let hex = scheme == .dark ? dark : light
        return Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                     blue: Double(hex & 255) / 255)
    }

    private var ink: Color { tone(0x0F172A, 0xF8FAFC) }
    private var muted: Color { tone(0x475569, 0x94A3B8) }
    private var border: Color { tone(0xCBD5E1, 0x475569) }
    private var danger: Color { tone(0xB91C1C, 0xFCA5A5) }

    private func metric(_ row: Snapshot.Widget, percent: Double?, showTime: Bool) -> some View {
        let current = row.state == "ok"
        let warning = current && row.severity != "ok"
        let status = row.severity == "exhausted" ? "已耗尽" : "即将耗尽"
        let accent: Color
        switch (current, row.severity) {
        case (false, _): accent = muted
        case (_, "ok"): accent = tone(0x15803D, 0x22C55E)
        case (_, "warn"): accent = tone(0xB45309, 0xF59E0B)
        default: accent = danger
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(row.title).font(.body.weight(.medium))
                if warning {
                    Label(status, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(accent)
                }
                Spacer(minLength: 0)
                Text(row.primary)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(current ? ink : muted)
            }
            if let percent, row.state != "no_data" {
                GeometryReader { proxy in
                    Capsule().fill(border.opacity(0.65))
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent)
                                .frame(width: proxy.size.width * min(max(percent, 0), 100) / 100)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: percent)
                        }
                }.frame(height: 5)
            }
            if !row.secondary.isEmpty || showTime {
                HStack {
                    Text(row.secondary)
                    if showTime {
                        Spacer()
                        Text(row.freshness).multilineTextAlignment(.trailing)
                    }
                }.font(.callout).foregroundStyle(muted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(warning ? "\(row.a11ySummary)，\(status)" : row.a11ySummary)
    }

    private func query(_ source: Snapshot.Source) {
        guard !source.fetching, let key = tray.draftKeys.removeValue(forKey: source.id),
              !key.isEmpty, !key.utf8.contains(0) else { return }
        tray.send("refresh_source", source: source.id, key: key)
    }

    private func sourceSection(_ source: Snapshot.Source, rows: [Snapshot.Widget]) -> some View {
        let sameTime = rows.allSatisfy { $0.freshness == rows.first?.freshness }
        let local = source.id == "codex-rollout"
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: local ? "terminal" : "network").frame(width: 16).foregroundStyle(muted)
                    .accessibilityHidden(true)
                Text(source.label).font(.headline).layoutPriority(1)
                Spacer(minLength: 4)
                if source.fetching {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(local ? "正在读取本机记录" : "正在查询余额")
                }
                if sameTime, let time = rows.first?.freshness {
                    Text(time).font(.callout).foregroundStyle(muted).multilineTextAlignment(.trailing)
                }
            }
            .help(source.host ?? "~/.codex/sessions")

            if !source.message.isEmpty && !source.fetching {
                let empty = source.health == "no_data" || source.health == "auth_required"
                let message = local && source.health == "no_data"
                    ? "\(source.message)，使用 Codex 后可刷新" : source.message
                Label(message, systemImage: empty ? (local ? "clock" : "key") : "exclamationmark.circle")
                    .font(.callout).foregroundStyle(empty ? muted : danger)
            }
            ForEach(rows, id: \.balance) { row in
                let balance = source.balances.first { $0.id == row.balance }
                metric(row, percent: balance?.measure?.pct, showTime: !sameTime)
            }
            if let label = source.secretLabel {
                let draft = Binding(get: { tray.draftKeys[source.id] ?? "" },
                                    set: { tray.draftKeys[source.id] = $0 })
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SecureField(label, text: draft, prompt: Text(label).foregroundColor(muted))
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { query(source) }
                        Button("查询") { query(source) }
                            .buttonStyle(.bordered)
                            .disabled(draft.wrappedValue.isEmpty || source.fetching)
                    }.controlSize(.large)
                    Text(source.scope == "unknown" ? "仅本次查询 · 不保存密钥 · 作用域未核实" : "仅本次查询 · 不保存密钥")
                        .font(.callout).foregroundStyle(muted)
                }
            }
        }
        .padding(.vertical, 14)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = tray.problem {
                Label(message, systemImage: "exclamationmark.circle").foregroundStyle(danger).padding(.top, 12)
            }
            if let snapshot = tray.snapshot, tray.showingUsage {
                UsageChart(tray: tray, snapshot: snapshot, muted: muted, border: border)
            } else if let snapshot = tray.snapshot {
                ForEach(snapshot.accounts) { account in
                    ForEach(account.sources) { source in
                        if account.id != snapshot.accounts.first?.id || source.id != account.sources.first?.id {
                            Divider().overlay(border)
                        }
                        sourceSection(source, rows: snapshot.dashboard.widgets.filter {
                            $0.account == account.id && $0.source == source.id
                        })
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("TokenTray", systemImage: "chart.bar.xaxis").font(.title3.weight(.semibold))
                Spacer()
                Picker("面板", selection: $tray.showingUsage) {
                    Text("概览").tag(false)
                    Text("用量").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 124)
                Button { tray.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新本机记录")
                    .keyboardShortcut("r", modifiers: [])
                    .help("刷新本机记录 (R)")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider().overlay(border)
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
            .background(tone(0xFFFFFF, 0x1B2336))
            Divider().overlay(border)
            HStack {
                Text("本机记录不区分登录账号").font(.callout).foregroundStyle(muted)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(width: 340).frame(maxHeight: 420)
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(ink)
        .background(tone(0xF8FAFC, 0x0F172A))
    }
}
