import XCTest
@testable import XingxunPad

final class MonitorTests: XCTestCase {
    func testServerStatusWithMissingCounters() throws {
        let response = """
        {"host":"worker","kernel":"6.8","uptime":"176400.12","load":["1.41","0.98","0.87"],
         "serverVersion":"0.1.0","memory":8589934592,"available":null,"disk":null,"diskUsed":null}
        """
        let host = try JSONDecoder().decode(HostStatus.self, from: Data(response.utf8))
        XCTAssertEqual(host.uptimeLabel, "2 天 1 小时")
        XCTAssertEqual(host.average(0), 1.41)
        XCTAssertNil(host.average(3))
        XCTAssertNil(host.available)
        XCTAssertNil(host.disk)
        XCTAssertEqual(monitorBytes(8_589_934_592), "8 GiB")
    }

    func testLinuxCountersAndDeviceSelection() throws {
        let data = """
        100.12 489.00
        Inter-|   Receive                                                |  Transmit
            lo: 4000 0 0 0 0 0 0 0 5000 0 0 0 0 0 0 0
          eth0: 1200 0 0 0 0 0 0 0 1400 0 0 0 0 0 0 0
          ens4: 3100 0 0 0 0 0 0 0 2200 0 0 0 0 0 0 0
        veth33: 9999 0 0 0 0 0 0 0 9999 0 0 0 0 0 0 0
        """
        let first = try XCTUnwrap(TrafficSample.parse(data))
        XCTAssertEqual(first.devices.keys.sorted(), ["ens4", "eth0"])
        XCTAssertEqual(first.totals(device: "").received, 4300)
        XCTAssertEqual(first.totals(device: "ens4").sent, 2200)
        let next = TrafficSample(uptime: first.uptime + 2, devices: [
            "eth0": .init(received: 1300, sent: 1600),
            "ens4": .init(received: 3500, sent: 2800)
        ])
        let rate = try XCTUnwrap(next.rate(since: first, device: ""))
        XCTAssertEqual(rate.download, 250)
        XCTAssertEqual(rate.upload, 400)
        XCTAssertEqual(next.rate(since: first, device: "eth0")?.download, 50)
    }

    func testCounterResetAndClockGapsDiscardHistory() throws {
        XCTAssertNil(TrafficSample.parse("nan 0\neth0: malformed"))
        XCTAssertNil(TrafficSample.parse("90 0\nlo: 1 0 0 0 0 0 0 0 2 0"))
        var history = MonitorHistory.demo
        XCTAssertEqual(history.hosts.count, 13)
        XCTAssertEqual(history.traffic.count, 14)
        history.record(HostStatus.sample(tick: -1))
        XCTAssertEqual(history.hosts.count, 1)
        let baseline = try XCTUnwrap(history.traffic.last)
        history.record(baseline)
        XCTAssertEqual(history.traffic.count, 14)
        let reset = TrafficSample(uptime: baseline.uptime + 5, devices: ["eth0": .init(received: 100, sent: 100)])
        history.record(reset)
        XCTAssertEqual(history.traffic.count, 1)
        let late = TrafficSample(uptime: reset.uptime + 120, devices: reset.devices)
        XCTAssertNil(late.rate(since: reset, device: ""))
        let changed = TrafficSample(uptime: reset.uptime + 3, devices: ["en0": .init(received: 200, sent: 300)])
        XCTAssertNil(changed.rate(since: reset, device: ""))
    }

    func testContainerActionsAndSearch() throws {
        let data = #"{"ID":"ab32","Names":"db","Image":"postgres:16","State":"running","Status":"Up 2 days"}"#
        var container = try JSONDecoder().decode(DockerContainer.self, from: Data(data.utf8))
        XCTAssertEqual(container.actions, [.stop])
        XCTAssertTrue(container.matches("POSTGRES"))
        XCTAssertTrue(container.matches("运行中"))
        XCTAssertFalse(container.matches("redis"))
        container.state = "exited"
        XCTAssertEqual(container.actions, [.start, .remove])
        container.state = "paused"
        XCTAssertEqual(container.actions, [])
        container.state = "dead"
        XCTAssertEqual(container.actions, [.remove])
    }
}
