import DiskArbitration
import Foundation
import IOKit
import IOKit.usb

/// Watches the system for USB devices arriving and leaving.
///
/// Deliberately thin, and untested for the same reason the notification service's own
/// adapter is: none of it can run without real hardware events. Everything worth
/// reasoning about lives in `USBMonitor`, behind `USBDeviceSource`.
public struct IOKitUSBDeviceSource: USBDeviceSource {
    private let massStorageDetectionEnabled: Bool
    private let massStoragePollInterval: TimeInterval
    private let massStorageTimeout: TimeInterval

    /// `massStoragePollInterval`/`massStorageTimeout` tune `enrichedMassStorageHint`'s own
    /// retry — see its doc comment for how the defaults were measured. Configurable rather
    /// than fixed so a Mac where the default 8-second worst case is annoying, or too short
    /// for a particular disk, can be adjusted without a new build — see
    /// `MonitorTuningModel.massStoragePollMilliseconds`/`massStorageTimeoutSeconds`.
    ///
    /// `massStorageDetectionEnabled`, off, skips the retry outright rather than shrinking
    /// it to nothing — no background task is spawned at all for an otherwise-ambiguous
    /// disk, which is the point for whoever wants zero extra work from this feature: the
    /// device is announced immediately, as generically classified as it would have been
    /// before this retry existed.
    public init(
        massStorageDetectionEnabled: Bool = true,
        massStoragePollInterval: TimeInterval = 0.25,
        massStorageTimeout: TimeInterval = 8.0
    ) {
        self.massStorageDetectionEnabled = massStorageDetectionEnabled
        self.massStoragePollInterval = massStoragePollInterval
        self.massStorageTimeout = massStorageTimeout
    }

    /// The Mac's own USB controllers report themselves under names from the driver, not
    /// names for people: "XHCI Root Hub SS Simulation" is the USB 3 bus. Renamed here so
    /// a notification about the machine's own hardware reads like one.
    static func friendlyBusName(_ name: String) -> String {
        switch name {
        case "OHCI Root Hub Simulation", "UHCI Root Hub Simulation":
            return "USB Bus"
        case "EHCI Root Hub Simulation", "XHCI Root Hub USB 2.0 Simulation":
            return "USB 2.0 Bus"
        case "XHCI Root Hub SS Simulation":
            return "USB 3.0 Bus"
        default:
            return name
        }
    }


    public func changes() -> AsyncStream<USBDeviceChange> {
        AsyncStream { continuation in
            let watcher = RegistryWatcher(
                continuation: continuation,
                massStorageDetectionEnabled: massStorageDetectionEnabled,
                massStoragePollInterval: massStoragePollInterval,
                massStorageTimeout: massStorageTimeout
            )
            continuation.onTermination = { _ in watcher.stop() }
            watcher.start()
        }
    }
}

/// Holds the IOKit plumbing: a notification port, an iterator for arrivals and another
/// for departures.
private final class RegistryWatcher: @unchecked Sendable {
    private let continuation: AsyncStream<USBDeviceChange>.Continuation
    private let queue = DispatchQueue(label: "com.jensyleo.hardwaresentry.usb")
    private var port: IONotificationPortRef?
    private var arrivals: io_iterator_t = 0
    private var departures: io_iterator_t = 0

    /// What a composite device's interfaces turned out to be, remembered by vendor,
    /// product and port location, for departure to read back.
    ///
    /// A device whose own class names nothing depends on its interfaces to say what kind
    /// it is — a USB audio interface most often, reporting `0x00` at the device level and
    /// its real class only on a child. Those children are gone by the time the departure
    /// notification fires (confirmed live: empty, not just slow), so a departing device
    /// this ambiguous would otherwise resolve to no kind at all, fall outside
    /// `kindsCoveredElsewhere` regardless of what it is set to, and always raise USB
    /// Monitor's own generic notice — reported live as exactly that: Audio's "Notify for
    /// USB devices independently of USB Monitor" switch doing nothing, because the
    /// redundant generic disconnect notice was never the switch's to suppress in the
    /// first place, whichever way it was set. Filled in when the arrival side resolves
    /// the same identity, by whichever path — immediately, or after the async retry.
    private var resolvedInterfaceClasses: [String: [UInt8]] = [:]
    /// Insertion order for `resolvedInterfaceClasses`, so an entry whose departure is
    /// missed — the Mac slept through the unplug, or a hub re-enumerated without one —
    /// does not sit there forever. Bounded rather than unbounded: a real desk does not
    /// carry hundreds of composite devices through one process's lifetime, but a Mac left
    /// running for weeks should not grow this without limit either.
    private var resolvedInterfaceClassesOrder: [String] = []
    private static let maxResolvedInterfaceClasses = 256

    /// What a Mass Storage device's disk turned out to be, remembered by identity for
    /// departure to read back — the same reasoning `resolvedInterfaceClasses` rests on,
    /// for a gap reported live, 2026-09-06: of two real external HDDs connected at once,
    /// one disconnected correctly as "External Disk" and the other read as plain generic
    /// "Mass Storage" on the way out. Departure reads the disk fresh, once, with no retry
    /// — by the time `kIOTerminatedNotification` fires, the disk is already being torn
    /// down, so whether its BSD name/description are still readable at that exact moment
    /// is a race, not a guarantee, and apparently won one of the two disks and lost the
    /// other. Filled in whenever arrival resolves a hint, by whichever path — immediately,
    /// or after the retry — so departure has something to fall back on when its own live
    /// read comes back empty, the same way a stale composite device's interfaces do.
    private var resolvedMassStorageHints: [String: USBMassStorageHint] = [:]
    private var resolvedMassStorageHintsOrder: [String] = []
    private static let maxResolvedMassStorageHints = 256

    /// What a Mass Storage device's medium ("Solid State"/"Rotational") turned out to be,
    /// remembered by identity for exactly the same reason `resolvedMassStorageHints` is:
    /// `storageMedium(_:)` reads `mediumType` off the very same disk-layer registry
    /// subtree, in the very same walk, that `massStorageHint` reads the disk's BSD name
    /// from — the identical teardown race that made one of two disconnected disks lose
    /// its "External Disk" kind can just as easily make either one lose its "Solid
    /// State"/"Rotational" line instead, or as well.
    private var resolvedMediumTypes: [String: String] = [:]
    private var resolvedMediumTypesOrder: [String] = []
    private static let maxResolvedMediumTypes = 256

    /// The still-polling ambiguous-device enrichment tasks, so `stop()` can cancel them
    /// instead of leaving them to keep hitting IOKit for up to 400ms after the watcher —
    /// and the stream it feeds — is already gone.
    private var pendingEnrichments: [UUID: Task<Void, Never>] = [:]

