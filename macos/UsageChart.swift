import Charts
import SwiftUI

struct UsageChart: View {
    enum Kind: String, CaseIterable {
        case bars = "柱状图", line = "折线图", pie = "饼图", models = "模型"
    }

    @ObservedObject var tray: Tray
    let snapshot: Snapshot
    let muted, border: Color
    @State private var highlighted: Int?
    @State private var showPricing = false

    private let colors: [Color] = [.jade, .cacheRead, .tokenOutput, .cacheWrite]

    private func day(_ date: Date) -> String {
        date.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    }

    private func timeline(_ window: Snapshot.Window) -> some View {
        let end = Double(snapshot.generatedAt) / 1000
        let count = window.buckets.count
        let changesOffset = window.period == .today && window.bucketStarts?.first.map {
            TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double($0) / 1000))
                != TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: end))
        } == true
        func time(_ edge: Int, detail: Bool = false) -> String {
            let stamp: Double
            if let starts = window.bucketStarts {
                stamp = edge == count ? end : Double(starts[edge]) / 1000
            } else {
                stamp = end - Double((count - edge) * window.minutesPerBucket * 60)
            }
            let date = Date(timeIntervalSince1970: stamp)
            if window.period == .month { return day(date) }
            let clock = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            if detail, changesOffset {
                return clock + " " + date.formatted(.dateTime.timeZone(.specificName(.short)))
            }
            let hours = window.hours ?? 0
            if hours > 24 && !detail { return day(date) }
            return hours >= 24 ? day(date) + " " + clock : clock
        }
        func interval(_ i: Int) -> String {
            if window.period == .month { return time(i) }
            return "\(time(i, detail: true)) – \(time(i + 1, detail: true))"
        }
        let values = window.buckets
        let peak = values.indices.max(by: { values[$0] < values[$1] }) ?? 0
        let focus = min(highlighted ?? peak, count - 1)
        return VStack(spacing: 8) {
            Chart(values.indices, id: \.self) { i in
                let x = PlottableValue.value("时段", Double(i) + 0.5)
                let value = PlottableValue.value("Token", Double(values[i]))
                if tray.chart == .bars {
                    RectangleMark(xStart: .value("开始", Double(i) + 0.15),
                                  xEnd: .value("结束", Double(i) + 0.85),
                                  yStart: .value("基线", 0.0), yEnd: value)
                        .cornerRadius(2)
                        .foregroundStyle(colors[0].opacity(i == focus ? 1 : 0.72))
                } else {
                    LineMark(x: x, y: value).foregroundStyle(colors[0]).lineStyle(StrokeStyle(lineWidth: 2))
                    PointMark(x: x, y: value).foregroundStyle(colors[0]).symbolSize(i == focus ? 58 : 14)
                }
            }
            .chartXScale(domain: 0...Double(count), range: .plotDimension(padding: 0))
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
                            highlighted = min(Int((point.x - plot.minX) * CGFloat(count) / plot.width), count - 1)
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
                case .right: highlighted = min(count - 1, focus + 1)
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
                if count > 2 && count.isMultiple(of: 2) && window.hours != 24 {
                    Text(time(count / 2))
                    Spacer()
                }
                if window.period != .month || count > 1 { Text(time(count)) }
            }.font(.caption).foregroundStyle(muted).padding(.leading, 28)
            HStack {
                Text(highlighted == nil ? "峰值" : "时段").foregroundStyle(muted)
                Text(interval(focus)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                Text(values[focus].formatted()).fontWeight(.semibold)
            }.font(.callout)
        }.monospacedDigit()
    }

    private func composition(_ window: Snapshot.Window) -> some View {
        let write = window.cacheWrite ?? 0
        let parts = [window.uncached, window.cached, window.output] + (write > 0 ? [write] : [])
        let labels = ["未缓存输入", "缓存读取", "输出", "缓存写入"]
        let shares = parts.map { Double($0) / Double(window.total) }
        return HStack(spacing: 18) {
            Canvas { context, size in
                let radius = size.width / 2
                let center = CGPoint(x: radius, y: radius)
                var start = -90.0
                for i in parts.indices where parts[i] > 0 {
                    let end = start + 360 * shares[i]
                    var sector = Path()
                    sector.addArc(center: center, radius: radius, startAngle: .degrees(start),
                                  endAngle: .degrees(end), clockwise: false)
                    sector.addArc(center: center, radius: radius - 16, startAngle: .degrees(end),
                                  endAngle: .degrees(start), clockwise: true)
                    sector.closeSubpath()
                    context.fill(sector, with: .color(colors[i]))
                    context.stroke(sector, with: .color(.paper), lineWidth: 1.5)
                    start = end
                }
            }.frame(width: 112, height: 112)
                .overlay {
                    if window.total > window.output {
                        let hit = Double(window.cached) / Double(window.total - window.output)
                        VStack(spacing: 2) {
                            Text(hit, format: .percent.precision(.fractionLength(1))).font(.headline)
                            Text("缓存命中率").font(.caption).foregroundStyle(muted)
                        }.accessibilityElement(children: .combine)
                    }
                }
            VStack(alignment: .leading, spacing: write > 0 ? 4 : 10) {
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

    private func price(_ value: String?) -> String {
        guard let value, let amount = Decimal(string: value) else { return "未计价" }
        if amount > 0 && amount < 0.0001 { return "<$0.0001" }
        return "$" + amount.formatted(.number.precision(.fractionLength(2...4)))
    }

    private func pricing(_ window: Snapshot.Window, asOf: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("估价依据").font(.headline)
            Text("逐条采用日志记录的费用。缺少费用时，按模型的输入、缓存读写和输出单价估算。")
            if let asOf { Text("内置 API 单价核对日期 " + asOf) }
            if window.partial == true { Text("费用不完整的模型只统计 Token，不计入合计。") }
            Text("估算仅供比较，实际费用以平台账单为准。")
        }.font(.callout).foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func models(_ window: Snapshot.Window) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text(window.partial == true && window.estimatedUsd != nil ? "已计价部分" : "预估费用")
                Spacer()
                Text(price(window.estimatedUsd)).font(.headline)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(window.models ?? [], id: \.name) { model in
                        let share = Double(model.tokens) / Double(window.total)
                        VStack(spacing: 2) {
                            HStack(spacing: 6) {
                                Text(model.name == "unknown" ? "未知模型" : model.name)
                                    .lineLimit(1).truncationMode(.middle).help(model.name)
                                Spacer(minLength: 0)
                                Text(model.tokens.formatted()).foregroundStyle(muted)
                                Text(share, format: .percent.precision(.fractionLength(1)))
                                if window.estimatedUsd != nil {
                                    Text(model.basis == .unpriced ? "—" : price(model.estimatedUsd))
                                        .frame(minWidth: 62, alignment: .trailing)
                                }
                            }.font(.callout)
                            HStack(spacing: 8) {
                                ProgressView(value: share).tint(colors[0]).accessibilityHidden(true)
                                if let basis = model.basisLabel {
                                    Text(basis).font(.caption).foregroundStyle(muted).frame(width: 62, alignment: .trailing)
                                }
                            }
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }.monospacedDigit()
    }

    var body: some View {
        let sources = snapshot.dashboard.agents
        let usage = sources.first { $0.source == tray.localSource } ?? sources.first
        let periods = usage?.periods ?? []
        let window = periods.first { $0.id == tray.usagePeriod } ?? periods.first
        let fetching = snapshot.dashboard.usageFetching ?? false
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("本机日志", selection: Binding(get: { usage?.source ?? tray.localSource }, set: { tray.localSource = $0 })) {
                    ForEach(sources, id: \.source) { item in
                        Text(item.name).tag(item.source)
                    }
                }.pickerStyle(.menu).labelsHidden().frame(width: 135)
                Spacer(minLength: 2)
                if fetching { ProgressView().controlSize(.small) }
                if let window {
                    Picker("统计时段", selection: Binding(get: { window.id }, set: { tray.usagePeriod = $0 })) {
                        ForEach(periods) { period in Text(period.label).tag(period.id) }
                    }.pickerStyle(.menu).labelsHidden().frame(width: 138)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let window, window.total > 0 {
                    Text(window.total.formatted()).font(.system(size: 24, weight: .semibold))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65).layoutPriority(1)
                    Text("Token").foregroundStyle(muted)
                    Spacer(minLength: 0)
                    Text(window.average).font(.callout).foregroundStyle(muted).monospacedDigit()
                        .multilineTextAlignment(.trailing).minimumScaleFactor(0.8)
                        .help(window.period == nil ? "按完整时段计算，包含无记录的时段" : "从本机零点或月初开始，包含当前未结束的时段和无记录的时段")
                } else { Text("本机用量").font(.title3.weight(.semibold)) }
            }
            HStack {
                Picker("图表类型", selection: $tray.chart) {
                    ForEach(Kind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }.pickerStyle(.segmented).labelsHidden()
                Spacer(minLength: 4)
                Text(tray.chart == .models ? "按用量" : tray.chart == .pie ? "按类型" : window?.bucketLabel ?? "")
                    .font(.callout).foregroundStyle(muted)
            }
            Group {
                if let window, window.total > 0 {
                    if tray.chart == .models && showPricing { pricing(window, asOf: usage?.pricingAsOf) }
                    else if tray.chart == .models { models(window) }
                    else if tray.chart == .pie { composition(window) }
                    else { timeline(window) }
                } else if fetching {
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
                if (window?.total ?? 0) > 0 {
                    if tray.chart == .models {
                        Button {
                            showPricing.toggle()
                        } label: {
                            Label(showPricing ? "返回模型" : "估价依据", systemImage: showPricing ? "chevron.left" : "info.circle")
                        }.buttonStyle(.plain).foregroundStyle(Color.jade)
                    } else {
                        Text(tray.chart == .pie ? "输入与输出构成" : "悬停或用方向键查看")
                    }
                } else if !fetching {
                    switch usage?.error {
                    case "read_error": Text("检查本机日志和缓存目录的访问权限后刷新")
                    case "schema_changed": Text("请检查 TokenTray 是否有兼容当前日志的更新")
                    default: Text("使用 \(usage?.name ?? "对应工具") 后可刷新本机记录")
                    }
                }
                Spacer()
                if let stamp = window?.observedAt {
                    let last = Date(timeIntervalSince1970: Double(stamp) / 1000)
                    if (window?.hours ?? 0) > 24 || window?.period == .month, let first = window?.firstObservedAt {
                        Text("记录 \(day(Date(timeIntervalSince1970: Double(first) / 1000))) – \(day(last))")
                            .help("时段内首末记录日期，部分日期可能没有日志")
                    } else { Text("末次记录 \(last, style: .time)") }
                }
            }.font(.callout).foregroundStyle(muted)
            Label("本机记录不区分登录账号", systemImage: "desktopcomputer")
                .font(.callout).foregroundStyle(muted)
        }
        .padding(.vertical, 16)
        .onChange(of: tray.localSource) { _ in highlighted = nil }
        .onChange(of: tray.usagePeriod) { _ in highlighted = nil }
        .onChange(of: tray.chart) { _ in highlighted = nil; showPricing = false }
    }
}
