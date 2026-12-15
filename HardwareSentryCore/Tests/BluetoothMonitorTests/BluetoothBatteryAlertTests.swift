import Foundation
import SentryTestSupport
import SignalCore
import SentryContract
import Testing
@testable import BluetoothMonitor

actor ScriptedBatterySource: BluetoothBatterySource {
    private var next: [BluetoothBatteryReading] = []
    func set(_ readings: [BluetoothBatteryReading]) { next = readings }
    func readings() async -> [BluetoothBatteryReading] { next }
}

@Suite("Bluetooth battery levels")
struct BluetoothBatteryAlertTests {
    @Test("thresholds are kept in descending order whatever is stored")
    func thresholdsAreOrdered() {
        #expect(BatteryThresholds() == BatteryThresholds(yellow: 25, orange: 10, red: 5))
        let crossed = BatteryThresholds(yellow: 10, orange: 20, red: 30)
        #expect(crossed.yellow > crossed.orange && crossed.orange > crossed.red)
        let wild = BatteryThresholds(yellow: 500, orange: -4, red: 0)
        #expect(wild.yellow <= 99 && wild.red >= 1 && wild.yellow > wild.orange && wild.orange > wild.red)
    }

    @Test("a falling battery speaks once for each level crossed, then stays quiet")
    func fallingSequence() {
        var tracker = BatteryAlertTracker()
        let t = BatteryThresholds()
        #expect(tracker.update(device: "Mouse", percent: 60, thresholds: t) == nil)
        #expect(tracker.update(device: "Mouse", percent: 25, thresholds: t) == .yellow)
        #expect(tracker.update(device: "Mouse", percent: 24, thresholds: t) == nil)
        #expect(tracker.update(device: "Mouse", percent: 10, thresholds: t) == .orange)
        #expect(tracker.update(device: "Mouse", percent: 5, thresholds: t) == .red)
        #expect(tracker.update(device: "Mouse", percent: 4, thresholds: t) == nil)
    }

    @Test("a reading that skips straight to a deeper level announces that level once")
    func skipsToDeeperLevel() {
        var tracker = BatteryAlertTracker()
        #expect(tracker.update(device: "Keyboard", percent: 4, thresholds: .standard) == .red)
        #expect(tracker.update(device: "Keyboard", percent: 3, thresholds: .standard) == nil)
    }

    @Test("charging back above a level re-arms it, but jitter around the line does not")
    func rearms() {
        var tracker = BatteryAlertTracker()
        let t = BatteryThresholds()
        #expect(tracker.update(device: "Mouse", percent: 9, thresholds: t) == .orange)
        // 11 is above orange's line but inside the margin: still held.
        #expect(tracker.update(device: "Mouse", percent: 11, thresholds: t) == nil)
        #expect(tracker.update(device: "Mouse", percent: 9, thresholds: t) == nil)
        // Well clear of it, then down again.
        #expect(tracker.update(device: "Mouse", percent: 80, thresholds: t) == nil)
        #expect(tracker.update(device: "Mouse", percent: 24, thresholds: t) == .yellow)
    }

    @Test("a level repeats after its own timer while the device stays there, and 0 says it once")
    func repeats() {
        var tracker = BatteryAlertTracker()
        let t = BatteryThresholds(repeatMinutes: BatteryRepeatMinutes(yellow: 0, orange: 30, red: 10))
        let start = Date(timeIntervalSince1970: 1_000_000)
        func at(_ min: Double) -> Date { start.addingTimeInterval(min * 60) }

        // Yellow: said once, never repeated.
        #expect(tracker.update(device: "M", percent: 20, thresholds: t, now: at(0)) == .yellow)
        #expect(tracker.update(device: "M", percent: 20, thresholds: t, now: at(600)) == nil)
        // Orange: every 30 minutes.
        #expect(tracker.update(device: "M", percent: 9, thresholds: t, now: at(601)) == .orange)
        #expect(tracker.update(device: "M", percent: 9, thresholds: t, now: at(620)) == nil)
        #expect(tracker.update(device: "M", percent: 9, thresholds: t, now: at(631)) == .orange)
        // Red: every 10, and reaching it speaks at once.
        #expect(tracker.update(device: "M", percent: 4, thresholds: t, now: at(632)) == .red)
        #expect(tracker.update(device: "M", percent: 4, thresholds: t, now: at(640)) == nil)
        #expect(tracker.update(device: "M", percent: 4, thresholds: t, now: at(643)) == .red)
    }

    @Test("repeat times are held to 0 … 24 hours")
    func repeatClamp() {
        let r = BatteryRepeatMinutes(yellow: -5, orange: 99_999, red: 10)
        #expect(r.yellow == 0 && r.orange == 1440 && r.red == 10)
        #expect(BatteryRepeatMinutes.standard == BatteryRepeatMinutes(yellow: 60, orange: 30, red: 10))
    }

    @Test("two devices are tracked independently")
    func perDevice() {
        var tracker = BatteryAlertTracker()
        #expect(tracker.update(device: "A", percent: 20, thresholds: .standard) == .yellow)
        #expect(tracker.update(device: "B", percent: 20, thresholds: .standard) == .yellow)
    }

