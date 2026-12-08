import Foundation
import SentryContract
import SignalCore

/// Says when USB devices come and go.
public actor USBMonitor: Monitor {
    public static let category = USBEvent.category

    /// Said outright rather than taken from the first event, which is now a hub.
    ///
    /// The same trap Network fell into: the module list takes the first event's artwork,
    /// so declaring one row per device class quietly turned the whole of USB into a hub.
    public static let icon: NotificationIcon = .asset("USB-Module", in: .module)

    /// One row per device class, in the original's order, each with its own artwork and
    /// its own switch: a Mac with a hub, a keyboard and a webcam permanently attached
    /// should be able to silence the hub without silencing the webcam.
    public static let events: [MonitorEventDescription] = USBDeviceKind.allCases.map { kind in
        .init(
            name: kind.connectedEvent.rawValue,
            title: kind.settingsTitle,
            icon: .asset(kind.iconBaseName, in: .module),
            iconKind: kind.iconKind
        )
    } + [
        // The two the original calls "(generic)": a device that never said what it is,
        // which is most of them, and every disconnection.
        .init(name: USBEvent.connected.rawValue, title: "Connected (generic)", icon: .asset("USB-On", in: .module), iconKind: USBDeviceKind.genericIconKind),
        .init(name: USBEvent.disconnected.rawValue, title: "Disconnected (generic)", icon: .asset("USB-Off", in: .module), iconKind: USBDeviceKind.genericIconKind)
    ]

    public static let fields: [MonitorFieldDescription] = USBField.allCases.map {
        .init(name: $0.rawValue, title: $0.settingsTitle, shownByDefault: $0.shownByDefault)
    }

    private let source: any USBDeviceSource
    private let context: MonitorContext
    private var watching: Task<Void, Never>?

    /// Which device kinds a more specific monitor already covers, and so this one should
    /// step aside for — Camera or Audio's own "notify for USB devices independently"
    /// switch, seen from the other side.
    ///
    /// Empty by default: parity with the original application's own behaviour is showing everything, and a
    /// composite webcam producing both "USB Webcam Connected" and "Camera Connected" was
    /// the improvement asked for directly, not a defect to quietly undo. A kind only ever
    /// belongs here while its own monitor is actually switched on to cover it — folding
    /// this notice away for a webcam while Camera's own switch is also off would drop the
    /// device from the log entirely, which is not what either switch, on its own, asks
    /// for.
    private var kindsCoveredElsewhere: Set<USBDeviceKind>

    /// Whether the generic row stays quiet about a device that named *something*, even
    /// when that something has no row or icon of its own — a hub's internal Billboard or
    /// Communications interface, most often, which a physical hub enumerates alongside
    /// itself and which otherwise reads as "USB Device Connected" with nothing to tell it
    /// apart from a genuinely unidentified device.
    ///
    /// Off by default: the generic row has always meant "every device with no row of its
    /// own," and narrowing that silently would drop devices someone today relies on
    /// seeing there. On, it means something narrower — "every device *nothing at all* is
    /// known about" — and a device whose `className` resolves to a real name, however
    /// obscure, no longer counts.
    private var ignoresIdentifiedGenericDevices: Bool

    public init(
        source: any USBDeviceSource,
        context: MonitorContext,
        kindsCoveredElsewhere: Set<USBDeviceKind> = [],
        ignoresIdentifiedGenericDevices: Bool = false
    ) {
        self.source = source
        self.context = context
        self.kindsCoveredElsewhere = kindsCoveredElsewhere
        self.ignoresIdentifiedGenericDevices = ignoresIdentifiedGenericDevices
    }

    /// Called when a setting changes, so it applies without a relaunch.
    public func apply(kindsCoveredElsewhere: Set<USBDeviceKind>, ignoresIdentifiedGenericDevices: Bool) {
        self.kindsCoveredElsewhere = kindsCoveredElsewhere
        self.ignoresIdentifiedGenericDevices = ignoresIdentifiedGenericDevices
    }

    public func start() async {
        guard watching == nil else { return }

        watching = Task { [source] in
            for await change in source.changes() {
                guard !Task.isCancelled else { return }
                await self.handle(change)
            }
        }
    }

    public func stop() async {
        watching?.cancel()
        watching = nil
    }

    private func handle(_ change: USBDeviceChange) async {
        let device = switch change {
        case .attached(let device), .detached(let device): device
        }
        let isCoveredElsewhere = device.kind.map(kindsCoveredElsewhere.contains) ?? false
        guard !isCoveredElsewhere else { return }

        // Only reached by a device with no row of its own — anything `kindsCoveredElsewhere`
        // or a real `USBDeviceKind` already claimed returned above or is about to be
        // reported under its own name. `className` asks the same question the generic
        // row's own body line already answers ("Type: Billboard") — here, to decide
        // whether this device counts as identified at all, not just to word a line.
        // `isMeaningfullyIdentified` rather than a bare `className != nil`: "Vendor
        // Specific"/"Application Specific" name nothing about what the device actually
        // is, and silencing a device this switch cannot tell apart from that is not
        // the same as silencing one that genuinely names a real class with no row.
        if ignoresIdentifiedGenericDevices, device.kind == nil, device.isMeaningfullyIdentified {
            return
        }

        await Self.report(change, through: context)
    }

    private static func report(_ change: USBDeviceChange, through context: MonitorContext) async {
        switch change {
        case .attached(let device):
            await context.notify(
                // The row this device's own class owns, so it can be silenced and
                // re-iconed on its own; the generic one only for a device that never
                // said what it is.
                (device.kind?.connectedEvent ?? USBEvent.connected).rawValue,
                subject: device.name,
                // The device's own class, when it said — "USB Hub Connected" — and the
                // generic wording when it did not, which is most of them.
                title: context.connectionTitle(
                    medium: "USB",
                    type: device.kind?.settingsTitle,
                    action: "Connected"
                ),
                body: await context.body([
                    .always(device.name),
                    // In the original's order: who made it, what identifies it, what it
                    // is, how fast, what it costs in power, and what is inside.
                    // Labelled for what it holds, which is both: the maker and the product
                    // name, joined. Reported live, 2026-09-07 — a keyboard that
                    // names its own manufacturer "USB" read as "Manufacturer: USB usb
                    // keyboard", which looks like a bug in this app rather than the
                    // two true strings it is. Settings has always called this row
                    // "Manufacturer / product name"; the message now agrees with it.
                    .field(USBField.vendor.rawValue, "Manufacturer/Product", Self.manufacturerDetail(device)),
                    .field(USBField.vidPid.rawValue, "VID:PID", device.detail.vidPidNote),
                    .field(USBField.deviceClass.rawValue, "Type", device.className),
                    .field(USBField.speed.rawValue, "Speed", device.detail.speedNote),
                    .field(USBField.power.rawValue, "Power", device.detail.powerNote),
                    .field(USBField.medium.rawValue, "Medium", device.detail.mediumNote),
                    .field(USBField.serialNumber.rawValue, "Serial", device.detail.serialNumber),
                    .field(USBField.firmwareVersion.rawValue, "Firmware/Release", device.detail.firmwareNote),
                    .field(USBField.locationID.rawValue, "Port Location", device.detail.locationNote),
                    .field(USBField.configurations.rawValue, "Configurations", device.detail.configurationsNote),
                    .field(USBField.specVersion.rawValue, "USB spec", device.detail.specVersionNote),
                    .field(USBField.tunnel.rawValue, "Connection", device.detail.tunnelNote),
                    // No label: it is a warning sentence, not a value with a name.
                    .field(USBField.failedPower.rawValue, device.detail.failedPowerNote),
                    .field(USBField.portInfo.rawValue, "Port", device.detail.portNote),
                    .field(USBField.serialPort.rawValue, "Serial port", device.detail.serialPortNote)
                ]),
                icon: .asset(device.iconBaseName ?? "USB-On", in: .module),
                iconKind: device.kind?.iconKind ?? USBDeviceKind.genericIconKind,
                iconModel: DeviceIconModel.string(
                    vendorID: device.detail.vendorID.map(Int.init),
                    productID: device.detail.productID.map(Int.init)
                ),
                iconBadge: .positive
            )
        case .detached(let device):
            await context.notify(
                USBEvent.disconnected.rawValue,
                subject: device.name,
                title: context.connectionTitle(
                    medium: "USB",
                    type: device.kind?.settingsTitle,
                    action: "Disconnected"
                ),
                // The name alone. Every detail line describes a device that is present —
                // its speed, its power draw, what is inside it — and none of it means
                // anything about one that has just left.
                body: device.kind == .serialAdapter
                    ? await context.body([
                        .always(device.name),
                        // Which of several identical adapters left, and which port it held.
                        .field(USBField.serialNumber.rawValue, "Serial", device.detail.serialNumber),
                        .field(USBField.serialPort.rawValue, "Serial port", device.detail.serialPortNote)
                    ])
                    : device.name,
                icon: .asset(device.disconnectedIconName, in: .module),
                iconKind: device.kind?.iconKind ?? USBDeviceKind.genericIconKind,
                iconModel: DeviceIconModel.string(
                    vendorID: device.detail.vendorID.map(Int.init),
                    productID: device.detail.productID.map(Int.init)
                ),
                iconBadge: .negative
            )
        }
    }

    /// Who made it and what they call it, on one line.
    ///
    /// Nil when it adds nothing — absent, empty, or just the device's own name again. A
    /// line that repeats the one above it is worse than no line at all.
    ///
    /// (The device's *name* is what the notification is subjected on, not any identifier
    /// the system hands out while enumerating. Those are assigned afresh every time a
    /// device appears, so they are never the same twice for the same physical thing —
    /// which would leave a device flapping in and out looking like an endless parade of
    /// different ones, and never be recognised as one that is misbehaving.)
    static func manufacturerDetail(_ device: USBDevice) -> String? {
        guard let combined = device.detail.manufacturerNote(vendorName: device.vendorName),
              combined != device.name
        else { return nil }
        return combined
    }
}
