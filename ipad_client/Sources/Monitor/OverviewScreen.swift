import SwiftUI
import Charts

struct OverviewScreen: View {
    let api: PadAPI?
    let active: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var history: MonitorHistory
    @State private var tick = 0
    @State private var updated = Date()
    @State private var hostError: String?
    @State private var networkError: String?
    @State private var paused = false
    @State private var refreshing = false
    @State private var device = ""

    init(api: PadAPI?, initial: HostStatus?, active: Bool) {
        self.api = api
        self.active = active
        var history = api == nil ? MonitorHistory.demo : MonitorHistory()
        if let initial { history.record(initial) }
        _history = State(initialValue: history)
    }

    private var autoRefresh: Bool { active && phase == .active && !paused }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let columns = width >= 780 && height < width && typeSize <= .xLarge
            let row = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                : AnyLayout(VStackLayout(spacing: 12))
            let plotHeight = columns ? max(112, min(200, (height - 286) * 0.42)) : 148
            ScrollView {
                VStack(spacing: 0) {
                    if let host = history.hosts.last { header(host) }
                    VStack(alignment: .leading, spacing: 12) {
                        if let hostError {
                            Label("无法更新主机状态，请检查 Linux 监控权限。\n\(hostError)", systemImage: "exclamationmark.triangle")
                                .font(.subheadline).foregroundStyle(MacStyle.secondary)
                        }
                        if let host = history.hosts.last {
                            row {
                                loadCard(height: plotHeight, compact: width < 540 || typeSize > .xLarge)
                                resources(host, height: columns ? plotHeight : 114)
                                    .frame(width: columns ? min(490, width * 0.39) : nil)
                            }
                        } else if hostError == nil {
                            ProgressView("正在读取服务器状态…").frame(maxWidth: .infinity).padding()
                        }
                        networkCard(height: columns ? plotHeight * 1.35 : 190, compact: width < 600)
                    }
                    .padding(14).frame(maxWidth: 1280)
                }
            }
            .foregroundStyle(MacStyle.text)
            .background(MacStyle.canvas)
            .refreshable { await refresh() }
        }
        .macWindowToolbar {
            Button(paused ? "恢复采样" : "暂停采样", systemImage: paused ? "play" : "pause") {
                paused.toggle()
            }
            Button("刷新概览", systemImage: "arrow.clockwise") { Task { await refresh() } }
                .disabled(refreshing)
        }
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func header(_ host: HostStatus) -> some View {
        let identity = HStack(spacing: 10) {
            Image(desktop: "overview").resizable().scaledToFit()
                .frame(width: 37, height: 37).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.host).font(.subheadline.weight(.semibold)).foregroundStyle(MacStyle.text).textSelection(.enabled)
                Text("Linux \(host.kernel)").font(.caption).foregroundStyle(MacStyle.secondary)
            }
        }
        let uptime = Label("已运行 \(host.uptimeLabel)", systemImage: "clock")
        let stamp = HStack(spacing: 6) {
            Circle().fill(paused || hostError != nil ? Color.orange : .green).frame(width: 7, height: 7)
            Text(paused ? "采样已暂停" : "更新于 \(updated.formatted(date: .omitted, time: .standard))")
                .monospacedDigit()
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                identity
                Spacer(minLength: 0)
                uptime
                Divider().frame(height: 14)
                stamp
            }
            VStack(alignment: .leading, spacing: 8) {
                identity
                ViewThatFits(in: .horizontal) {
                    HStack { uptime; Spacer(); stamp }
                    VStack(alignment: .leading, spacing: 6) { uptime; stamp }
                }
            }
        }
        .font(.footnote).foregroundStyle(MacStyle.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(MacStyle.surface)
        .overlay(alignment: .bottom) { MacStyle.separator.frame(height: 0.5) }
    }

    private func resources(_ host: HostStatus, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            panelTitle("资源使用", icon: "chart.pie")
            VStack(spacing: 18) {
                UsageMeter(title: "内存", symbol: "memorychip", color: .purple,
                           used: host.available.map { (host.memory ?? 0) - $0 }, total: host.memory)
                UsageMeter(title: "系统盘 /", symbol: "internaldrive", color: .mint,
                           used: host.diskUsed, total: host.disk)
            }
            .frame(minHeight: height)
        }
        .monitorPanel()
    }

    private func networkCard(height: CGFloat, compact: Bool) -> some View {
        let samples = history.traffic
        let rates = zip(samples, samples.dropFirst()).compactMap { previous, current -> (Double, Double, Double)? in
            guard let rate = current.rate(since: previous, device: device) else { return nil }
            return (current.uptime, rate.download, rate.upload)
        }
        let totals = samples.last?.totals(device: device)
        let names = samples.last?.devices.keys.sorted() ?? []
        let series = [
            Trend(name: "下载", color: .accentColor, points: rates.map { ($0.0, $0.1) }),
            Trend(name: "上传", color: .orange, points: rates.map { ($0.0, $0.2) })
        ]
        let count = typeSize.isAccessibilitySize ? 1 : (compact || typeSize > .xLarge ? 2 : 4)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                panelTitle("网络流量", icon: "arrow.up.arrow.down")
                Spacer(minLength: 0)
                Menu {
                    Picker("网卡", selection: $device) {
                        Text("全部网卡").tag("")
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Text(device.isEmpty ? "全部网卡" : device).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2.bold())
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(MacStyle.field, in: RoundedRectangle(cornerRadius: 6))
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                .disabled(names.isEmpty)
            }
            if let networkError {
                Label(networkError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacStyle.secondary).font(.subheadline)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count), spacing: 12) {
                    ForEach(series) { trend in
                        reading(trend.name, trend.points.last.map { monitorBytes($0.value) + "/s" }, color: trend.color)
                    }
                    reading("已接收", totals.map { monitorBytes($0.received) })
                    reading("已发送", totals.map { monitorBytes($0.sent) })
                }
                TrendChart(series: series, bytes: true).frame(height: height)
            }
        }
        .monitorPanel()
    }

    private func reading(_ title: String, _ value: String?, color: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 8, height: 8) }
                Text(title).font(.footnote).foregroundStyle(MacStyle.secondary)
            }
            Text(value ?? "—")
                .font(.headline).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func loadCard(height: CGFloat, compact: Bool) -> some View {
        let colors: [Color] = [.accentColor, .orange, .mint]
        let intervals = [1, 5, 15]
        let series = intervals.indices.map { index in
            Trend(name: "\(intervals[index]) 分钟", color: colors[index], points: history.hosts.compactMap {
                guard let time = $0.seconds, let value = $0.average(index) else { return nil }
                return (time, value)
            })
        }
        let pair = compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 20))
        return VStack(alignment: .leading, spacing: 12) {
            panelTitle("系统负载", icon: "waveform.path.ecg")
            pair {
                TrendChart(series: series, bytes: false).frame(height: height)
                VStack(spacing: 0) {
                    ForEach(series) { trend in
                        HStack(spacing: 6) {
                            Circle().fill(trend.color).frame(width: 8, height: 8)
                            Text(trend.name).foregroundStyle(MacStyle.secondary)
                            Spacer(minLength: 8)
                            Text(trend.points.last?.value.formatted(.number.precision(.fractionLength(2))) ?? "—")
                                .monospacedDigit().fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .font(.subheadline).padding(.vertical, 7)
                        if trend.id != series.last?.id { Divider() }
                    }
                }
                .frame(width: compact ? nil : 132)
            }
        }
        .monitorPanel()
    }

    private func panelTitle(_ title: String, icon: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon).foregroundStyle(Color.accentColor)
        }
        .font(.subheadline.weight(.semibold))
        .frame(minHeight: 22)
    }

    @MainActor
    private func refresh() async {
        guard active && phase == .active && !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        if let api {
            async let host: Void = refreshHost(api)
            async let network: Void = refreshNetwork(api)
            _ = await (host, network)
        } else {
            tick += 1
            history.record(HostStatus.sample(tick: tick))
            history.record(TrafficSample.sample(tick: tick))
            updated = Date()
        }
    }

    @MainActor
    private func refreshHost(_ api: PadAPI) async {
        do {
            let status = try await api.call(["op": "serverstatus"], as: HostStatus.self)
            try Task.checkCancellation()
            history.record(status)
            updated = Date()
            hostError = nil
        } catch {
            if !Task.isCancelled { hostError = error.localizedDescription }
        }
    }

    @MainActor
    private func refreshNetwork(_ api: PadAPI) async {
        struct Probe: Decodable {
            let stdout: String
            let code: Int?
            let timed_out: Bool
        }
        do {
            let reply = try await api.call(["op": "shell", "command": "cat /proc/uptime /proc/net/dev"], as: Probe.self)
            try Task.checkCancellation()
            guard !reply.timed_out, reply.code == 0, reply.stdout.utf8.count < 1_048_576,
                  let sample = TrafficSample.parse(reply.stdout) else {
                networkError = "未读取到可统计的 Linux 网卡，请检查 /proc/net/dev。"
                return
            }
            if sample.devices[device] == nil { device = "" }
            history.record(sample)
            networkError = nil
        } catch {
            if !Task.isCancelled { networkError = "无法更新流量。\n\(error.localizedDescription)" }
        }
    }
}

