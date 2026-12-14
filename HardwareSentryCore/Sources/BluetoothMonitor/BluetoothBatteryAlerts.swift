import Foundation
import AppKit
import IOBluetooth
import SentryContract
import SignalCore

/// The three battery levels a device is warned about, and the percentage each starts at.
///
/// Yellow, orange, red: each is "this percentage or lower". The figures are the user's, and
/// the initializer keeps them usable whatever was stored: each is held to 1–99 and the three
/// are forced into strictly descending order (yellow above orange above red), so a bad value
/// cannot make a lower level fire before a higher one.
public struct BatteryThresholds: Sendable, Equatable {
    public let yellow: Int
    public let orange: Int
    public let red: Int
    /// The colour each level is drawn in, so a notice reads at a glance.
    public let colors: BatteryLevelColors
    /// Minutes between repeats of a level's notice while the device stays at it; 0 says it once.
    public let repeatMinutes: BatteryRepeatMinutes

    public static let standard = BatteryThresholds()

    public init(yellow: Int = 25, orange: Int = 10, red: Int = 5, colors: BatteryLevelColors = .standard, repeatMinutes: BatteryRepeatMinutes = .standard) {
        self.colors = colors
        self.repeatMinutes = repeatMinutes
        let y = min(99, max(3, yellow))
        let o = min(y - 1, max(2, orange))
        let r = min(o - 1, max(1, red))
        self.yellow = y
        self.orange = o
        self.red = r
    }

    func percent(for level: BatteryLevel) -> Int {
        switch level {
        case .yellow: return yellow
        case .orange: return orange
        case .red: return red
        }
    }
}

/// How often each level's notice is repeated while the battery stays at that level.
public struct BatteryRepeatMinutes: Sendable, Equatable {
    public let yellow: Int
    public let orange: Int
    public let red: Int

    /// Hourly, every half hour, every ten minutes: the lower the battery, the more insistent.
    public static let standard = BatteryRepeatMinutes(yellow: 60, orange: 30, red: 10)

    /// Held to 0 (once only) … 24 hours.
    public init(yellow: Int, orange: Int, red: Int) {
        func clamp(_ v: Int) -> Int { min(1440, max(0, v)) }
        self.yellow = clamp(yellow)
        self.orange = clamp(orange)
        self.red = clamp(red)
    }

    func minutes(for level: BatteryLevel) -> Int {
        switch level {
        case .yellow: return yellow
        case .orange: return orange
        case .red: return red
        }
    }
}

/// The colour of each of the three levels, as sRGB components in 0…1.
public struct BatteryLevelColors: Sendable, Equatable {
    public var yellow: [Double]
    public var orange: [Double]
    public var red: [Double]

    public static let standard = BatteryLevelColors(
        yellow: [1.0, 0.80, 0.0], orange: [1.0, 0.55, 0.0], red: [1.0, 0.23, 0.19]
    )

    public init(yellow: [Double], orange: [Double], red: [Double]) {
        self.yellow = Self.valid(yellow) ?? Self.standard.yellow
        self.orange = Self.valid(orange) ?? Self.standard.orange
        self.red = Self.valid(red) ?? Self.standard.red
    }

    func components(for level: BatteryLevel) -> [Double] {
        switch level {
        case .yellow: return yellow
        case .orange: return orange
        case .red: return red
        }
    }

    private static func valid(_ c: [Double]) -> [Double]? {
        c.count == 3 ? c.map { min(1, max(0, $0)) } : nil
    }
}

/// Draws the notice's picture: the device, with a battery mark in the level's colour.
enum BatteryNoticeIcon {
    /// PNG data, or nil when the device picture cannot be read (the caller then falls back to the plain asset).
    static func data(baseAsset: String, level: BatteryLevel, percent: Int, color rgb: [Double], bundle: Bundle) -> Data? {
        guard let url = bundle.url(forResource: baseAsset, withExtension: "png"),
              let base = NSImage(contentsOf: url) else { return nil }
        let side: CGFloat = 512
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        base.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        let color = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        let d: CGFloat = 230
        let badge = NSRect(x: side - d - 6, y: 6, width: d, height: d)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: badge.insetBy(dx: -10, dy: -10)).fill()
        color.setFill()
        NSBezierPath(ovalIn: badge).fill()
        let name = percent <= 10 ? "battery.0percent" : percent <= 35 ? "battery.25percent" : "battery.50percent"
        if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 120, weight: .bold)) {
            let tinted = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let w = d * 0.72
            let h = w * symbol.size.height / symbol.size.width
            tinted.draw(in: NSRect(x: badge.midX - w / 2, y: badge.midY - h / 2, width: w, height: h))
        }
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// One of the three levels. Ordered by severity, so a deeper one compares greater.
public enum BatteryLevel: Int, Sendable, Comparable, CaseIterable {
    case yellow = 1, orange, red

