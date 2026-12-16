import Foundation

struct HostStatus: Decodable {
    let serverVersion: String?
    let host: String
    let kernel: String
    let uptime: String
    let load: [String]
    let memory, available, disk, diskUsed: Double?

    var seconds: Double? {
        guard let value = Double(uptime), value.isFinite, value >= 0, value < Double(Int.max) else { return nil }
        return value
    }

    var uptimeLabel: String {
        guard let seconds else { return "—" }
        let minutes = Int(seconds) / 60
        if minutes >= 1440 { return "\(minutes / 1440) 天 \(minutes / 60 % 24) 小时" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    func average(_ index: Int) -> Double? {
        guard load.indices.contains(index), let value = Double(load[index]), value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }

    static let demo = HostStatus.sample(tick: 0)

    static func sample(tick: Int) -> HostStatus {
        let time = Double(tick)
        let one = 1.45 + sin(time * 0.65) * 0.52 + cos(time * 1.36) * 0.35
        let five = 1.16 + cos(time * 0.5) * 0.2
        let fifteen = 0.89 + sin(time * 0.23) * 0.08
        return HostStatus(
            serverVersion: nil, host: "edge-shanghai-01", kernel: "6.8.0-52-generic",
            uptime: String(21 * 86400 + tick * 5), load: [one, five, fifteen].map { String($0) },
            memory: 8_589_934_592, available: 3_221_225_472, disk: 107_374_182_400, diskUsed: 34_359_738_368
        )
    }
}

struct TrafficSample {
    struct Counters {
        let received, sent: UInt64
    }

    let uptime: Double
    let devices: [String: Counters]

    static func parse(_ output: String) -> TrafficSample? {
        var lines = output.split(whereSeparator: \.isNewline).makeIterator()
        guard let first = lines.next()?.split(whereSeparator: \.isWhitespace).first,
              let uptime = Double(first), uptime.isFinite, uptime >= 0 else { return nil }

        let virtual = ["veth", "docker", "virbr", "cni", "flannel", "lxc", "kube",
                       "tap", "tun", "utun", "wg", "zt", "br-"]
        var devices = [String: Counters]()
        for line in lines {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "lo", !virtual.contains(where: name.hasPrefix) else { continue }
            let fields = line[line.index(after: separator)...].split(whereSeparator: \.isWhitespace)
            guard fields.count >= 10, let received = UInt64(fields[0]), let sent = UInt64(fields[8]) else {
                continue
            }
            devices[name] = Counters(received: received, sent: sent)
        }
        return devices.isEmpty ? nil : TrafficSample(uptime: uptime, devices: devices)
    }

    func totals(device: String) -> (received: Double, sent: Double) {
        var received = 0.0, sent = 0.0
        for (key, value) in devices where device.isEmpty || key == device {
            received += Double(value.received)
            sent += Double(value.sent)
        }
        return (received, sent)
    }

    // Use the server clock. Rebuild the baseline on reboot, counter reset or an interface change.
    func rate(since previous: Self, device: String) -> (download: Double, upload: Double)? {
        let seconds = uptime - previous.uptime
        guard (0.5...15).contains(seconds), devices.keys == previous.devices.keys else { return nil }
        var download = 0.0, upload = 0.0
        for (name, current) in devices {
            guard let old = previous.devices[name], current.received >= old.received, current.sent >= old.sent else {
                return nil
            }
            if device.isEmpty || name == device {
                download += Double(current.received - old.received)
                upload += Double(current.sent - old.sent)
            }
        }
        return (download / seconds, upload / seconds)
    }

    static func sample(tick: Int) -> TrafficSample {
        let time = Double(tick)
        // Counter deltas stay positive and vary at each five-second sample.
        let rx = 8_724_152_320 + time * 5_100_000 + 3_300_000 * sin(time * 1.4)
        let tx = 2_308_544_921 + time * 1_950_000 + 1_600_000 * cos(time * 1.1)
        return TrafficSample(
            uptime: 21 * 86400 + time * 5,
            devices: ["eth0": Counters(received: UInt64(rx), sent: UInt64(tx))]
        )
    }
}

struct MonitorHistory {
    private(set) var hosts: [HostStatus] = []
    private(set) var traffic: [TrafficSample] = []

    mutating func record(_ status: HostStatus) {
        if let now = status.seconds {
            if let last = hosts.last?.seconds, now < last || now - last > 15 {
                hosts.removeAll()
            }
            hosts.removeAll {
                guard let t = $0.seconds else { return true }
                return !(0.5...60).contains(now - t)
            }
        } else {
            hosts.removeAll()
        }
        hosts.append(status)
    }

    mutating func record(_ sample: TrafficSample) {
        if let previous = traffic.last {
            let delta = sample.uptime - previous.uptime
            if delta >= 0 && delta < 0.5 { return }
            if sample.rate(since: previous, device: "") == nil { traffic.removeAll() }
        }
        traffic.append(sample)
        // Keep the extra baseline for the oldest visible data point.
        while traffic.count > 2 && sample.uptime - traffic[1].uptime > 60 { traffic.removeFirst() }
    }

    static let demo: MonitorHistory = {
        var result = MonitorHistory()
        for tick in -13...0 {
            result.record(HostStatus.sample(tick: tick))
            result.record(TrafficSample.sample(tick: tick))
        }
        return result
    }()
}

func monitorBytes(_ bytes: Double) -> String {
    guard bytes.isFinite, bytes >= 0 else { return "—" }
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
    var value = bytes, index = 0
    while value >= 1024 && index + 1 < units.count {
        value /= 1024
        index += 1
    }
    return value.formatted(.number.precision(.fractionLength(0...(value < 10 ? 2 : 1)))) + " " + units[index]
}