private extension View {
    func monitorPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 13)
            .background(MacStyle.surface, in: shape)
            .overlay { shape.strokeBorder(MacStyle.separator, lineWidth: 0.75) }
    }
}

private struct UsageMeter: View {
    let title, symbol: String
    let color: Color
    let used, total: Double?

    private var fraction: Double? {
        guard let used, let total, total > 0, used >= 0 else { return nil }
        return min(1, used / total)
    }

    var body: some View {
        let label = Label {
            Text(title).font(.subheadline.weight(.medium))
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        let capacity = Text("\(used.map(monitorBytes) ?? "—") / \(total.map(monitorBytes) ?? "—")")
            .font(.footnote).foregroundStyle(MacStyle.secondary)
        let percent = Text(fraction?.formatted(.percent.precision(.fractionLength(0))) ?? "—")
            .font(.subheadline.weight(.semibold))
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { label; Spacer(minLength: 0); capacity; percent }
                VStack(alignment: .leading, spacing: 4) {
                    HStack { label; Spacer(); percent }
                    capacity
                }
            }
            .monospacedDigit()
            GeometryReader { geometry in
                Capsule().fill(MacStyle.field)
                    .overlay(alignment: .leading) {
                        Capsule().fill(color.gradient).frame(width: geometry.size.width * (fraction ?? 0))
                    }
            }
            .frame(height: 8)
        }
    }
}

