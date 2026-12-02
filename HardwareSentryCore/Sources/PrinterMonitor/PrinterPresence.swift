import Foundation
import IOKit
import Network

/// How to find out whether a printer is really there, worked out from the address CUPS keeps for it.
public enum PrinterReach: Sendable, Equatable {
    /// A printer on a USB cable: it is there if the cable is plugged into a switched-on printer.
    case usb(model: String?, serial: String?)
    /// A printer answering on a network port.
    case tcp(host: String, port: UInt16)
    /// An AirPrint / Bonjour printer, found by its service name.
    case bonjour(name: String, type: String, domain: String)
    /// An address this cannot judge — a file, Bluetooth, a backend nobody has written about. Treated as
    /// present, because saying nothing about a printer that is there is worse than a wrong "connected".
    case unknown

    /// Reads a CUPS device URI.
    public static func from(deviceURI uri: String?) -> PrinterReach {
        guard let uri, let scheme = uri.split(separator: ":", maxSplits: 1).first?.lowercased() else { return .unknown }
        guard let components = URLComponents(string: uri) else { return .unknown }

        switch scheme {
        case "usb":
            // usb://Make/Model%20Name?serial=ABC123
            let model = components.path.split(separator: "/").last.map(String.init)?.removingPercentEncoding
            let serial = components.queryItems?.first { $0.name.lowercased() == "serial" }?.value
            return .usb(model: (model?.isEmpty ?? true) ? nil : model, serial: (serial?.isEmpty ?? true) ? nil : serial)
        case "ipp", "ipps", "http", "https", "socket", "lpd":
            guard let host = components.host, !host.isEmpty else { return .unknown }
            let fallback: [String: UInt16] = ["ipp": 631, "ipps": 631, "http": 80, "https": 443, "socket": 9100, "lpd": 515]
            guard let port = components.port.map({ UInt16($0) }) ?? fallback[scheme] else { return .unknown }
            return .tcp(host: host, port: port)
        case "dnssd":
            // dnssd://Printer%20Name._ipp._tcp.local./?uuid=…
            guard let host = components.host ?? uri.dropFirst("dnssd://".count).split(separator: "/").first.map(String.init),
                  let decoded = host.removingPercentEncoding,
                  let marker = decoded.range(of: "._") else { return .unknown }
            let name = String(decoded[..<marker.lowerBound])
            let rest = decoded[decoded.index(after: marker.lowerBound)...]
            let labels = rest.split(separator: ".").map(String.init)
            guard labels.count >= 2, !name.isEmpty else { return .unknown }
            let type = "\(labels[0]).\(labels[1])"
            let domain = labels.count > 2 ? labels[2] : "local"
            return .bonjour(name: name, type: type, domain: domain)
        default:
            return .unknown
        }
    }
}

/// A printer on a USB port, as the registry shows it.
public struct USBPrinterDevice: Sendable, Equatable {
    public let name: String?
    public let vendor: String?
    public let serial: String?

    public init(name: String?, vendor: String?, serial: String?) {
        self.name = name
        self.vendor = vendor
        self.serial = serial
    }
}

public enum PrinterPresenceRules {
    /// Whether a USB print queue has its printer attached.
    ///
    /// By serial number when both sides have one, by model name otherwise. If neither can be matched but
    /// there is exactly one queue and exactly one printer on the ports, they are taken to be each other —
    /// a renamed driver should not make a plugged-in printer invisible.
    public static func usbIsPresent(model: String?, serial: String?, devices: [USBPrinterDevice], usbQueueCount: Int) -> Bool {
        if let serial, devices.contains(where: { $0.serial.map { normalised($0) == normalised(serial) } ?? false }) {
            return true
        }
        if let model, !normalised(model).isEmpty {
            let wanted = normalised(model)
            for device in devices {
                guard let name = device.name.map(normalised), !name.isEmpty else { continue }
                if name.contains(wanted) || wanted.contains(name) { return true }
            }
        }
        return usbQueueCount == 1 && devices.count == 1
    }

