import Foundation

/// One CUPS destination's state, as of one poll — enough to notice a connect/disconnect,
/// an OK↔problem transition, a rejecting-jobs transition, or the default printer changing.
public struct PrinterSnapshot: Sendable, Equatable {
    public let name: String
    public let isDefault: Bool
    /// Raw IPP `printer-state-reasons`, e.g. `"none"` or `"media-empty-warning,toner-low-warning"`.
    public let stateReasons: String
    public let isRejectingJobs: Bool
    public let location: String?
    public let makeAndModel: String?
    /// Derived from the device URI's scheme: how the printer is actually reached.
    public let connection: String?
    public let isShared: Bool
    /// The capabilities worth naming, already in words — e.g. "Color, Duplex, Scanner (MFP)".
    public let capabilities: String?
    /// Toner, ink, staples — whatever the printer reports about its consumables.
    public let supplies: [PrinterSupply]
    /// Where CUPS says the printer is: `usb://…`, `ipp://…`, `dnssd://…`. What is asked to find out whether
    /// the printer itself is there, since a queue exists as soon as a driver is installed.
    public let deviceURI: String?
    /// Whether the printer itself can be reached right now, as opposed to only having a queue.
    ///
    /// A queue is what installing a driver leaves behind, and it stays whether or not the printer is
    /// switched on, plugged in or on this network. Only a printer that is present is worth announcing —
    /// this is a hardware monitor, and a driver is not hardware.
    public let isPresent: Bool

    public init(
        name: String,
        isDefault: Bool,
        stateReasons: String,
        isRejectingJobs: Bool,
        location: String? = nil,
        makeAndModel: String? = nil,
        connection: String? = nil,
        isShared: Bool = false,
        capabilities: String? = nil,
        supplies: [PrinterSupply] = [],
        deviceURI: String? = nil,
        isPresent: Bool = true
    ) {
        self.name = name
        self.isDefault = isDefault
        self.stateReasons = stateReasons
        self.isRejectingJobs = isRejectingJobs
        self.location = location
        self.makeAndModel = makeAndModel
        self.connection = connection
        self.isShared = isShared
        self.capabilities = capabilities
        self.supplies = supplies
        self.deviceURI = deviceURI
        self.isPresent = isPresent
    }

    /// The same printer, with the answer to whether it is there.
    public func withPresence(_ present: Bool) -> PrinterSnapshot {
        PrinterSnapshot(
            name: name, isDefault: isDefault, stateReasons: stateReasons, isRejectingJobs: isRejectingJobs,
            location: location, makeAndModel: makeAndModel, connection: connection, isShared: isShared,
            capabilities: capabilities, supplies: supplies, deviceURI: deviceURI, isPresent: present
        )
    }
}


public enum PrinterSourceEvent: Sendable, Equatable {
    /// The full current CUPS destination list — not a delta. There is no push notification
    /// for CUPS's printer list changing, so this is always the result of a poll; the
    /// monitor is what turns it into connect/disconnect/error/default/rejecting events.
    case snapshot([PrinterSnapshot])
    /// The jobs CUPS currently has, and the ones it has recently finished with.
    ///
    /// Both lists together rather than one at a time, because a job leaving the active
    /// list is not enough to say what happened to it: printed, cancelled and aborted all
    /// look identical from the active list alone, and they are not the same news.
    case jobs(active: [PrintJob], recentlyEnded: [PrintJob])
}

public protocol PrinterSource: Sendable {
    func changes() -> AsyncStream<PrinterSourceEvent>
}