private struct Trend: Identifiable {
    var id: String { name }
    let name: String
    let color: Color
    let points: [(time: Double, value: Double)]
}

private struct TrendChart: View {
    let series: [Trend]
    let bytes: Bool

    var body: some View {
        let latest = series.compactMap { $0.points.last?.time }.max() ?? 0
        Chart(series) { trend in
            ForEach(trend.points, id: \.time) { point in
                let time = point.time - latest
                if trend.id == series.first?.id {
                    AreaMark(x: .value("秒", time), y: .value("数值", point.value))
                        .foregroundStyle(.linearGradient(colors: [trend.color.opacity(0.23), trend.color.opacity(0.01)],
                                                         startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                }
                LineMark(x: .value("秒", time), y: .value(trend.name, point.value), series: .value("指标", trend.name))
                    .foregroundStyle(trend.color)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                    .interpolationMethod(.monotone)
                if time == 0 {
                    PointMark(x: .value("秒", time), y: .value(trend.name, point.value))
                        .foregroundStyle(trend.color).symbolSize(22)
                }
            }
        }
        .chartXScale(domain: -60.0...0.0)
        .chartXAxis {
            AxisMarks(values: [-60.0, -30.0, 0.0]) { value in
                let seconds = value.as(Double.self) ?? 0
                AxisValueLabel(anchor: seconds == 0 ? .topTrailing : (seconds == -60 ? .topLeading : .top)) {
                    Text(seconds == 0 ? "最新" : "\(Int(-seconds)) 秒前")
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(dash: [4, 4]))
                AxisValueLabel(anchor: .leading) {
                    if let y = value.as(Double.self) {
                        Text(bytes ? monitorBytes(y) : y.formatted(.number.precision(.fractionLength(0...2))))
                    }
                }
            }
        }
        .overlay {
            if series.allSatisfy({ $0.points.isEmpty }) {
                Text("等待采样…").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