    public static func < (lhs: BatteryLevel, rhs: BatteryLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    var event: BluetoothEvent {
        switch self {
        case .yellow: return .batteryYellow
        case .orange: return .batteryOrange
        case .red: return .batteryRed
        }
    }

    var settingsTitle: String {
        switch self {
        case .yellow: return "Battery low — yellow level"
        case .orange: return "Battery low — orange level"
        case .red: return "Battery low — red level"
        }
    }

    var shortName: String {
        switch self {
        case .yellow: return "Yellow"
        case .orange: return "Orange"
        case .red: return "Red"
        }
    }

    var badge: IconBadge { self == .red ? .critical : .warning }
    var priority: NotificationEvent.Priority { self == .red ? .high : .normal }
}

/// Decides, per device, when a falling battery has crossed into a new level.
///
/// Speaks once for each level crossed going down — 25, then 10, then 5 — and not again while the
/// device stays there. A device that charges back above a level (plus a small margin, so a reading
/// that jitters around the line does not repeat itself) is armed again for the next time.
struct BatteryAlertTracker: Sendable {
    /// Points above a threshold a device must climb before that level can fire again.
    static let rearmMargin = 3

    private var announced: [String: BatteryLevel] = [:]
    private var announcedAt: [String: Date] = [:]

    /// The level to announce for this reading, if any.
    mutating func update(device: String, percent: Int, thresholds: BatteryThresholds, now: Date = Date()) -> BatteryLevel? {
        let current = Self.level(for: percent, thresholds: thresholds, margin: 0)
        let held = announced[device]

        // Climbed clear of the level already announced: forget down to what still applies.
        if let held, current.map({ $0 < held }) ?? true {
            let stillBelow = Self.level(for: percent, thresholds: thresholds, margin: Self.rearmMargin)
            announced[device] = stillBelow
            if stillBelow == nil { announcedAt.removeValue(forKey: device) }
        }

        guard let current else { return nil }
        let nowHeld = announced[device]
        if let nowHeld, nowHeld > current { return nil }
        if nowHeld == current {
            // Still at the level already announced: say it again only when its timer has run out.
            let minutes = thresholds.repeatMinutes.minutes(for: current)
            guard minutes > 0, let last = announcedAt[device],
                  now.timeIntervalSince(last) >= Double(minutes) * 60 else { return nil }
        }
        announced[device] = current
        announcedAt[device] = now
        return current
    }

    mutating func forget(device: String) { announced.removeValue(forKey: device); announcedAt.removeValue(forKey: device) }

    private static func level(for percent: Int, thresholds: BatteryThresholds, margin: Int) -> BatteryLevel? {
        if percent <= thresholds.red + margin { return .red }
        if percent <= thresholds.orange + margin { return .orange }
        if percent <= thresholds.yellow + margin { return .yellow }
        return nil
    }
}

/// One device's battery, as read right now.
public struct BluetoothBatteryReading: Sendable, Equatable {
    public let name: String
    public let percent: Int
    public let kind: BluetoothDeviceKind?

    public init(name: String, percent: Int, kind: BluetoothDeviceKind? = nil) {
        self.name = name
        self.percent = percent
        self.kind = kind
    }
}

/// Where battery readings come from, so tests can stand in for the radio.
public protocol BluetoothBatterySource: Sendable {
    func readings() async -> [BluetoothBatteryReading]
}

/// Reads every accessory that publishes a battery through the IO registry — the public route
/// `BluetoothAccessoryBattery` already uses — and names each from its address.
public struct SystemBluetoothBatterySource: BluetoothBatterySource {
    public init() {}

    public func readings() async -> [BluetoothBatteryReading] {
        BluetoothAccessoryBattery.levelsByAddress().compactMap { address, percent in
            guard let device = IOBluetoothDevice(addressString: address),
                  let name = device.name, !name.isEmpty else { return nil }
            return BluetoothBatteryReading(
                name: name,
                percent: percent,
                kind: BluetoothDeviceKind.from(
                    major: UInt32(device.deviceClassMajor),
                    minor: UInt32(device.deviceClassMinor)
                )
            )
        }
    }
}
