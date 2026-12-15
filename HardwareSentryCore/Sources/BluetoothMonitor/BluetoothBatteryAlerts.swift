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

    /// Percentages chosen for one device by name: `[warning, alert, critical]`. Colours and
    /// repeat times stay the global ones.
    public let devices: [String: [Int]]

    public static let standard = BatteryThresholds()

    /// The levels to judge one device by: its own percentages when it has them, else these.
    public func resolved(for device: String) -> BatteryThresholds {
        guard let p = devices[device], p.count == 3 else { return self }
        return BatteryThresholds(yellow: p[0], orange: p[1], red: p[2], colors: colors, repeatMinutes: repeatMinutes)
    }

    public init(yellow: Int = 25, orange: Int = 10, red: Int = 5, colors: BatteryLevelColors = .standard, repeatMinutes: BatteryRepeatMinutes = .standard, devices: [String: [Int]] = [:]) {
        self.devices = devices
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

/// Draws the notice's picture: the device's own artwork with the application's glass battery
/// beside it, filled to the real charge in the level's colour.
enum BatteryNoticeIcon {
    /// PNG data, or nil when the artwork cannot be read (the caller then falls back to the plain asset).
    static func data(baseAsset: String, level: BatteryLevel, percent: Int, color rgb: [Double], bundle: Bundle) -> Data? {
        guard let deviceURL = bundle.url(forResource: baseAsset, withExtension: "png"),
              let device = NSImage(contentsOf: deviceURL),
              let batteryURL = bundle.url(forResource: "Battery-Empty", withExtension: "png"),
              let battery = NSImage(contentsOf: batteryURL) else { return nil }
        let side: CGFloat = 512
        let base = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        let top = base.blended(withFraction: 0.35, of: .white) ?? base
        let bottom = base.blended(withFraction: 0.22, of: .black) ?? base

        // The glass battery, at its own size, with the fill drawn into it.
        let glass = NSImage(size: NSSize(width: side, height: side))
        glass.lockFocus()
        battery.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        let width = min(300, 26 + 2.6 * CGFloat(max(1, min(100, percent))))
        let fill = NSBezierPath(roundedRect: NSRect(x: 74, y: side - 342, width: width, height: 172), xRadius: 26, yRadius: 26)
        NSGradient(starting: top, ending: bottom)?.draw(in: fill, angle: -90)
        glass.unlockFocus()

        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        device.draw(in: NSRect(x: 0, y: 40, width: side * 0.80, height: side * 0.80))
        let b = side * 0.66
        glass.draw(in: NSRect(x: side - b + 8, y: -b * 0.12, width: b, height: b))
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

    public var settingsTitle: String {
        switch self {
        case .yellow: return "Battery — Warning"
        case .orange: return "Battery — Alert"
        case .red: return "Battery — Critical"
        }
    }

    public var shortName: String {
        switch self {
        case .yellow: return "Warning"
        case .orange: return "Alert"
        case .red: return "Critical"
        }
    }

    /// The notice's headline: the further down, the plainer the wording.
    func title(for name: String) -> String {
        switch self {
        case .yellow: return "\(name) Battery Low"
        case .orange: return "\(name) Battery Very Low"
        case .red: return "\(name) Battery Critical"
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
        let registry = BluetoothAccessoryBattery.levelsByAddress()
        var result: [BluetoothBatteryReading] = registry.compactMap { address, percent in
            guard let device = IOBluetoothDevice(addressString: address),
                  let name = device.name, !name.isEmpty else { return nil }
            return BluetoothBatteryReading(name: name, percent: percent, kind: Self.kind(of: device))
        }
        // What the registry never carries: earbuds and headsets that report through the
        // undocumented selectors (AirPods: left, right and case). Only connected devices the
        // registry did not already answer for.
        for device in (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] {
            guard device.isConnected(),
                  let address = device.addressString,
                  registry[BluetoothAccessoryBattery.normalise(address)] == nil,
                  let name = device.name, !name.isEmpty else { continue }
            let kind = Self.kind(of: device)
            let multipart = BluetoothAccessoryBattery.multipartLevel(of: device)
            if !multipart.isEmpty {
                result += Self.readings(name: name, multipart: multipart, kind: kind)
            } else if let single = BluetoothAccessoryBattery.singleLevel(of: device) {
                result.append(BluetoothBatteryReading(name: name, percent: single, kind: kind))
            }
        }
        return result
    }

    /// One reading per part that answered: "AirPods — Left", "— Right", "— Case", so each
    /// is tracked, named and (if wanted) given its own levels on its own.
    static func readings(name: String, multipart: BluetoothAccessoryBattery.MultipartLevel, kind: BluetoothDeviceKind?) -> [BluetoothBatteryReading] {
        [("Left", multipart.left), ("Right", multipart.right), ("Case", multipart.enclosure)].compactMap { part, percent in
            percent.map { BluetoothBatteryReading(name: "\(name) \u{2014} \(part)", percent: $0, kind: kind) }
        }
    }

    private static func kind(of device: IOBluetoothDevice) -> BluetoothDeviceKind? {
        BluetoothDeviceKind.from(major: UInt32(device.deviceClassMajor), minor: UInt32(device.deviceClassMinor))
    }
}


/// What Settings draws to show a battery notice before it happens: the same picture the
/// notice itself carries, built by the same code.
public enum BatteryPreview {
    /// The level a charge falls in, or nil above the Warning level (no notice at all).
    public static func level(percent: Int, thresholds: BatteryThresholds) -> BatteryLevel? {
        if percent <= thresholds.red { return .red }
        if percent <= thresholds.orange { return .orange }
        if percent <= thresholds.yellow { return .yellow }
        return nil
    }

    /// A device type's own picture.
    public static func kindImage(_ kind: BluetoothDeviceKind) -> NSImage? {
        Bundle.module.url(forResource: kind.iconBaseName, withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    }

    /// The notice picture for a device type at `percent`, or nil when no notice would be raised.
    public static func noticeImage(kind: BluetoothDeviceKind?, thresholds: BatteryThresholds, percent: Int) -> NSImage? {
        guard let level = level(percent: percent, thresholds: thresholds),
              let data = BatteryNoticeIcon.data(
                baseAsset: kind?.iconBaseName ?? "Bluetooth-Module", level: level, percent: percent,
                color: thresholds.colors.components(for: level), bundle: .module
              ) else { return nil }
        return NSImage(data: data)
    }
}