    /// Whether an unresolved disk is retried at all, and how often/for how long — see
    /// `IOKitUSBDeviceSource.init` for where these come from.
    private let massStorageDetectionEnabled: Bool
    private let massStoragePollInterval: TimeInterval
    private let massStorageTimeout: TimeInterval

    init(
        continuation: AsyncStream<USBDeviceChange>.Continuation,
        massStorageDetectionEnabled: Bool = true,
        massStoragePollInterval: TimeInterval = 0.25,
        massStorageTimeout: TimeInterval = 8.0
    ) {
        self.continuation = continuation
        self.massStorageDetectionEnabled = massStorageDetectionEnabled
        self.massStoragePollInterval = massStoragePollInterval
        self.massStorageTimeout = massStorageTimeout
    }

    /// Remembers a device's interfaces under its identity, evicting the oldest entry once
    /// the cache is full rather than growing it forever.
    private func rememberInterfaceClasses(_ classes: [UInt8], for key: String) {
        if resolvedInterfaceClasses.updateValue(classes, forKey: key) == nil {
            resolvedInterfaceClassesOrder.append(key)
        }
        while resolvedInterfaceClassesOrder.count > Self.maxResolvedInterfaceClasses {
            let oldest = resolvedInterfaceClassesOrder.removeFirst()
            resolvedInterfaceClasses.removeValue(forKey: oldest)
        }
    }

    private func forgetInterfaceClasses(for key: String) -> [UInt8]? {
        resolvedInterfaceClassesOrder.removeAll { $0 == key }
        return resolvedInterfaceClasses.removeValue(forKey: key)
    }

    /// Remembers a device's mass-storage hint under its identity, evicting the oldest
    /// entry once the cache is full — the same bound and the same reason
    /// `rememberInterfaceClasses` has one.
    private func rememberMassStorageHint(_ hint: USBMassStorageHint, for key: String) {
        if resolvedMassStorageHints.updateValue(hint, forKey: key) == nil {
            resolvedMassStorageHintsOrder.append(key)
        }
        while resolvedMassStorageHintsOrder.count > Self.maxResolvedMassStorageHints {
            let oldest = resolvedMassStorageHintsOrder.removeFirst()
            resolvedMassStorageHints.removeValue(forKey: oldest)
        }
    }

    private func forgetMassStorageHint(for key: String) -> USBMassStorageHint? {
        resolvedMassStorageHintsOrder.removeAll { $0 == key }
        return resolvedMassStorageHints.removeValue(forKey: key)
    }

    /// Remembers a device's storage medium under its identity, evicting the oldest entry
    /// once the cache is full — the same bound and the same reason the other two caches
    /// have one.
    private func rememberMediumType(_ medium: String, for key: String) {
        if resolvedMediumTypes.updateValue(medium, forKey: key) == nil {
            resolvedMediumTypesOrder.append(key)
        }
        while resolvedMediumTypesOrder.count > Self.maxResolvedMediumTypes {
            let oldest = resolvedMediumTypesOrder.removeFirst()
            resolvedMediumTypes.removeValue(forKey: oldest)
        }
    }

    /// Serial ports of attached serial adapters, by identity: by the time an adapter's departure
    /// is read, its `/dev/cu.…` node is already gone from the registry.
    private var serialPortsByKey: [String: [String]] = [:]

    /// Called for every arrival, on any path, with the device as it is finally announced.
    private func noteAttached(_ device: USBDevice) {
        guard !device.detail.serialPorts.isEmpty,
              let key = Self.identity(vendorID: device.detail.vendorID, productID: device.detail.productID,
                                      locationID: device.detail.locationID) else { return }
        if serialPortsByKey.count >= 64 { serialPortsByKey.removeAll() }
        serialPortsByKey[key] = device.detail.serialPorts
    }

    private func forgetMediumType(for key: String) -> String? {
        resolvedMediumTypesOrder.removeAll { $0 == key }
        return resolvedMediumTypes.removeValue(forKey: key)
    }

    /// A device's physical identity, stable across the registry-entry replacement a
    /// composite device goes through while it is enumerated and across the gap between
    /// its arrival and its eventual departure. Nil when any part is missing — nothing
    /// safe to key a cache on.
    private static func identity(vendorID: UInt16?, productID: UInt16?, locationID: UInt32?) -> String? {
        guard let vendorID, let productID, let locationID else { return nil }
        return "\(vendorID):\(productID):\(locationID)"
    }