    static func normalised(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

/// Finds out whether one printer is there.
public protocol PrinterReachProbe: Sendable {
    func isPresent(_ reach: PrinterReach, usbQueueCount: Int) async -> Bool
}

/// Asks the machine: the USB registry for cabled printers, a connection attempt for the rest.
public struct SystemPrinterProbe: PrinterReachProbe {
    private let timeout: Duration

    public init(timeout: Duration = .seconds(2)) {
        self.timeout = timeout
    }

    public func isPresent(_ reach: PrinterReach, usbQueueCount: Int) async -> Bool {
        switch reach {
        case .unknown:
            return true
        case .usb(let model, let serial):
            return PrinterPresenceRules.usbIsPresent(
                model: model, serial: serial, devices: Self.usbPrinters(), usbQueueCount: usbQueueCount
            )
        case .tcp(let host, let port):
            guard let port = NWEndpoint.Port(rawValue: port) else { return false }
            return await connects(to: .hostPort(host: NWEndpoint.Host(host), port: port))
        case .bonjour(let name, let type, let domain):
            return await connects(to: .service(name: name, type: type, domain: domain, interface: nil))
        }
    }

    /// Every printer-class device on the USB ports right now.
    static func usbPrinters() -> [USBPrinterDevice] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var found: [USBPrinterDevice] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard int(entry, "bInterfaceClass") == 7 else { continue } // printer class
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            found.append(USBPrinterDevice(
                name: string(parent, "USB Product Name") ?? string(parent, "kUSBProductString"),
                vendor: string(parent, "USB Vendor Name") ?? string(parent, "kUSBVendorString"),
                serial: string(parent, "USB Serial Number") ?? string(parent, "kUSBSerialNumberString")
            ))
        }
        return found
    }

    private static func string(_ entry: io_registry_entry_t, _ key: String) -> String? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }

    private static func int(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }

    /// Whether a connection to the endpoint is accepted before the timeout.
    private func connects(to endpoint: NWEndpoint) async -> Bool {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = ConnectionGate(continuation)
            let connection = NWConnection(to: endpoint, using: .tcp)
            gate.onFinish { connection.cancel() }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: gate.finish(true)
                case .waiting, .failed, .cancelled: gate.finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { gate.finish(false) }
        }
    }
}

private final class ConnectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var cleanup: (@Sendable () -> Void)?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func onFinish(_ cleanup: @escaping @Sendable () -> Void) {
        lock.lock()
        let done = continuation == nil
        if !done { self.cleanup = cleanup }
        lock.unlock()
        if done { cleanup() }
    }

    func finish(_ value: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        let after = cleanup
        cleanup = nil
        lock.unlock()
        pending?.resume(returning: value)
        after?()
    }
}

/// Turns the queues CUPS lists into the printers that are really there, steadily.
///
/// A printer is declared present on the first sight of it, and absent only after two failed looks in a
/// row, so a printer that misses one answer — busy, asleep, a dropped packet — is not reported leaving
/// and coming back. The first look decides alone: a driver left behind by a printer that is not here must
/// not be announced as connected at launch just because nobody has looked twice yet.
public actor PrinterPresenceTracker {
    private let probe: any PrinterReachProbe
    private var misses: [String: Int] = [:]
    private var believed: [String: Bool] = [:]

    public init(probe: any PrinterReachProbe = SystemPrinterProbe()) {
        self.probe = probe
    }

    public func resolve(_ printers: [PrinterSnapshot]) async -> [PrinterSnapshot] {
        let usbQueues = printers.filter {
            if case .usb = PrinterReach.from(deviceURI: $0.deviceURI) { return true }
            return false
        }.count

        let probe = self.probe
        let answers = await withTaskGroup(of: (String, Bool).self) { group -> [String: Bool] in
            for printer in printers {
                let reach = PrinterReach.from(deviceURI: printer.deviceURI)
                group.addTask { (printer.name, await probe.isPresent(reach, usbQueueCount: usbQueues)) }
            }
            var result: [String: Bool] = [:]
            for await (name, present) in group { result[name] = present }
            return result
        }

        var resolved: [PrinterSnapshot] = []
        for printer in printers {
            let present = answers[printer.name] ?? true
            let wasPresent = believed[printer.name]
            let decision: Bool
            if present {
                misses[printer.name] = 0
                decision = true
            } else if wasPresent == nil {
                decision = false
            } else {
                let count = (misses[printer.name] ?? 0) + 1
                misses[printer.name] = count
                decision = count < 2 ? (wasPresent ?? false) : false
            }
            believed[printer.name] = decision
            resolved.append(printer.withPresence(decision))
        }
        let names = Set(printers.map(\.name))
        believed = believed.filter { names.contains($0.key) }
        misses = misses.filter { names.contains($0.key) }
        return resolved
    }
}
