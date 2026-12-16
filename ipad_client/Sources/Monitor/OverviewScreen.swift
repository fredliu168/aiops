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
            let wide = width >= 720 && !typeSize.isAccessibilitySize
            let row = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                : AnyLayout(VStackLayout(spacing: 16))
            let charts = geometry.size.height >= 1000 && geometry.size.height > width
                ? AnyLayout(VStackLayout(spacing: 16)) : row
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let host = history.hosts.last {
                        header(host)
                        row {
                            UsageCard(title: "内存", symbol: "memorychip", color: .accentColor,
                                      used: host.available.map { (host.memory ?? 0) - $0 }, total: host.memory)
                            UsageCard(title: "系统盘 /", symbol: "internaldrive", color: .indigo,
                                      used: host.diskUsed, total: host.disk)
                        }
                    }
                    if let hostError {
                        Label("无法更新主机状态，请检查 Linux 监控权限。\n\(hostError)", systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if history.hosts.isEmpty && hostError == nil {
                        ProgressView("正在读取服务器状态…").frame(maxWidth: .infinity).padding()
                    }
                    charts {
                        networkCard
                        if !history.hosts.isEmpty { loadCard }
                    }
                }
                .padding(width < 540 ? 14 : 24)
                .frame(maxWidth: 1280)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .refreshable { await refresh() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(paused ? "恢复采样" : "暂停采样", systemImage: paused ? "play" : "pause") {
                    paused.toggle()
                }
                Button("刷新概览", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(refreshing)
            }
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) { identity(host); Spacer(); uptime(host) }
            VStack(alignment: .leading, spacing: 16) { identity(host); uptime(host) }
        }
        .padding(.bottom, 6)
    }

    private func identity(_ host: HostStatus) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "server.rack")
                .font(.title2.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 15))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.host).font(.title2.bold()).textSelection(.enabled)
                Text("Linux \(host.kernel)").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func uptime(_ host: HostStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("已运行 \(host.uptimeLabel)", systemImage: "clock").font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                Circle().fill(paused || hostError != nil ? Color.orange : Color.green).frame(width: 7, height: 7)
                Text(paused ? "采样已暂停" : "更新于 \(updated.formatted(date: .omitted, time: .standard))")
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private var networkCard: some View {
        let samples = history.traffic
        let rates = zip(samples, samples.dropFirst()).compactMap { previous, current -> (Double, Double, Double)? in
            guard let rate = current.rate(since: previous, device: device) else { return nil }
            return (current.uptime, rate.download, rate.upload)
        }
        let totals = samples.last?.totals(device: device)
        let names = samples.last?.devices.keys.sorted() ?? []
        return VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("网络流量", systemImage: "arrow.up.arrow.down").font(.headline)
                Spacer()
                Menu {
                    Picker("网卡", selection: $device) {
                        Text("全部网卡").tag("")
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(device.isEmpty ? "全部网卡" : device).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .font(.subheadline)
                }
                .disabled(names.isEmpty)
            }
            if let networkError {
                Label(networkError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary).font(.subheadline)
            } else {
                TrendChart(series: [
                    Trend(name: "下载", color: .accentColor, points: rates.map { ($0.0, $0.1) }),
                    Trend(name: "上传", color: .indigo, points: rates.map { ($0.0, $0.2) })
                ], bytes: true)
                if let totals {
                    ViewThatFits(in: .horizontal) {
                        HStack { Text("已接收 \(monitorBytes(totals.received))"); Spacer(); Text("已发送 \(monitorBytes(totals.sent))") }
                        VStack(alignment: .leading) { Text("已接收 \(monitorBytes(totals.received))"); Text("已发送 \(monitorBytes(totals.sent))") }
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .panel()
    }

    private var loadCard: some View {
        let colors: [Color] = [.blue, .orange, .purple]
        let intervals = [1, 5, 15]
        let series = intervals.indices.map { index in
            Trend(name: "\(intervals[index]) 分钟", color: colors[index], points: history.hosts.compactMap {
                guard let time = $0.seconds, let value = $0.average(index) else { return nil }
                return (time, value)
            })
        }
        return VStack(alignment: .leading, spacing: 18) {
            Label("系统负载", systemImage: "waveform.path.ecg").font(.headline)
            TrendChart(series: series, bytes: false)
            Text("内核负载均值").font(.footnote).foregroundStyle(.secondary)
        }
        .panel()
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
    func panel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct UsageCard: View {
    let title, symbol: String
    let color: Color
    let used, total: Double?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Label(title, systemImage: symbol).font(.headline)
                Text(used.map(monitorBytes) ?? "—")
                    .font(.title.bold()).monospacedDigit().minimumScaleFactor(0.72)
                Text("共 \(total.map(monitorBytes) ?? "—")")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let used, let total, total > 0, used >= 0 {
                let ratio = min(1, used / total)
                ZStack {
                    Circle().stroke(color.opacity(0.12), lineWidth: 9)
                    Circle().trim(from: 0, to: ratio)
                        .stroke(color.gradient, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(ratio.formatted(.percent.precision(.fractionLength(0))))
                        .font(.title3.bold()).minimumScaleFactor(0.65).lineLimit(1).foregroundStyle(color)
                }
                .frame(width: 78, height: 78).padding(5)
            }
        }
        .panel()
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

    private func readout(_ trend: Trend) -> String {
        guard let value = trend.points.last?.value else { return "—" }
        return bytes ? monitorBytes(value) + "/s" : value.formatted(.number.precision(.fractionLength(2)))
    }

    var body: some View {
        let latest = series.compactMap { $0.points.last?.time }.max() ?? 0
        HStack(spacing: 10) {
            ForEach(series) { trend in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(trend.color).frame(width: 8, height: 8)
                        Text(trend.name).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(readout(trend)).font(.title3.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .interpolationMethod(.monotone)
                if time == 0 {
                    PointMark(x: .value("秒", time), y: .value(trend.name, point.value))
                        .foregroundStyle(trend.color).symbolSize(35)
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
        .frame(height: 164)
        .overlay {
            if series.allSatisfy({ $0.points.isEmpty }) {
                Text("等待采样…").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