    func start() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, queue)
        self.port = port

        let context = Unmanaged.passUnretained(self).toOpaque()

        // `kIOFirstPublishNotification`, not `kIOMatchedNotification`: reported live as
        // HardwareSentry taking over a second longer than the original application to say anything about a
        // hub that was just plugged in. `kIOMatchedNotification` waits for the whole
        // driver-matching process to finish — probing, selecting a driver, starting it —
        // which for a hub, coordinating downstream port power, is real, measurable time.
        // `kIOFirstPublishNotification` fires the moment the object first appears in the
        // registry, already after USB enumeration has read the device descriptor, so the
        // name/vendor/class/VID:PID properties read below are unaffected. The original application uses this
        // exact notification for exactly this reason.
        //
        // The one honest trade: `USBDeviceRequiredCurrent`/`AvailableCurrent` are set by
        // the host driver as it negotiates power, a step `kIOFirstPublishNotification`
        // fires ahead of — the original application does not read these at all, so there is no prior
        // behaviour to compare against. If they are not there yet, `detail(_:)` below
        // already leaves the "Power" line out rather than showing a wrong number; the
        // trade is a "Power" line that occasionally does not appear on the very first
        // announcement, against a delay of over a second on every one.
        //
        // A matching dictionary is consumed by each registration, so each one gets its own.
        IOServiceAddMatchingNotification(
            port, kIOFirstPublishNotification, IOServiceMatching(Self.deviceClass),
            { context, iterator in
                Unmanaged<RegistryWatcher>.fromOpaque(context!)
                    .takeUnretainedValue()
                    .drain(iterator, arriving: true)
            },
            context, &arrivals
        )

        IOServiceAddMatchingNotification(
            port, kIOTerminatedNotification, IOServiceMatching(Self.deviceClass),
            { context, iterator in
                Unmanaged<RegistryWatcher>.fromOpaque(context!)
                    .takeUnretainedValue()
                    .drain(iterator, arriving: false)
            },
            context, &departures
        )

        // Draining once is what arms each notification. It also delivers everything
        // already plugged in, which is what a startup sweep is made of.
        drain(arrivals, arriving: true)
        drain(departures, arriving: false)
    }

    func stop() {
        if arrivals != 0 { IOObjectRelease(arrivals); arrivals = 0 }
        if departures != 0 { IOObjectRelease(departures); departures = 0 }
        if let port { IONotificationPortDestroy(port) }
        port = nil
        for (_, task) in pendingEnrichments { task.cancel() }
        pendingEnrichments.removeAll()
        continuation.finish()
    }

    private func drain(_ iterator: io_iterator_t, arriving: Bool) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let device = Self.read(service) else { continue }

            // A composite device's interfaces are not children of it yet at the instant
            // this notification fires — confirmed live: still empty a full 5 seconds
            // later, on this same registry entry. They exist within milliseconds, but by
            // the time they do, IOKit has quietly replaced this entry with a new one for
            // the same physical device, so waiting and asking `service` again never
            // helps. Re-finding the device by what does not change across that
            // replacement — its vendor, product and port — and asking a period of *those*
            // instead is what `enrichedInterfaceClasses` does; the delay this adds is
            // paid only by a device this ambiguous, never by an ordinary one.

            let key = Self.identity(
                vendorID: device.detail.vendorID,
                productID: device.detail.productID,
                locationID: device.detail.locationID
            )

            guard arriving else {
                // The departure side of the same ambiguity `isAmbiguous` guards against
                // on arrival, except there is no fresh registry entry left to re-query by
                // the time it fires — the device is on its way out. What arrival already
                // worked out for this same physical identity is the only place left to
                // ask, so a still-ambiguous read is enriched from that cache instead of
                // being yielded as the no-kind-at-all device it would otherwise resolve
                // to — and with it gone, silently and needlessly outliving the device.
                //
                // A Mass Storage device's own disk is the same story for a different
                // reason: departure reads it fresh, once, with no retry, and by the time
                // `kIOTerminatedNotification` fires the disk is already being torn down —
                // whether its BSD name/description are still readable at that exact
                // moment is a race, not a guarantee. Reported live, 2026-09-06: of two
                // real external HDDs disconnected in the same session, one read correctly
                // and the other read plain generic "Mass Storage" — the cache below is
                // what arrival already worked out, the same fallback the interfaces get.
                // `mediumType` ("Solid State"/"Rotational") comes from the identical
                // registry walk `massStorageHint`'s BSD name does, so it races the exact
                // same way and gets the exact same fallback.
                let cachedInterfaces = key.flatMap { forgetInterfaceClasses(for: $0) }
                let cachedHint = key.flatMap { forgetMassStorageHint(for: $0) }
                let cachedMedium = key.flatMap { forgetMediumType(for: $0) }
                let interfaceClasses = (Self.isAmbiguous(device) && !(cachedInterfaces ?? []).isEmpty)
                    ? cachedInterfaces!
                    : device.interfaceClasses
                var detail = device.detail.massStorageHint == nil
                    ? device.detail.withMassStorageHint(cachedHint)
                    : device.detail
                if detail.mediumType == nil {
                    detail = detail.withMediumType(cachedMedium)
                }
                if detail.serialPorts.isEmpty, let key, let ports = serialPortsByKey.removeValue(forKey: key) {
                    detail = detail.withSerialPorts(ports)
                }

                continuation.yield(.detached(USBDevice(
                    name: device.name,
                    vendorName: device.vendorName,
                    isHub: device.isHub,
                    deviceClass: device.deviceClass,
                    deviceSubClass: device.deviceSubClass,
                    deviceProtocol: device.deviceProtocol,
                    interfaceClasses: interfaceClasses,
                    detail: detail
                )))
                continue
            }

            guard Self.isAmbiguous(device) else {
                if let key, !device.interfaceClasses.isEmpty {
                    rememberInterfaceClasses(device.interfaceClasses, for: key)
                }
                if let key, let hint = device.detail.massStorageHint {
                    rememberMassStorageHint(hint, for: key)
                }
                if let key, let medium = device.detail.mediumType {
                    rememberMediumType(medium, for: key)
                }

                // Reported live, 2026-09-06: an external HDD enclosure that declares
                // Mass Storage on an *interface* (device class `0x00`, same as the
                // composite devices above) already has that interface visible at the
                // very first read — `isAmbiguous` is false, so this is the branch it
                // takes — but its own disk (the SCSI translation layer, then the
                // block-storage driver, then the BSD name) is still attaching
                // underneath. Retried by identity, the same way the composite-device
                // branch below retries interfaces: this device's own registry entry can
                // be replaced during the same driver-matching dance a composite device's
                // is, confirmed live once already for interfaces — a same-handle retry,
                // tried first, was reported unchanged, because it stayed a stale handle
                // through the wait rather than a live one.
                if massStorageDetectionEnabled, Self.isUnresolvedMassStorage(device) {
                    let vendorID = device.detail.vendorID
                    let productID = device.detail.productID
                    let locationID = device.detail.locationID
                    let continuation = self.continuation
                    let queue = self.queue
                    let taskID = UUID()
                    let pollInterval = massStoragePollInterval
                    let timeout = massStorageTimeout

                    let task = Task.detached { [weak self] in
                        let hint = await Self.enrichedMassStorageHint(
                            vendorID: vendorID, productID: productID, locationID: locationID,
                            pollInterval: pollInterval, timeout: timeout
                        )
                        guard !Task.isCancelled else { return }
                        let enriched = hint == nil ? device : USBDevice(
                            name: device.name,
                            vendorName: device.vendorName,
                            isHub: device.isHub,
                            deviceClass: device.deviceClass,
                            deviceSubClass: device.deviceSubClass,
                            deviceProtocol: device.deviceProtocol,
                            interfaceClasses: device.interfaceClasses,
                            detail: device.detail.withMassStorageHint(hint)
                        )
                        if let key, let hint {
                            queue.async { [weak self] in self?.rememberMassStorageHint(hint, for: key) }
                        }
                        if let key, let medium = device.detail.mediumType {
                            queue.async { [weak self] in self?.rememberMediumType(medium, for: key) }
                        }
                        self?.queue.async { self?.noteAttached(enriched) }
                        continuation.yield(.attached(enriched))
                        queue.async { [weak self] in self?.pendingEnrichments.removeValue(forKey: taskID) }
                    }
                    pendingEnrichments[taskID] = task
                    continue
                }

                // A device already resolved to `.hid` at this very first read — a
                // gamepad declaring HID directly at the device level, not only the
                // composite kind the branch below retries for — can still be waiting on
                // its own `IOHIDDevice` object to publish a Usage Page/Usage. Reported
                // live, 2026-09-06: a real generic USB gamepad connected as "Keyboard/
                // Mouse", then correctly as "Gamepad/Joystick" on its own disconnect —
                // departure re-reads a registry entry that has been alive long enough
                // for this to have settled, arrival does not get that luxury.
                if Self.isUnresolvedHIDUsage(device) {
                    let vendorID = device.detail.vendorID
                    let productID = device.detail.productID
                    let locationID = device.detail.locationID
                    let continuation = self.continuation
                    let queue = self.queue
                    let taskID = UUID()

                    let task = Task.detached { [weak self] in
                        let usage = await Self.enrichedHIDUsage(
                            vendorID: vendorID, productID: productID, locationID: locationID
                        )
                        guard !Task.isCancelled else { return }
                        let enriched = usage == nil ? device : USBDevice(
                            name: device.name,
                            vendorName: device.vendorName,
                            isHub: device.isHub,
                            deviceClass: device.deviceClass,
                            deviceSubClass: device.deviceSubClass,
                            deviceProtocol: device.deviceProtocol,
                            interfaceClasses: device.interfaceClasses,
                            detail: device.detail.withHIDUsage(page: usage?.page, usage: usage?.usage)
                        )
                        self?.queue.async { self?.noteAttached(enriched) }
                        continuation.yield(.attached(enriched))
                        queue.async { [weak self] in self?.pendingEnrichments.removeValue(forKey: taskID) }
                    }
                    pendingEnrichments[taskID] = task
                    continue
                }

                // A serial adapter's `/dev/cu.…` node is published by the serial driver a
                // moment after the USB device itself (seen live, 2026-12-08: the notice
                // went out without it on a replug). Wait for it (the replug case took longer than 2s), then announce.
                if device.kind == .serialAdapter, device.detail.serialPorts.isEmpty {
                    let continuation = self.continuation
                    let queue = self.queue
                    let taskID = UUID()
                    let task = Task.detached { [weak self] in
                        let ports = await Self.enrichedSerialPorts(
                            vendorID: device.detail.vendorID, productID: device.detail.productID,
                            locationID: device.detail.locationID
                        )
                        guard !Task.isCancelled else { return }
                        let enriched = ports.isEmpty ? device : USBDevice(
                            name: device.name,
                            vendorName: device.vendorName,
                            isHub: device.isHub,
                            deviceClass: device.deviceClass,
                            deviceSubClass: device.deviceSubClass,
                            deviceProtocol: device.deviceProtocol,
                            interfaceClasses: device.interfaceClasses,
                            detail: device.detail.withSerialPorts(ports)
                        )
                        self?.queue.async { self?.noteAttached(enriched) }
                        continuation.yield(.attached(enriched))
                        queue.async { [weak self] in self?.pendingEnrichments.removeValue(forKey: taskID) }
                    }
                    pendingEnrichments[taskID] = task
                    continue
                }

                noteAttached(device)
                continuation.yield(.attached(device))
                continue
            }

            let vendorID = device.detail.vendorID
            let productID = device.detail.productID
            let locationID = device.detail.locationID
            let continuation = self.continuation
            let queue = self.queue
            let taskID = UUID()
            let detectionEnabled = massStorageDetectionEnabled
            let pollInterval = massStoragePollInterval
            let timeout = massStorageTimeout

            let task = Task.detached { [weak self] in
                let classes = await Self.enrichedInterfaceClasses(
                    vendorID: vendorID, productID: productID, locationID: locationID
                )
                // The watcher may have been stopped while this was polling — nothing left
                // to write back to or yield into.
                guard !Task.isCancelled else { return }
                var enriched = classes.isEmpty ? device : USBDevice(
                    name: device.name,
                    vendorName: device.vendorName,
                    isHub: device.isHub,
                    deviceClass: device.deviceClass,
                    deviceSubClass: device.deviceSubClass,
                    deviceProtocol: device.deviceProtocol,
                    interfaceClasses: classes,
                    detail: device.detail
                )
                if let key, !classes.isEmpty {
                    // Written back on `queue`, the only place this dictionary is ever
                    // touched, so this and every `drain` call stay serialized against it
                    // without a lock of their own.
                    queue.async { [weak self] in self?.rememberInterfaceClasses(classes, for: key) }
                }
                // A device this ambiguous at the device level can resolve, once its
                // interfaces arrive, to a Mass Storage device whose own disk is still
                // attaching too — the same wait `isUnresolvedMassStorage` guards against
                // on an otherwise-ordinary device, chained on here rather than yielding
                // once now and again later for what is still one arrival.
                if detectionEnabled, Self.isUnresolvedMassStorage(enriched) {
                    let hint = await Self.enrichedMassStorageHint(
                        vendorID: vendorID, productID: productID, locationID: locationID,
                        pollInterval: pollInterval, timeout: timeout
                    )
                    if let hint {
                        enriched = USBDevice(
                            name: enriched.name,
                            vendorName: enriched.vendorName,
                            isHub: enriched.isHub,
                            deviceClass: enriched.deviceClass,
                            deviceSubClass: enriched.deviceSubClass,
                            deviceProtocol: enriched.deviceProtocol,
                            interfaceClasses: enriched.interfaceClasses,
                            detail: enriched.detail.withMassStorageHint(hint)
                        )
                        if let key {
                            queue.async { [weak self] in self?.rememberMassStorageHint(hint, for: key) }
                        }
                    }
                }
                if let key, let medium = enriched.detail.mediumType {
                    queue.async { [weak self] in self?.rememberMediumType(medium, for: key) }
                }
                // A composite device (a gamepad enumerating as `0x00` at the device level,
                // most often) can resolve, once its interfaces arrive, to a HID device
                // whose own `IOHIDDevice` Usage Page/Usage is still being published — the
                // same wait `isUnresolvedHIDUsage` guards against on the non-composite
                // branch above, chained on here for the same reason `isUnresolvedMassStorage`
                // is.
                if Self.isUnresolvedHIDUsage(enriched) {
                    let usage = await Self.enrichedHIDUsage(
                        vendorID: vendorID, productID: productID, locationID: locationID
                    )
                    if let usage {
                        enriched = USBDevice(
                            name: enriched.name,
                            vendorName: enriched.vendorName,
                            isHub: enriched.isHub,
                            deviceClass: enriched.deviceClass,
                            deviceSubClass: enriched.deviceSubClass,
                            deviceProtocol: enriched.deviceProtocol,
                            interfaceClasses: enriched.interfaceClasses,
                            detail: enriched.detail.withHIDUsage(page: usage.page, usage: usage.usage)
                        )
                    }
                }
                // Same wait as the first-read path above: a serial adapter that reaches here
                // (class not yet readable on a replug) publishes its `/dev/cu.…` node later.
                if enriched.kind == .serialAdapter, enriched.detail.serialPorts.isEmpty {
                    let ports = await Self.enrichedSerialPorts(
                        vendorID: vendorID, productID: productID, locationID: locationID
                    )
                    if !ports.isEmpty {
                        enriched = USBDevice(
                            name: enriched.name,
                            vendorName: enriched.vendorName,
                            isHub: enriched.isHub,
                            deviceClass: enriched.deviceClass,
                            deviceSubClass: enriched.deviceSubClass,
                            deviceProtocol: enriched.deviceProtocol,
                            interfaceClasses: enriched.interfaceClasses,
                            detail: enriched.detail.withSerialPorts(ports)
                        )
                    }
                }
                self?.queue.async { self?.noteAttached(enriched) }
                        continuation.yield(.attached(enriched))
                queue.async { [weak self] in self?.pendingEnrichments.removeValue(forKey: taskID) }
            }
            pendingEnrichments[taskID] = task
        }
    }

    /// Whether a device's own class names nothing — `0x00`, meaning "ask the
    /// interfaces", or `0xEF`, the standard marker for a composite device that does the
    /// same for a different reason — and its interfaces, read at the same moment, agree.
    /// Only this shape is worth the retry below; a device with an ordinary class, or one
    /// that already answered from its interfaces on the first read, is yielded exactly as
    /// it always was.
    private static func isAmbiguous(_ device: USBDevice) -> Bool {
        (device.deviceClass == nil || device.deviceClass == 0x00 || device.deviceClass == 0xEF)
            && device.interfaceClasses.isEmpty
    }

    /// Polls for the same physical device's interfaces under a fresh registry entry, since
    /// the one this device was first read from will not grow them no matter how long it is
    /// asked. Identified by vendor, product and port location — not by name or serial,
    /// which are not always present — because those three survive the entry being
    /// replaced when everything else about a freshly published device might not yet.
    ///
    /// Bounded at 400ms, in roughly ten tries: measured live, the interfaces are visible
    /// within about 10ms of the device finishing driver matching, so this is a wide
    /// margin, not a tuned minimum. A device that still cannot be found or still answers
    /// nothing by the deadline is left exactly as ambiguous as it always would have been —
    /// this can only improve on today's classification, never make it worse.
    private static func enrichedInterfaceClasses(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?
    ) async -> [UInt8] {
        guard vendorID != nil || productID != nil || locationID != nil else { return [] }

        for _ in 0..<10 {
            if let found = matchingInterfaceClasses(vendorID: vendorID, productID: productID, locationID: locationID),
               !found.isEmpty {
                return found
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return []
    }

    /// A Mass Storage device whose disk the heuristic could not yet say anything about —
    /// worth a retry, since "nothing yet" and "never will" look identical from a single
    /// read and only time tells them apart.
    ///
    /// Reads `device.kind` — the *resolved* class — rather than the raw `deviceClass`
    /// byte. Reported live, 2026-09-06: a real external HDD enclosure declares `0x00` at
    /// the device level and Mass Storage only on an interface underneath (`bInterfaceClass
    /// 0x08`), the same composite shape a webcam or an audio device uses; comparing the
    /// raw byte directly, as an earlier version of this check did, never matched it, and
    /// the retry this whole function exists for silently never ran.
    private static func isUnresolvedMassStorage(_ device: USBDevice) -> Bool {
        device.kind == .massStorage
    }

    /// Polls for the same physical device's disk description under a fresh registry
    /// entry each time, exactly the reasoning `enrichedInterfaceClasses` already rests
    /// on: a same-handle version of this retry was tried first and reported live as
    /// still not working, which is itself the confirmation that this device's own entry
    /// goes stale during the same driver-matching dance a composite device's does — not
    /// only a plain composite device's, as first assumed.
    ///
    /// Bounded at 8 seconds by default, not the 1 second first tried here — measured
    /// directly against the exact enclosure that kept reporting this unfixed, with a
    /// purpose-built diagnostic tool watching the real timeline rather than reasoning
    /// about it: its interfaces resolve within 200ms, comfortably inside
    /// `enrichedInterfaceClasses`'s own window, but its disk's BSD name/description was
    /// not readable until **4.4 seconds** after that — the whole reason every attempt at
    /// this fix looked identical to "never resolves" from inside a 1-second window. A
    /// device that still answers nothing by this longer deadline is left exactly as
    /// generic as it always would have been; an ordinary device that resolves
    /// immediately never pays any of this wait, since the very first check — before any
    /// sleep — already catches it.
    ///
    /// Backed off rather than polled at a flat interval — see `pollBackoffSchedule` for
    /// why: a flat 250ms interval over an 8-second worst case means up to 32 full-system
    /// `IOServiceGetMatchingServices` scans for one device, several times over if more
    /// than one Mass Storage device is ambiguous at once (most likely exactly when this
    /// runs hardest — the startup sweep, reading in everything already connected in a
    /// burst). Doubling the wait after each miss, capped so it never stops checking
    /// often, cuts that repeated system-wide enumeration to a handful of tries without
    /// giving up any of the 8-second worst-case bound a slow enclosure still gets.
    ///
    /// `pollInterval`/`timeout` are configurable (see `IOKitUSBDeviceSource.init`) rather
    /// than the fixed 250ms/8s measured above: a Mac where those numbers are wrong for
    /// its own disks can be tuned without a new build, the same reasoning
    /// `MonitorTuningModel`'s other polling settings already rest on. `pollInterval` is
    /// now where that schedule *starts*, not how often every check happens — the fast
    /// early tries a shorter value used to buy are unaffected, since the very first
    /// check, before any wait, still needs no interval to happen at all.
    private static func enrichedMassStorageHint(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?,
        pollInterval: TimeInterval,
        timeout: TimeInterval
    ) async -> USBMassStorageHint? {
        guard vendorID != nil || productID != nil || locationID != nil else { return nil }
        func answer() -> USBMassStorageHint?? {
            if case .described(let hint) = matchingMassStorageHint(vendorID: vendorID, productID: productID, locationID: locationID) { return .some(hint) }
            return nil
        }
        guard pollInterval > 0 else { return answer() ?? nil }

        for wait in MassStoragePollSchedule.backoff(pollInterval: pollInterval, timeout: timeout) {
            // Described is final, even when the description classifies nothing: waiting on
            // cannot make an unnamed drive say more, it only delays its notice.
            if let described = answer() { return described }
            try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
        }
        return answer() ?? nil
    }

    /// A fresh, one-shot scan of every currently published device of this class, for the
    /// one matching the identity given, the same re-finding `matchingInterfaceClasses`
    /// does and for the same reason — the entry this device was first read from is
    /// exactly what may have gone stale by the time this runs.
    private static func matchingMassStorageHint(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?
    ) -> MassStorageResolution {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(Self.deviceClass), &iterator) == KERN_SUCCESS else {
            return .pending
        }
        defer { IOObjectRelease(iterator) }

        while case let candidate = IOIteratorNext(iterator), candidate != 0 {
            defer { IOObjectRelease(candidate) }
            let candidateVendor = uint16(candidate, "idVendor")
            let candidateProduct = uint16(candidate, "idProduct")
            let candidateLocation = uint32(candidate, "locationID")
            guard candidateVendor == vendorID, candidateProduct == productID, candidateLocation == locationID else { continue }
            return Self.massStorageResolution(candidate)
        }
        return .pending
    }

    /// A fresh, one-shot scan for the HID Usage Page/Usage of the device matching this
    /// identity — the same re-finding `matchingMassStorageHint` does, for the same
    /// reason: the `IOHIDDevice` object underneath a HID interface, unlike the interface
    /// itself, is not there yet at the instant a device first arrives.
    private static func matchingHIDUsage(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?
    ) -> (page: Int, usage: Int)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(Self.deviceClass), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while case let candidate = IOIteratorNext(iterator), candidate != 0 {
            defer { IOObjectRelease(candidate) }
            let candidateVendor = uint16(candidate, "idVendor")
            let candidateProduct = uint16(candidate, "idProduct")
            let candidateLocation = uint32(candidate, "locationID")
            guard candidateVendor == vendorID, candidateProduct == productID, candidateLocation == locationID else { continue }
            return Self.hidPrimaryUsage(candidate)
        }
        return nil
    }

    /// Whether this device resolved to `.hid` but has not yet had its Usage Page/Usage
    /// read — the same "not there yet" gap `isUnresolvedMassStorage` retries for, on the
    /// `IOHIDDevice` object rather than the disk description. A device that stays this
    /// way past `enrichedHIDUsage`'s own deadline is left exactly `.hid` — the honest,
    /// original answer, not a wrong specific guess.
    /// Polls (up to ~6s) for the serial ports of the same device, re-finding it by identity each time.
    private static func enrichedSerialPorts(
        vendorID: UInt16?, productID: UInt16?, locationID: UInt32?
    ) async -> [String] {
        for _ in 0..<120 {
            var iterator: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(Self.deviceClass), &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                while case let candidate = IOIteratorNext(iterator), candidate != 0 {
                    defer { IOObjectRelease(candidate) }
                    guard uint16(candidate, "idVendor") == vendorID, uint16(candidate, "idProduct") == productID,
                          uint32(candidate, "locationID") == locationID else { continue }
                    let ports = serialPorts(candidate)
                    if !ports.isEmpty { return ports }
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return []
    }

    private static func isUnresolvedHIDUsage(_ device: USBDevice) -> Bool {
        device.kind == .hid && device.detail.hidUsagePage == nil
    }

    /// Polls for the same device's HID Usage Page/Usage under a fresh registry entry each
    /// time — the same identity-based re-finding `enrichedMassStorageHint` rests on, and
    /// for a device this ambiguous at the device level, chained after that function's own
    /// interface retry rather than raced against it.
    ///
    /// Bounded far more tightly than `enrichedMassStorageHint`'s own 8-second worst case:
    /// there is no physical disk to wait on here, only the HID family's own software
    /// registration of a `IOHIDDevice`/`IOHIDInterface` pair, which the interface class
    /// itself (already retried for 400ms above) is the slower of the two steps in
    /// practice. 15 tries, 40ms apart — the same cadence `enrichedInterfaceClasses` uses —
    /// is paid by every HID device this resolves for at all, keyboard and mouse included,
    /// not only a gamepad, so it stays short on purpose.
    private static func enrichedHIDUsage(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?
    ) async -> (page: Int, usage: Int)? {
        for _ in 0..<15 {
            if let found = matchingHIDUsage(vendorID: vendorID, productID: productID, locationID: locationID) {
                return found
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return nil
    }

    /// A fresh, one-shot scan of every currently published device of this class, for the
    /// one matching the identity given — deliberately not the `io_service_t` this device
    /// was first read from, which is exactly what has gone stale by the time this runs.
    private static func matchingInterfaceClasses(
        vendorID: UInt16?,
        productID: UInt16?,
        locationID: UInt32?
    ) -> [UInt8]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(Self.deviceClass), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while case let candidate = IOIteratorNext(iterator), candidate != 0 {
            defer { IOObjectRelease(candidate) }
            let candidateVendor = uint16(candidate, "idVendor")
            let candidateProduct = uint16(candidate, "idProduct")
            let candidateLocation = uint32(candidate, "locationID")
            guard candidateVendor == vendorID, candidateProduct == productID, candidateLocation == locationID else { continue }
            return Self.interfaceClasses(candidate)
        }
        return nil
    }

    private static func read(_ service: io_service_t) -> USBDevice? {
        guard let name = string(service, "USB Product Name")
            ?? string(service, kUSBProductString)
            ?? registryName(service)
        else { return nil }

        return USBDevice(
            name: IOKitUSBDeviceSource.friendlyBusName(name),
            vendorName: string(service, "USB Vendor Name") ?? string(service, kUSBVendorString),
            isHub: IOObjectConformsTo(service, "IOUSBHostHubDevice") != 0,
            deviceClass: byte(service, "bDeviceClass"),
            deviceSubClass: byte(service, "bDeviceSubClass"),
            deviceProtocol: byte(service, "bDeviceProtocol"),
            interfaceClasses: Self.interfaceClasses(service),
            detail: Self.detail(service)
        )
    }

    /// Every interface's own `bInterfaceClass`, for the composite device whose device
    /// class names nothing — see `USBDevice.interfaceClasses`.
    ///
    /// Interfaces appear in the registry as `IOUSBHostInterface` children of the device,
    /// one level down; the recursion this shares with `storageMedium` goes no further
    /// than that in practice; the depth limit is only ever a backstop against a
    /// malformed tree, the same reason it exists there.
    private static func interfaceClasses(_ service: io_service_t) -> [UInt8] {
        var found: [UInt8] = []
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var depth = 0
        while case let child = IOIteratorNext(iterator), child != 0, depth < 64 {
            defer { IOObjectRelease(child); depth += 1 }
            if let interfaceClass = byte(child, "bInterfaceClass") {
                found.append(interfaceClass)
            }
        }
        return found
    }

    /// Everything else the registry entry will answer.
    ///
    /// Every read is best-effort. Most USB devices answer a handful of these and nothing
    /// else, and a line that cannot be filled is left out rather than guessed at.
    private static func detail(_ service: io_service_t) -> USBDeviceDetail {
        let required = number(service, "USBDeviceRequiredCurrent") ?? number(service, "MaxPowerRequired")
        let available = number(service, "USBDeviceAvailableCurrent")

        // A hub can never itself be a storage medium, and it is exactly the device this
        // walk used to run for on every hub arrival — reported live as part of why
        // connecting one took over a second: `storageMedium` recurses the whole registry
        // subtree below the device, and a hub's subtree is its downstream devices, which
        // during the very burst being reported are still busy enumerating. Skipped by a
        // class-conformance check, which is a fast C++ check with no registry IPC of its
        // own, rather than a registry property read.
        let isHub = IOObjectConformsTo(service, "IOUSBHostHubDevice") != 0
        let hidUsage = isHub ? nil : Self.hidPrimaryUsage(service)

        return USBDeviceDetail(
            productName: string(service, "USB Product Name") ?? string(service, kUSBProductString),
            vendorID: uint16(service, "idVendor"),
            productID: uint16(service, "idProduct"),
            speedCode: byte(service, "Device Speed"),
            requiredCurrent: required,
            availableCurrent: available,
            // The port answering with less than was asked for is the refusal itself; the
            // registry has no separate "denied" flag.
            requestedMoreThanAvailable: (required ?? 0) > (available ?? Int.max),
            mediumType: isHub ? nil : Self.storageMedium(service).medium,
            massStorageHint: isHub ? nil : Self.massStorageHint(service),
            serialNumber: string(service, "USB Serial Number") ?? string(service, kUSBSerialNumberString),
            // A hub's subtree holds whatever is plugged into it, so a hub would otherwise
            // claim its downstream adapter's port (seen live, 2026-12-08).
            serialPorts: (isHub || byte(service, "bDeviceClass") == 9) ? [] : Self.serialPorts(service),
            releaseVersion: uint16(service, "bcdDevice"),
            locationID: uint32(service, "locationID"),
            configurationCount: number(service, "bNumConfigurations"),
            specVersion: uint16(service, "bcdUSB"),
            isTunnelled: boolean(service, "IOUSBHostControllerIsTunnelled")
                ?? boolean(service, "Tunnelled") ?? false,
            // Unlike `mediumType` above, this one can genuinely apply to a hub — a hub
            // has a port too, and can be removable or built-in same as anything else. The
            // "Port info" checkbox in Settings → USB is what decides whether this line
            // shows; that promise has to hold for every device the checkbox covers,
            // hub included, so this is read unconditionally rather than skipped for
            // hubs the way the storage-medium walk is.
            isPortRemovable: Self.portProperty(service, "removable"),
            connectorType: Self.connectorType(service),
            hidUsagePage: hidUsage?.page,
            hidUsage: hidUsage?.usage
        )
    }

    /// The HID Usage Page/Usage macOS's own HID family already worked out for this
    /// device — read straight off the `IOHIDDevice`-family object the HID driver
    /// publishes a few levels under the interface, rather than parsing the raw Report
    /// Descriptor bytes this module already has no other reason to touch. Nil for
    /// anything that is not a HID interface, or whose HID object has not published these
    /// yet. Shares `interfaceClasses`' own recursive walk and depth backstop, and the
    /// same reasoning for skipping a hub's subtree that `storageMedium` rests on.
    private static func hidPrimaryUsage(_ service: io_service_t) -> (page: Int, usage: Int)? {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var found: [(page: Int, usage: Int)] = []
        var depth = 0
        while case let child = IOIteratorNext(iterator), child != 0, depth < 64 {
            defer { IOObjectRelease(child); depth += 1 }
            if let page = number(child, "PrimaryUsagePage"), let usage = number(child, "PrimaryUsage") {
                found.append((page, usage))
            }
        }
        // Every usage in the subtree, then the most telling one — not simply the first.
        //
        // A device can publish several: a real USB keyboard, read live 2026-09-07, has
        // two HID interfaces, one Generic Desktop/Keyboard and one Consumer Control for
        // its media keys, and nearly every keyboard is built that way. Returning
        // whichever the registry happened to hand over first made the answer depend on
        // enumeration order — that keyboard would have been announced as a remote
        // control had its Consumer interface come first.
        return HIDUsagePriority.preferred(from: found)
    }

    private static func storageMedium(_ service: io_service_t) -> (medium: String?, bsdName: String?) {
        // The medium — and the BSD device name alongside it — are properties of the disk,
        // which hangs several levels below the USB device: an enclosure, then a
        // mass-storage driver, then the disk itself. Six levels is deeper than any real
        // enclosure nests, and stops the walk being unbounded on a malformed tree.
        var medium: String?
        var bsdName: String?
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return (nil, nil) }
        defer { IOObjectRelease(iterator) }

        var depth = 0
        while case let child = IOIteratorNext(iterator), child != 0, depth < 64 {
            defer { IOObjectRelease(child); depth += 1 }
            if medium == nil,
               let characteristics = IORegistryEntryCreateCFProperty(
                   child, "Device Characteristics" as CFString, kCFAllocatorDefault, 0
               )?.takeRetainedValue() as? [String: Any],
               let type = characteristics["Medium Type"] as? String {
                medium = type
            }
            if bsdName == nil,
               let name = IORegistryEntryCreateCFProperty(
                   child, "BSD Name" as CFString, kCFAllocatorDefault, 0
               )?.takeRetainedValue() as? String {
                bsdName = name
            }
            if medium != nil, bsdName != nil { break }
        }
        return (medium, bsdName)
    }

    /// A flash drive, an SD card reader, or an external disk enclosure, told apart from a
    /// plain Mass Storage device by asking Disk Arbitration what it knows about the disk —
    /// the same technique Volume Monitor uses on a mounted volume's path, adapted here to
    /// a bare BSD device name (`DADiskCreateFromBSDName` rather than
    /// `DADiskCreateFromVolumePath`), since a USB disk need not have anything mounted for
    /// this to run.
    ///
    /// Independently reimplemented, not imported — see `USBMassStorageHint`'s own doc
    /// comment for why a monitor cannot reuse another monitor's types.
    /// Where a Mass Storage device's disk description stands.
    ///
    /// Told apart because "no answer yet" and "answered, and it says nothing useful" both used
    /// to come back as nil, and the first is worth waiting for while the second never changes:
    /// an unnamed pendrive is described within a moment and simply cannot be classified, yet it
    /// was polled for the whole eight seconds in case it might.
    enum MassStorageResolution {
        case pending
        case described(USBMassStorageHint?)
    }

    private static func massStorageHint(_ service: io_service_t) -> USBMassStorageHint? {
        if case .described(let hint) = massStorageResolution(service) { return hint }
        return nil
    }

    private static func massStorageResolution(_ service: io_service_t) -> MassStorageResolution {
        guard let bsdName = storageMedium(service).bsdName else { return .pending }
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return .pending }
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else { return .pending }
        guard let description = DADiskCopyDescription(disk) as? [String: Any] else { return .pending }
        let protocolName = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let mediaName = [
            description[kDADiskDescriptionMediaNameKey as String] as? String,
            description[kDADiskDescriptionDeviceModelKey as String] as? String
        ].compactMap { $0 }.joined(separator: " ")
        let sizeBytes = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value
        return .described(USBMassStorageHint.infer(protocolName: protocolName, mediaName: mediaName, sizeBytes: sizeBytes))
    }

    /// A property that lives on the *port* rather than on the device, so the walk goes up.
    ///
    /// Four levels: device, port, hub, controller. Anything further up is not this
    /// device's port any more.
    private static func portProperty(_ service: io_service_t, _ key: String) -> Bool? {
        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<4 {
            if let value = IORegistryEntryCreateCFProperty(current, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber {
                return value.boolValue
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(current)
            current = parent
        }
        return nil
    }

    private static func connectorType(_ service: io_service_t) -> Int? {
        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<4 {
            if let value = IORegistryEntryCreateCFProperty(current, "UsbConnector" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber {
                return value.intValue
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(current)
            current = parent
        }
        return nil
    }

    private static func number(_ service: io_service_t, _ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
    }

    /// Reads a property that is meant to fit in 16 bits and answers nil rather than a
    /// wrapped-around number when it does not — a vendor/product ID this is wrong for is
    /// a device this misidentifies, not a device this merely mislabels: `identity(...)`
    /// keys the composite-device interface cache on exactly these fields, so silently
    /// truncating one could fold two different real devices under the same cache entry.
    private static func uint16(_ service: io_service_t, _ key: String) -> UInt16? {
        guard let value = number(service, key), (0...Int(UInt16.max)).contains(value) else { return nil }
        return UInt16(value)
    }

    /// The 32-bit counterpart of `uint16(_:_:)`, for the same reason.
    private static func uint32(_ service: io_service_t, _ key: String) -> UInt32? {
        guard let value = number(service, key), (0...Int(UInt32.max)).contains(value) else { return nil }
        return UInt32(value)
    }

    private static func boolean(_ service: io_service_t, _ key: String) -> Bool? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.boolValue
    }

    private static func byte(_ service: io_service_t, _ key: String) -> UInt8? {
        guard let number = IORegistryEntryCreateCFProperty(
            service, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        return UInt8(truncatingIfNeeded: number.intValue)
    }

    /// Callout paths of the serial ports under a USB device (`IOSerialBSDClient`), sorted.
    private static func serialPorts(_ service: io_service_t) -> [String] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [String] = []
        var depth = 0
        while case let child = IOIteratorNext(iterator), child != 0, depth < 64 {
            defer { IOObjectRelease(child); depth += 1 }
            if let path = string(child, "IOCalloutDevice") { found.append(path) }
        }
        return found.sorted()
    }

    private static func string(_ service: io_service_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(
            service, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func registryName(_ service: io_service_t) -> String? {
        var name = [CChar](repeating: 0, count: 128) // io_name_t
        guard IORegistryEntryGetName(service, &name) == KERN_SUCCESS else { return nil }

        let bytes = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Modern macOS enumerates USB devices under the host family; the older class name
    /// no longer matches on Apple silicon.
    private static let deviceClass = "IOUSBHostDevice"
}

/// Which of the HID usages a device published says the most about what it *is*.
///
/// A device can publish several. A real USB keyboard, read live 2026-09-07, has two HID
/// interfaces — Generic Desktop/Keyboard and Consumer Control for its media keys — and
/// nearly every keyboard is built that way. Taking whichever the registry happened to
/// hand over first made the answer depend on enumeration order, and that keyboard would
/// have been announced as a remote control had its Consumer interface come first.
///
/// Its own type rather than a method on the private watcher, so a test can pin the
/// order, which is the whole point of it.
enum HIDUsagePriority {
    static func preferred(from found: [(page: Int, usage: Int)]) -> (page: Int, usage: Int)? {
        found.min { rank($0) < rank($1) }
    }

    /// Lowest first. Generic Desktop is where a device declares its real identity;
    /// Consumer Control is almost always a secondary collection bolted onto something
    /// else, so it ranks last of the three that are understood. Anything unrecognised
    /// ranks equal and so keeps its original position, leaving a device that publishes
    /// only usages nothing here knows about behaving exactly as it did before.
    private static func rank(_ entry: (page: Int, usage: Int)) -> Int {
        switch entry.page {
        case 0x01 where [0x02, 0x04, 0x05, 0x06, 0x08].contains(entry.usage): return 0
        case 0x0D where [0x01, 0x02].contains(entry.usage): return 1
        case 0x0C where entry.usage == 0x01: return 2
        default: return 3
        }
    }
}

/// How long `enrichedMassStorageHint` waits before each retry against a slow disk's
/// description, doubling from `pollInterval` and capped at one second, never running
/// past `timeout` in total.
///
/// Its own type rather than a method on the private watcher, so a test can pin the
/// schedule directly — whether it starts fast, backs off, respects the cap, and never
/// overruns the deadline — with no IOKit call and no real disk needed for any of it.
///
/// Backed off rather than polled at a flat interval: a flat 250ms interval over an
/// 8-second worst case means up to 32 full-system `IOServiceGetMatchingServices` scans
/// for one device, several times over if more than one Mass Storage device is ambiguous
/// at once — most likely exactly when this runs hardest, the startup sweep reading in
/// everything already connected in a burst. Doubling the wait after each miss cuts that
/// repeated system-wide enumeration to a handful of tries without giving up any of the
/// 8-second worst-case bound a slow enclosure still gets — see
/// `IOKitUSBDeviceSource.enrichedMassStorageHint`'s own doc comment for where that bound
/// itself was measured.
///
/// The one-second cap keeps this a *poll*, not a long-shot single retry: even fully
/// backed off, a device is still checked roughly once a second, so the doubling only
/// ever trades a little detection latency for far fewer scans, not the other way
/// around. Uncapped doubling from a 2-second timeout would reach that timeout in three
/// tries either way; the cap only changes anything once the schedule has run long
/// enough for it to matter.
enum MassStoragePollSchedule {
    static func backoff(pollInterval: TimeInterval, timeout: TimeInterval) -> [TimeInterval] {
        guard pollInterval > 0, timeout > 0 else { return [] }
        let cap = max(pollInterval, 1.0)
        var schedule: [TimeInterval] = []
        var elapsed: TimeInterval = 0
        var interval = pollInterval
        while elapsed < timeout {
            let wait = min(interval, cap, timeout - elapsed)
            schedule.append(wait)
            elapsed += wait
            interval = min(interval * 2, cap)
        }
        return schedule
    }
}