    @Test("the monitor announces a crossing on the level's own event, styled by level")
    func monitorAnnounces() async {
        let delivery = CollectingDelivery()
        let dispatcher = NotificationDispatcher(delivery: delivery)
        let source = ScriptedBatterySource()
        let monitor = BluetoothMonitor(
            source: ScriptedBluetoothSource(script: []),
            context: MonitorContext(dispatcher: dispatcher, category: BluetoothMonitor.category),
            batterySource: source,
            batteryThresholds: BatteryThresholds(yellow: 30, orange: 15, red: 6)
        )
        await source.set([.init(name: "Magic Mouse", percent: 28, kind: .mouse)])
        await monitor.checkBatteries()
        await source.set([.init(name: "Magic Mouse", percent: 14, kind: .mouse)])
        await monitor.checkBatteries()
        await source.set([.init(name: "Magic Mouse", percent: 5, kind: .mouse)])
        await monitor.checkBatteries()
        await settle()

        let events = await delivery.events
        #expect(events.map(\.name) == ["BluetoothBatteryYellow", "BluetoothBatteryOrange", "BluetoothBatteryRed"])
        #expect(events.allSatisfy { $0.subject == "Magic Mouse" })
        #expect(events[0].iconBadge == .warning)
        #expect(events[2].iconBadge == .critical)
        #expect(events[1].body.contains("14%"))
    }

    @Test("simulating a percentage raises the notice for its level, and nothing above yellow")
    func simulate() async {
        let delivery = CollectingDelivery()
        let dispatcher = NotificationDispatcher(delivery: delivery)
        let monitor = BluetoothMonitor(
            source: ScriptedBluetoothSource(script: []),
            context: MonitorContext(dispatcher: dispatcher, category: BluetoothMonitor.category),
            batteryThresholds: BatteryThresholds(yellow: 30, orange: 15, red: 6)
        )
        await monitor.simulateBattery(percent: 50)
        await monitor.simulateBattery(percent: 25)
        await monitor.simulateBattery(percent: 12)
        await monitor.simulateBattery(percent: 3)
        await settle()
        let events = await delivery.events
        #expect(events.map(\.name) == ["BluetoothBatteryYellow", "BluetoothBatteryOrange", "BluetoothBatteryRed"])
    }

    @Test("the three levels are listed as events and on by default")
    func listed() {
        let names = Set(BluetoothMonitor.events.map(\.name))
        #expect(names.isSuperset(of: ["BluetoothBatteryYellow", "BluetoothBatteryOrange", "BluetoothBatteryRed"]))
        let battery = BluetoothMonitor.events.filter { $0.name.hasPrefix("BluetoothBattery") }
        #expect(battery.allSatisfy { $0.enabledByDefault })
    }

    @Test("colours default to yellow, orange and red, and a malformed one falls back")
    func colours() {
        let std = BatteryLevelColors.standard
        #expect(std.yellow != std.orange && std.orange != std.red)
        let bad = BatteryLevelColors(yellow: [2, -1, 0.5], orange: [1], red: [])
        #expect(bad.yellow == [1, 0, 0.5])
        #expect(bad.orange == std.orange && bad.red == std.red)
    }

    @Test("the notice picture is drawn for every device kind and level")
    func iconDrawn() throws {
        for kind in BluetoothDeviceKind.allCases {
            for level in BatteryLevel.allCases {
                let data = BatteryNoticeIcon.data(
                    baseAsset: kind.iconBaseName, level: level, percent: 12,
                    color: BatteryLevelColors.standard.components(for: level), bundle: .module
                )
                #expect(data != nil, "\(kind) \(level)")
                if let out = ProcessInfo.processInfo.environment["HS_ICON_OUT"], let data {
                    try data.write(to: URL(fileURLWithPath: "\(out)/\(kind)-\(level).png"))
                }
            }
        }
        #expect(BatteryNoticeIcon.data(baseAsset: "Bluetooth-Module", level: .red, percent: 3,
                color: BatteryLevelColors.standard.red, bundle: .module) != nil)
    }

    @Test("a device with its own percentages is judged by them, the rest by the global ones")
    func ownPercentagesPerDevice() {
        let t = BatteryThresholds(devices: ["Mouse": [40, 20, 10]])
        let mouse = t.resolved(for: "Mouse")
        #expect((mouse.yellow, mouse.orange, mouse.red) == (40, 20, 10))
        #expect(mouse.colors == t.colors && mouse.repeatMinutes == t.repeatMinutes)
        #expect(t.resolved(for: "Keyboard") == t)
        // a bad stored list is ignored, and a disordered one is straightened
        #expect(BatteryThresholds(devices: ["X": [1]]).resolved(for: "X").yellow == 25)
        let bad = BatteryThresholds(devices: ["X": [5, 9, 30]]).resolved(for: "X")
        #expect(bad.yellow > bad.orange && bad.orange > bad.red)
    }

    @Test("earbuds give one reading per part that answered, each named by its part")
    func earbudParts() {
        let r = SystemBluetoothBatterySource.readings(
            name: "AirPods", multipart: .init(left: 80, right: nil, enclosure: 40), kind: .headphones)
        #expect(r.map(\.name) == ["AirPods \u{2014} Left", "AirPods \u{2014} Case"])
        #expect(r.map(\.percent) == [80, 40])
        #expect(SystemBluetoothBatterySource.readings(name: "X", multipart: .init(), kind: nil).isEmpty)
    }

    @Test("a sweep announces Warning, Alert and Critical for a named device by its own levels")
    func sweep() async {
        let delivery = CollectingDelivery()
        let dispatcher = NotificationDispatcher(delivery: delivery)
        let monitor = BluetoothMonitor(
            source: ScriptedBluetoothSource(script: []),
            context: MonitorContext(dispatcher: dispatcher, category: BluetoothMonitor.category),
            batteryThresholds: BatteryThresholds(devices: ["Mouse": [40, 20, 10]])
        )
        await monitor.simulateBatterySweep(device: "Mouse", kind: "mouse", pause: .milliseconds(1))
        await settle()
        let events = await delivery.events
        #expect(events.map(\.name) == ["BluetoothBatteryYellow", "BluetoothBatteryOrange", "BluetoothBatteryRed"])
        #expect(events.allSatisfy { $0.subject.replacingOccurrences(of: "\u{200B}", with: "") == "Mouse" })
    }
}
