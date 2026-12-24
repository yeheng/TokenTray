import Charts
import SwiftUI

struct UsageChart: View {
    enum Kind: String, CaseIterable {
        case bars = "柱状图", line = "折线图", pie = "饼图"
    }

    @ObservedObject var tray: Tray
    let snapshot: Snapshot
    let muted, border: Color
    @Environment(\.colorScheme) private var scheme
    @State private var highlighted: Int?

    private var colors: [Color] {
        scheme == .dark
            ? [Color(red: 0.45, green: 0.68, blue: 1), .mint, .orange]
            : [Color(red: 0.14, green: 0.37, blue: 0.78), .teal, .orange]
    }

    private func time(_ edge: Int) -> String {
        let end = Double(snapshot.generatedAt) / 1000
        let date = Date(timeIntervalSince1970: end - Double((12 - edge) * tray.hours * 300))
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    private func interval(_ i: Int) -> String { "\(time(i)) – \(time(i + 1))" }

    private func timeline(_ window: Snapshot.Window) -> some View {
        let values = window.buckets
        let peak = values.indices.max(by: { values[$0] < values[$1] }) ?? 0
        let focus = highlighted ?? peak
        return VStack(spacing: 8) {
            Chart(values.indices, id: \.self) { i in
                let x = PlottableValue.value("时段", Double(i) + 0.5)
                let value = PlottableValue.value("Token", Double(values[i]))
                if tray.chart == .bars {
                    RectangleMark(xStart: .value("开始", Double(i) + 0.15),
                                  xEnd: .value("结束", Double(i) + 0.85),
                                  yStart: .value("基线", 0.0), yEnd: value)
                        .cornerRadius(3)
                        .foregroundStyle(colors[0].opacity(i == focus ? 1 : 0.63))
                } else {
                    LineMark(x: x, y: value).foregroundStyle(colors[0]).lineStyle(StrokeStyle(lineWidth: 2))
                    PointMark(x: x, y: value).foregroundStyle(colors[0]).symbolSize(i == focus ? 58 : 14)
                }
            }
            .chartXScale(domain: 0...12, range: .plotDimension(padding: 0))
            .chartYScale(domain: 0...Double(values[peak]))
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: [0, Double(values[peak]) / 2, Double(values[peak])]) { value in
                    AxisGridLine().foregroundStyle(border)
                    AxisValueLabel {
                        if let n = value.as(Double.self) {
                            Text(n.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))).foregroundStyle(muted)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    let plot = geo[proxy.plotAreaFrame]
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        if case .active(let point) = phase, plot.contains(point) {
                            highlighted = min(Int((point.x - plot.minX) * 12 / plot.width), 11)
                        } else {
                            highlighted = nil
                        }
                    }
                }
            }
            .focusable()
            .onMoveCommand { direction in
                switch direction {
                case .left: highlighted = max(0, focus - 1)
                case .right: highlighted = min(11, focus + 1)
                default: break
                }
            }
            .accessibilityRepresentation {
                ForEach(values.indices, id: \.self) { i in
                    Text("\(interval(i))，\(values[i]) Token")
                }
            }
            HStack {
                Text(time(0))
                Spacer()
                Text(time(6))
                Spacer()
                Text(time(12))
            }.font(.caption).foregroundStyle(muted).padding(.leading, 28)
            HStack {
                Text(highlighted == nil ? "峰值" : "时段").foregroundStyle(muted)
                Text(interval(focus))
                Spacer()
                Text(values[focus].formatted()).fontWeight(.semibold)
            }.font(.callout)
        }.monospacedDigit()
    }

    private func composition(_ window: Snapshot.Window) -> some View {
        let parts = [window.uncached, window.cached, window.output]
        let labels = ["未缓存输入", "缓存输入", "输出"]
        let shares = parts.map { Double($0) / Double(window.total) }
        return HStack(spacing: 18) {
            Canvas { context, size in
                let radius = size.width / 2
                let center = CGPoint(x: radius, y: radius)
                var start = -90.0
                for i in parts.indices where parts[i] > 0 {
                    let end = start + 360 * shares[i]
                    var sector = Path()
                    sector.move(to: center)
                    sector.addArc(center: center, radius: radius, startAngle: .degrees(start),
                                  endAngle: .degrees(end), clockwise: false)
                    sector.closeSubpath()
                    context.fill(sector, with: .color(colors[i]))
                    start = end
                }
            }.frame(width: 112, height: 112).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(parts.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(colors[i]).frame(width: 8, height: 8)
                            Text(labels[i])
                            Spacer()
                            Text(shares[i], format: .percent.precision(.fractionLength(1)))
                        }.font(.callout).foregroundStyle(muted)
                        Text(parts[i].formatted()).fontWeight(.semibold).padding(.leading, 14)
                    }.accessibilityElement(children: .combine)
                }
            }
        }.monospacedDigit()
    }

    var body: some View {
        let usage = snapshot.dashboard.tokenUsage
        let window = usage?.windows.first { $0.hours == tray.hours }
        let source = snapshot.accounts.flatMap(\.sources).first { $0.id == "codex-rollout" }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(source?.label ?? "Codex · 本机日志", systemImage: "terminal").font(.headline)
                Spacer()
                if source?.fetching == true { ProgressView().controlSize(.small) }
                Picker("最近", selection: $tray.hours) {
                    Text("1 小时").tag(1)
                    Text("3 小时").tag(3)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 138)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("最近 \(tray.hours) 小时").foregroundStyle(muted)
                Spacer()
                if let window, window.total > 0 {
                    Text(window.total.formatted()).font(.title2.weight(.semibold)).monospacedDigit()
                    Text("Token").foregroundStyle(muted)
                }
            }
            HStack {
                Picker("图表类型", selection: $tray.chart) {
                    ForEach(Kind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }.pickerStyle(.segmented).labelsHidden()
                Spacer(minLength: 4)
                Text(tray.chart == .pie ? "按类型" : "每 \(tray.hours * 5) 分钟")
                    .font(.callout).foregroundStyle(muted)
            }
            Group {
                if let window, window.total > 0 {
                    if tray.chart == .pie { composition(window) }
                    else { timeline(window) }
                } else if source?.fetching == true {
                    ProgressView("读取本机记录…").controlSize(.small)
                } else {
                    let error = usage?.error
                    let message = error == "read_error" ? "无法读取本机日志"
                        : error == "schema_changed" ? "Token 记录格式异常，已隐藏统计"
                        : "此时段没有 Token 使用记录"
                    Label(message, systemImage: "chart.bar.xaxis").foregroundStyle(muted)
                }
            }.frame(maxWidth: .infinity).frame(height: 148)
            Divider().overlay(border)
            HStack {
                if let window, window.total > 0 {
                    Text(tray.chart == .pie ? "输入与输出构成" : "悬停或用方向键查看")
                } else if source?.fetching != true {
                    switch usage?.error {
                    case "read_error": Text("检查 ~/.codex/sessions 的读取权限后刷新")
                    case "schema_changed": Text("请检查 TokenTray 是否有兼容当前日志的更新")
                    default: Text("使用 Codex 后可刷新本机记录")
                    }
                }
                Spacer()
                if let stamp = window?.observedAt {
                    Text("末次记录 \(Date(timeIntervalSince1970: Double(stamp) / 1000), style: .time)")
                }
            }.font(.callout).foregroundStyle(muted)
        }
        .padding(.vertical, 14)
        .onChange(of: tray.hours) { _ in highlighted = nil }
        .onChange(of: tray.chart) { _ in highlighted = nil }
    }
}
