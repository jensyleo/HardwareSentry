import AppKit
import BluetoothMonitor
import SentryContract
import SignalCore
import SwiftUI
import SystemIcons
import ThermalMonitor

/// Which notifications a person wants, module by module.
///
/// Specific to this application, unlike the appearance screen next to it: the list comes
/// from the monitors this application happens to run, so it could not live in the
/// notification package without that package knowing about hardware.
///
/// A list of modules beside the selected one's settings, rather than every module's events
/// in one long scroll. Thirteen monitors raise more than fifty events between them; in a
/// single column, changing one setting means hunting for it, and the module a row belongs
/// to is only knowable by scrolling back up to the nearest heading.
struct EventSettingsView: View {
    @Bindable var model: EventSettingsModel
    @Bindable var iconOverrides: IconOverrideStore
    @Bindable var iconSources: IconSourceModel
    @Bindable var tuning: MonitorTuningModel
    /// Fires one thermal transition on demand. See `ThermalSimulator`.
    let simulateThermal: (ThermalState, ThermalState) -> Void
    /// Fires one of a module's own declared events on demand. See `GenericEventSimulator`.
    let simulateEvent: (MonitorEventDescription, NotificationCategory) -> Void
    let simulate: (MonitorSimulation) -> Void
    /// Reads the battery now, rather than waiting for the next scheduled check.
    let checkBatteryHealthNow: () -> Void
    /// Checks the serial-adapter vendor list now, rather than waiting for the schedule.
    let checkSerialVendorUpdateNow: () -> Void

    /// Owned by the settings window, so another tab can send somebody here.
    @Binding var selection: String?
    /// Which of the selected module's tabs is showing, by name.
    ///
    /// Held here rather than inside the panel so it survives switching module: somebody
    /// working through the icons of one module after another should not be dropped back
    /// onto the first tab every time they change module. A name that the next module does
    /// not have falls back to its first tab.
    @Binding var pane: String
    /// An event to scroll to and flash when this tab is opened from the Preview tab.
    @Binding var highlightedEvent: String?

    var body: some View {
        VStack(spacing: 0) {
            PerformancePicker(model: model)
            splitView
        }
    }

    /// A list beside a panel, laid out by hand rather than with `NavigationSplitView`.
    ///
    /// A split view assumes it fills its window and reserves a toolbar's height at the top
    /// of each column. This one sits under the performance picker instead, so from macOS 26
    /// that reserved strip was drawn as a blurred bar across the top of the panel, hiding
    /// the module's tabs beneath it. Nothing here needs what the split view adds — a
    /// collapsible sidebar is no use in a settings window — so the plain layout does the job
    /// without the strip.
    private var splitView: some View {
        HStack(spacing: 0) {
            List(model.modules, selection: $selection) { module in
                ModuleRow(module: module, model: model, iconOverrides: iconOverrides, iconSources: iconSources)
                    .tag(module.id)
            }
            .listStyle(.sidebar)
            .frame(width: 200)
            .task { await iconSources.loadModuleImages() }

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            await model.load()
            // Something is always selected, so the screen never opens on an empty panel
            // that gives no clue what to do next.
            if selection == nil { selection = model.modules.first?.id }
        }
    }

    @ViewBuilder
    private var detail: some View {
            if let module = model.modules.first(where: { $0.id == selection }) {
                ModuleDetail(module: module, model: model, iconOverrides: iconOverrides, iconSources: iconSources, tuning: tuning, simulateThermal: simulateThermal, simulateEvent: simulateEvent, simulate: simulate, checkBatteryHealthNow: checkBatteryHealthNow, checkSerialVendorUpdateNow: checkSerialVendorUpdateNow, pane: $pane, highlightedEvent: $highlightedEvent)
            } else {
                ContentUnavailableView(
                    "Choose a Module",
                    systemImage: "sidebar.left",
                    description: Text("Pick one on the left to choose which of its notifications arrive.")
                )
            }
    }
}

/// How much of the application runs, as one choice rather than thirteen.
///
/// Above the module list, not inside it, because it is about all of them at once — and
/// because it is the first thing to decide: which modules run at all comes before which of
/// their notifications arrive.
private struct PerformancePicker: View {
    @Bindable var model: EventSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Profiles")
                .font(.headline)

            Picker("", selection: Binding(
                get: { model.performanceMode },
                set: { model.setPerformanceMode($0) }
            )) {
                // In the original's order, which puts the two presets between the extremes
                // rather than in the enum's own numbering.
                ForEach([
                    EventSettingsModel.PerformanceMode.minimal,
                    .recommended,
                    .all,
                    .custom
                ]) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            .labelsHidden()

            Text(model.performanceMode.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 10)
        Divider()
    }
}

/// One module in the list: its artwork, its name, and whether it is running at all.
private struct ModuleRow: View {
    let module: MonitorDescription
    @Bindable var model: EventSettingsModel
    @Bindable var iconOverrides: IconOverrideStore
    @Bindable var iconSources: IconSourceModel

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: Self.icon(for: module, overrides: iconOverrides, systemImage: iconSources.moduleImage(for: module.category)))
            Text(module.category.rawValue)
            Spacer()
            // The module's own switch, here rather than duplicated on the panel: two
            // controls for one setting invites the question of whether they are the same
            // setting, and the answer being "yes" does not stop it being asked.
            Toggle("", isOn: Binding(
                get: { model.isEnabled(module.category) },
                set: { model.setEnabled($0, for: module.category) }
            ))
            .labelsHidden()
            .help("Switching this off stops the module watching altogether, rather than only silencing it.")
        }
        .opacity(model.isEnabled(module.category) ? 1 : 0.55)
    }

    /// Whatever was chosen for this module, or what the module says it looks like — its
    /// first event's artwork unless it named something better, which a module covering
    /// several unrelated things has to.
    @MainActor
    private static func icon(for module: MonitorDescription, overrides: IconOverrideStore, systemImage: NSImage?) -> NSImage {
        // An override is a symbol name or a path; both become artwork the same way the
        // dispatcher resolves them when a notification fires.
        let override = overrides.override(for: IconOverrideStore.moduleIconEvent, in: module.category)
        let chosen: NSImage? = switch override {
        case .symbol(let name): NotificationIcon.symbol(name).image(side: 18)
        case .file(let path): NSImage(contentsOfFile: path)?.resized(toFit: 18)
        case .original, nil: nil
        }
        // Any choice made for the module — including "the app's own" — beats "System",
        // as it does for notifications.
        return chosen
            ?? (override == nil ? systemImage?.resized(toFit: 18) : nil)
            ?? module.icon.image(side: 18)
            ?? NSImage(systemSymbolName: "square.dashed", accessibilityDescription: nil)?.resized(toFit: 18)
            ?? NSImage(size: NSSize(width: 18, height: 18))
    }
}

/// The tabs a module's settings are split across.
///
/// One per subject the module declared, plus icons. Two things drove this. A module that
/// covers several subjects — Network raises thirty-one notifications and offers thirty
/// optional lines across Wi-Fi, wired links, VPN, addresses and system configuration — is
/// unreadable as one scroll, and the subject a row belongs to is only knowable by scrolling
/// back to the nearest heading. And icons are chosen once and then left alone, while the
/// switches are changed often, so a picker on every row makes the list of switches twice
/// as tall as it needs to be for the sake of something nobody is looking at.
enum ModulePane {
    static let iconsTitle = "Icons"
    /// What an ungrouped module's one subject tab is called.
    static let plainTitle = "Notifications"

    /// The tab names for one module, in the order the module declared its subjects.
    static func titles(for module: MonitorDescription) -> [String] {
        let subjects = module.eventGroups.map { $0.title ?? plainTitle }
        return subjects + [iconsTitle]
    }
}

/// Everything for one module: which of its notifications arrive, how much each message
/// says, and what each one looks like.
private struct ModuleDetail: View {
    let module: MonitorDescription
    @Bindable var model: EventSettingsModel
    @Bindable var iconOverrides: IconOverrideStore
    @Bindable var iconSources: IconSourceModel
    @Bindable var tuning: MonitorTuningModel
    let simulateThermal: (ThermalState, ThermalState) -> Void
    let simulateEvent: (MonitorEventDescription, NotificationCategory) -> Void
    let simulate: (MonitorSimulation) -> Void
    let checkBatteryHealthNow: () -> Void
    let checkSerialVendorUpdateNow: () -> Void
    @Binding var pane: String
    @Binding var highlightedEvent: String?

    private var titles: [String] { ModulePane.titles(for: module) }

    /// The tab actually showing. A name carried over from a module that had it and this
    /// one does not falls back to the first, so the panel is never blank.
    private var currentTitle: String {
        titles.contains(pane) ? pane : (titles.first ?? ModulePane.iconsTitle)
    }

    var body: some View {
        Group {
            if currentTitle == ModulePane.iconsTitle {
                iconsPane
            } else {
                subjectPane(named: currentTitle)
            }
        }
        // Above the form rather than inside it: this chooses which form is showing, so it
        // is not one of the settings. A safe-area inset rather than a plain stack: from
        // macOS 26 a scrolling form draws a blurred edge across the top of its column, and
        // a control merely stacked above the form ended up underneath that blur —
        // reported as a thick bar hiding the tabs. An inset is laid out by the form itself,
        // which keeps it clear of its own edge effect and scrolls the content beneath it.
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("", selection: Binding(get: { currentTitle }, set: { pane = $0 })) {
                ForEach(titles, id: \.self) { title in
                    Text(title).tag(title)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .navigationTitle(module.category.rawValue)
    }

    // MARK: - One subject

    /// The optional lines that belong to one subject.
    ///
    /// Only the lines: whether a notification arrives at all is a checkbox beside its icon,
    /// which is where somebody picking through notifications is already looking, and it
    /// keeps this list to one question — how much does the message say.
    private func subjectPane(named title: String) -> some View {
        let fields = module.fieldGroups
            .first { ($0.title ?? ModulePane.plainTitle) == title }?
            .rows ?? []

        return Form {
            // A tab that is about something other than a list of lines — how often to
            // look, or a paragraph explaining how the detection works — says so here,
            // above its fields.
            if let note = ModuleNotes.note(for: module.category, group: title) {
                Section {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if module.category.rawValue == "Power", title == titles.first {
                Section("Repeat and re-check") {
                    Toggle("Repeat the power status periodically", isOn: $tuning.repeatsPowerStatus)
                    if tuning.repeatsPowerStatus {
                        // Steppers rather than sliders throughout this section: these are
                        // numbers somebody arrives with ("every fifteen minutes", "every
                        // thirty days"), not ones they want to find by feel.
                        Stepper(
                            "Every \(Int(tuning.refireMinutes)) minutes",
                            value: $tuning.refireMinutes,
                            in: 1...1440,
                            step: 5
                        )
                        Toggle("Only while on battery", isOn: $tuning.refireOnlyOnBattery)
                    }

                    Toggle("Check the battery's health regularly", isOn: $tuning.checksBatteryHealth)
                    if tuning.checksBatteryHealth {
                        Stepper(
                            "Every \(Int(tuning.healthCheckDays)) days",
                            value: $tuning.healthCheckDays,
                            in: 1...365,
                            step: 1
                        )
                        Text("Reports only when the reading has moved, so a battery that is holding up stays quiet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Notify every", isOn: $tuning.notifiesHealthReminder)
                    if tuning.notifiesHealthReminder {
                        Stepper(
                            "\(Int(tuning.healthNotifyHours)) hours",
                            value: $tuning.healthNotifyHours,
                            in: 1...24,
                            step: 1
                        )
                        Text("Repeats the same cycle count and health figure on this shorter schedule, whether or not they have moved — separate from the check above, which only speaks up when something changed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Button("Check Now", action: checkBatteryHealthNow)
                        Spacer()
                        if let last = tuning.lastBatteryCheck {
                            Text("Last checked \(last.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if module.category.rawValue == "Volume", title == titles.first {
                Section("Low disk space") {
                    Stepper(
                        "Warn when free space falls below \(Int(tuning.lowSpacePercent))%",
                        value: $tuning.lowSpacePercent,
                        in: 1...50,
                        step: 1
                    )
                    Text("Recovery is announced five points higher, so a volume hovering around the line is not reported over and over.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Network drives") {
                    slider(
                        "Check that the server answers every",
                        value: $tuning.volumeReachabilitySeconds,
                        range: 5...60,
                        caption: "macOS keeps a network drive mounted when its server disappears, so it never says so itself. Each mounted network drive's server is asked on this schedule (5 – 60 s); after one failed answer it is asked again a few seconds later, and only two in a row are reported — \u{201C}Not Responding\u{201D}, and \u{201C}Responding Again\u{201D} when it comes back. A change in the network brings the next check forward. It is one connection to the server's own port, so nothing is read from the drive. Takes effect the next time the application starts."
                    )
                }

                Section("Free-space polling") {
                    slider(
                        "Re-check every",
                        value: $tuning.volumeFreeSpaceSeconds,
                        range: 30...1800,
                        caption: "There is no notification for free space changing, so every mounted volume is asked on a schedule (30 s – 30 min). The heaviest of this application's polling loops — a disk read per mounted volume — which is why it defaults to five minutes rather than something tighter. Takes effect the next time the application starts."
                    )
                }
            }

            if module.category.rawValue == "Scanner", title == titles.first {
                Section("Status polling") {
                    Stepper(
                        "Ask what it is doing every \(Int(tuning.scannerStatusSeconds))s",
                        value: $tuning.scannerStatusSeconds,
                        in: 2...300,
                        step: 1
                    )
                    Text("Only when the scan and feeder notifications are switched on, and only for scanners that speak AirScan. Each check is one request to the scanner, so a short interval is real traffic. Takes effect the next time the application starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if module.category.rawValue == "Display", title == titles.first {
                Section("Early physical-link detection (experimental)") {
                    Text("A cable can be plugged in seconds before macOS has a display to report. The kernel log mentions the link first, so it is read as an early warning — before \u{201C}Display Connected\u{201D}, not instead of it. Experimental because it depends on log wording that Apple has never documented and can change in any update; when it stops matching, the early notice simply stops arriving and nothing else is affected. Whether it arrives at all is the \u{201C}Video link detected\u{201D} checkbox on the Icons tab.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    slider(
                        "Poll every",
                        value: $tuning.videoLinkSeconds,
                        range: 1...60,
                        caption: "How often the system log is checked for a video link (1–60 s). Only used while \u{201C}Video link detected\u{201D} is switched on."
                    )
                }
            }

            if module.category.rawValue == "USB", title == titles.first {
                Section {
                    Toggle("Ignore identified devices without their own icon", isOn: $tuning.usbIgnoresIdentifiedGenericDevices)
                    Text("A hub commonly enumerates its own internal interfaces alongside itself \u{2014} a Billboard or a Communications chip, most often \u{2014} which have a real, named class but no row of their own here, and so read as \u{201C}USB Device Connected\u{201D} the same way a device nothing at all is known about does. Off by default: the generic row has always meant every device with no row of its own. On, it narrows to devices nothing is known about at all \u{2014} a device whose \u{201C}Type\u{201D} would show something, however obscure, no longer counts as generic.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Wireless dongles") {
                    Toggle("Tell a Bluetooth dongle apart from a plain wireless controller", isOn: $tuning.usbDetectsBluetoothAdapters)
                    Text("Reads a `0xE0` device's own subclass/protocol \u{2014} USB-IF's standard signature for a Bluetooth radio, not a guess. Off falls back to the plain \u{201C}Wireless Controller\u{201D} row it used to show. On by default.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Guess a WiFi dongle by its vendor", isOn: $tuning.usbDetectsWiFiAdapters)
                    Text("There is no USB class for WiFi, so this is a vendor-ID guess (Realtek, MediaTek, Ralink, Atheros, Broadcom, TP-Link) rather than something the device says outright \u{2014} these vendors also sell plenty that is not WiFi, so it can occasionally mislabel one of those too. Off leaves such a device unclassified, as it was before this existed. On by default.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Serial/debug adapter vendors") {
                    Toggle("Check for new vendors automatically", isOn: $tuning.usbSerialVendorAutoUpdate)
                    if tuning.usbSerialVendorAutoUpdate {
                        Stepper(
                            "Every \(Int(tuning.usbSerialVendorUpdateDays)) days",
                            value: $tuning.usbSerialVendorUpdateDays,
                            in: 1...365,
                            step: 1
                        )
                    }
                    Text("A device like an FTDI or Silicon Labs USB-serial bridge, or a SEGGER J-Link/ST-Link debug probe, uses a USB class byte that says nothing about what it is \u{2014} the only way to tell it apart from any other unclassifiable device is by who made it. Built into the app is a fixed list of the common ones; this adds to that list from usb.ids, the Linux USB ID Repository's own vendor list — community-maintained, not by this application — mirrored at the URL below. Broader than just serial/debug vendors: once updated, any device whose class byte says nothing but whose vendor usb.ids recognises can read as “Serial/Debug Adapter” too.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Update URL").font(.headline)
                        HStack {
                            TextField("URL", text: $tuning.usbSerialVendorUpdateURLString)
                                .textFieldStyle(.roundedBorder)
                            Button("Restore Default") { tuning.restoreSerialVendorUpdateURLDefault() }
                        }
                        Text("Where \u{201C}Check Now\u{201D} and the automatic schedule actually fetch from — Gentoo's mirror of usb.ids by default, editable to point at any other copy, in the same “XXXX  Vendor Name” format.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Button("Check Now", action: checkSerialVendorUpdateNow)
                        Spacer()
                        if let last = tuning.lastSerialVendorUpdate {
                            Text("Last checked \(last.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let status = tuning.serialVendorUpdateStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Mass Storage detection") {
                    Toggle("Wait for a slow disk to resolve its own kind", isOn: $tuning.massStorageDetectionEnabled)
                    Text("Off skips the retry outright \u{2014} an ambiguous disk (USB Drive, SD Card or External Disk not yet told apart) is announced immediately as generic \u{201C}Mass Storage\u{201D}, and no background task ever polls for it. For a Mac where that extra, per-connection work is not worth waiting for the more specific icon; on by default. Takes effect the next time the application starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if tuning.massStorageDetectionEnabled {
                        slider(
                            "Poll interval",
                            value: $tuning.massStoragePollMilliseconds,
                            range: 100...2000,
                            caption: "How soon an external disk's own description is first re-checked while its kind is still unresolved, and how far apart the earliest re-checks are (100–2000 ms). A disk that resolves before the first check pays none of this wait; a shorter interval only speeds up the ones that don\u{2019}t. Later checks space out on their own from here \u{2014} up to once a second \u{2014} so a disk that takes a while is not re-checked dozens of times over.",
                            unit: "ms"
                        )
                        slider(
                            "Give up after",
                            value: $tuning.massStorageTimeoutSeconds,
                            range: 2...20,
                            caption: "The longest USB Monitor waits for a slow disk\u{2019}s description before showing it generically as \u{201C}Mass Storage\u{201D} instead (2\u{2013}20 s). Measured at 8 s against a real, unusually slow enclosure \u{2014} lowering it risks that same device going generic again. Volume Monitor's own \u{201C}Volume Mounted\u{201D} notice does not wait for this at all, so a slow disk can still show as mounted before USB Monitor names it specifically; see TODO.md."
                        )
                    }
                }
            }

            if module.category.rawValue == "Camera", title == titles.first {
                Section {
                    Toggle("Notify for USB devices independently of USB Monitor", isOn: $tuning.notifiesUSBCameraDevices)
                    Text("A USB webcam always gets its own, correctly-worded notice here \u{2014} \u{201C}Webcam Connected,\u{201D} not \u{201C}Camera Connected\u{201D} \u{2014} regardless of this switch. On by default: USB Monitor's own generic notice for the same device fires too, the full detail of a redundant pair. Switch off to fold that generic notice away and keep only this module's own.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Notify for virtual devices", isOn: $tuning.notifiesVirtualCameraDevices)
                    Text("A camera an app makes up \u{2014} OBS Virtual Camera, a video-call plugin \u{2014} is software rather than a camera that arrived, off by default for the same reason as Audio's equivalent switch. An iPhone used as a webcam is unaffected: Continuity Camera reports its own transport, never this one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if module.category.rawValue == "Gamepad", title == titles.first {
                Section {
                    Toggle("Notify for USB devices independently of USB Monitor", isOn: $tuning.notifiesUSBGamepadDevices)
                    Text("This module's own notice \u{2014} \u{201C}Game Controller Connected,\u{201D} with its type, player index and battery — always fires, from Apple's GameController framework, regardless of this switch. On by default: USB Monitor's own \u{201C}Gamepad/Joystick Connected\u{201D} for the same physical device fires too, a plainer duplicate. Switch off to fold that one away and keep only this module's own, richer notice.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if module.category.rawValue == "Audio", title == titles.first {
                Section {
                    slider(
                        "Volume Critical threshold",
                        value: $tuning.audioVolumeCriticalPercent,
                        range: 50...100,
                        caption: "Warn when the default output goes above this level. It re-arms ten points below, so hovering at the line does not warn twice.",
                        unit: "%"
                    )

                    // Same relative order as Camera's own pair of switches below: the
                    // USB-independence one first, the virtual-device one second — a
                    // person comparing the two tabs should find the same switch in the
                    // same place, not have to reread each one to tell which is which.
                    Toggle("Notify for USB devices independently of USB Monitor", isOn: $tuning.notifiesUSBAudioDevices)
                    Text("A USB audio interface always gets its own notice here \u{2014} sample rate, channel count, whether it became the default \u{2014} regardless of this switch. On by default: USB Monitor's own generic notice for the same device fires too, the full detail of a redundant pair. Switch off to fold that generic notice away and keep only this module's own.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Notify for Bluetooth devices as well as Bluetooth Monitor", isOn: $tuning.notifiesBluetoothAudioDevices)
                    Text("The mirror of the switch above, for the other transport \u{2014} and it starts from the opposite place. A paired accessory is announced by Bluetooth Monitor, and a pairing is news in its own right, so this module has always stayed quiet for one: off, exactly as before. On, it also says the part Bluetooth Monitor cannot \u{2014} the sample rate, the channel count, which device just became the default \u{2014} at the cost of two notices for one accessory.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Notify for virtual/aggregate devices", isOn: $tuning.notifiesVirtualAudioDevices)
                    Text("A Multi-Output/Aggregate device built in Audio MIDI Setup, or a driver an app like Zoom or Teams installs to capture what is playing, is software rather than a device that arrived or left \u{2014} off by default so \u{201C}Connected\u{201D} keeps meaning hardware.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if module.category.rawValue == "Network", title == "Wi-Fi" {
                Section {
                    Toggle("Check Wi-Fi signal strength periodically", isOn: $tuning.wifiSignalPollingEnabled)
                    Text("Off stops this timer entirely \u{2014} no signal read, no promiscuous-interface check, no bond-member check, since all three share this one cadence. For a Mac where that periodic wake-up is not worth its cost; on by default. Takes effect the next time the application starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if tuning.wifiSignalPollingEnabled {
                        slider(
                            "Wi-Fi signal check interval",
                            value: $tuning.wifiSignalSeconds,
                            range: 5...60,
                            caption: "How often the Wi-Fi signal strength is checked (5–60 s)."
                        )
                        slider(
                            "Minimum time between signal-change notices",
                            value: $tuning.wifiSignalCooldownSeconds,
                            range: 0...60,
                            caption: "Prevents repeat notices if the signal hovers at a threshold (0–60 s, 0 = off)."
                        )
                    }
                    slider(
                        "Radio-power backstop interval",
                        value: $tuning.wifiRadioSeconds,
                        range: 5...120,
                        caption: "The radio's own power state is reported the moment it changes; this is only a periodic re-check in case that notice is ever missed (5–120 s). Cheap either way — a single flag read — but a real, periodic wake-up. Takes effect the next time the application starts."
                    )
                }
            }

            if module.category.rawValue == "Bluetooth", title == "Battery" {
                Section("Battery levels") {
                    Text("Keyboards, mice, trackpads, headphones and controllers that report a battery are announced when they fall to each level below, and again on that level\u{2019}s timer while they stay there.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                        GridRow {
                            Text("Level").gridColumnAlignment(.leading)
                            Text("Colour")
                            Text("Notify at or below")
                            Text("Repeat every")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        Divider().gridCellColumns(4)
                        batteryRow("Warning", percent: $tuning.batteryYellow, range: 3...99, rgb: $tuning.batteryYellowRGB, repeatMinutes: $tuning.batteryYellowRepeat)
                        batteryRow("Alert", percent: $tuning.batteryOrange, range: 2...98, rgb: $tuning.batteryOrangeRGB, repeatMinutes: $tuning.batteryOrangeRepeat)
                        batteryRow("Critical", percent: $tuning.batteryRed, range: 1...97, rgb: $tuning.batteryRedRGB, repeatMinutes: $tuning.batteryRedRepeat)
                    }

                    HStack {
                        Button("Restore default colours") { tuning.resetBatteryColors() }
                        Spacer()
                    }

                    BatteryDeviceLevels(tuning: tuning)

                    BatterySimulator(simulate: simulate, tuning: tuning)

                    Text("Repeat every \u{201C}Once\u{201D} says it a single time. A level can be switched off with its checkbox in the Icons tab. Batteries are read about once a minute.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !(tuning.batteryYellow > tuning.batteryOrange && tuning.batteryOrange > tuning.batteryRed) {
                        Text("Warning must be above Alert, and Alert above Critical. Using \(tuning.batteryThresholds.yellow)% / \(tuning.batteryThresholds.orange)% / \(tuning.batteryThresholds.red)% until fixed.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            if module.category.rawValue == "Bluetooth", title == titles.first {
                Section("Game controllers") {
                    Toggle("Announce controllers Gamepad Monitor also reports", isOn: $tuning.notifiesBluetoothGamepadDevices)
                    Text("A controller paired over Bluetooth is announced here and by Gamepad Monitor, whose notice carries its category, player index and battery \u{2014} none of it readable from the Class of Device record this module reads. On by default, as it has always behaved. Switch off to keep only Gamepad Monitor's richer notice \u{2014} but note what that costs: GameController.framework recognises only its own list of controllers, so a controller it does not know would then be announced by nothing at all. See KNOWN-ISSUES.md.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("Polling") {
                    Text("Bluetooth offers no push notification for a paired device's presence, or for signal strength, or for which BLE accessories are connected — each has to be asked for on a schedule. Takes effect the next time the application starts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    slider(
                        "Paired-device list",
                        value: $tuning.bluetoothPairedSeconds,
                        range: 5...120,
                        caption: "How often the paired-device list is re-read (5–120 s)."
                    )
                    slider(
                        "Signal strength (RSSI)",
                        value: $tuning.bluetoothSignalSeconds,
                        range: 5...120,
                        caption: "How often connected devices' signal strength is re-read (5–120 s)."
                    )
                    slider(
                        "BLE accessories",
                        value: $tuning.bluetoothBLESeconds,
                        range: 10...300,
                        caption: "How often CoreBluetooth-connected BLE accessories are re-read (10–300 s). Slower by design — a BLE accessory does not come and go the way a cable does."
                    )
                }
            }

            if module.category.rawValue == "Printer", title == titles.first {
                Section("Polling") {
                    Text("Neither libcups nor AppKit's printing API offers a push notification for a printer being added or a job's state changing, so this is asked for on a schedule. Takes effect the next time the application starts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    slider(
                        "Ask CUPS every",
                        value: $tuning.printerSeconds,
                        range: 2...60,
                        caption: "How often the destination and job lists are re-read (2–60 s)."
                    )
                }
            }

            // A module whose notifications are levels of one thing lists them here as
            // well as beside their icons: four thermal levels read as a list of levels,
            // where fourteen USB device classes would be a wall.
            if let heading = module.eventListHeading, title == titles.first {
                Section(heading) {
                    ForEach(module.events, id: \.name) { event in
                        Toggle(event.title, isOn: binding(for: event, in: module.category))
                            .toggleStyle(.checkbox)
                            .disabled(!model.isEnabled(module.category))
                    }
                }
            }

            if title == titles.first {
                // Thermal's own simulator asks a more particular question — "from which
                // state to which" — that a plain event list cannot express, so it keeps
                // its bespoke one rather than sharing this. Every other module's events
                // are already just a name, a title and an icon, which is exactly what
                // this generic one needs and nothing more; see KNOWN-ISSUES.md for which
                // of them might be worth a Thermal-style particularization of their own.
                if module.category.rawValue == "Thermal" {
                    ThermalSimulator(simulate: simulateThermal)
                } else {
                    ValueSimulator(module: module.category.rawValue, simulate: simulate)
                    GenericEventSimulator(
                        events: module.events,
                        simulate: { simulateEvent($0, module.category) }
                    )
                }
            }

            if fields.isEmpty {
                Section {
                    Text("No additional fields yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Notification fields") {
                    ForEach(fields, id: \.name) { field in
                        Toggle(field.title, isOn: binding(for: field, in: module.category))
                            .toggleStyle(.checkbox)
                    }
                }
                .disabled(!model.isEnabled(module.category))
            }

            // Last of Volume's own settings, not among them: what counts as low space and
            // which lines describe a mount are questions about volumes in general, while
            // this is a list of specific exceptions to all of it — read more naturally
            // after the general settings than in the middle of them.
            if module.category.rawValue == "Volume", title == titles.first {
                Section("Volumes macOS manages itself") {
                    Toggle("Ignore the volumes macOS mounts for itself", isOn: $tuning.ignoresSystemManagedVolumes)
                    Text("macOS mounts and unmounts a great deal on its own account \u{2014} the staging volume a software update runs from, the signed disk images system extensions are delivered in, and the hidden APFS volumes every Mac has. Measured over one upgrade: 188 notifications, about 60% of everything said in the period, and not one of them a disk anybody plugged in. Forty read \u{201C}Volume Ejected Unsafely\u{201D}, which is alarming wording for something nobody did.\n\nThese cannot be listed below instead: each of those mounts is named afresh every time, so there is no name to write down. Switch this off to hear about them again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                IgnoredDrivesEditor(drives: $tuning.ignoredDrives)
            }

            // Once, on the first tab: it is one switch for every module at once, and
            // repeating it on each of Network's five tabs would suggest five switches.
            if title == titles.first {
                Section {
                    Toggle("Announce what is already connected at launch", isOn: Binding(
                        get: { model.announcesWhatIsAlreadyThere },
                        set: { model.announcesWhatIsAlreadyThere = $0 }
                    ))
                    Text("Takes effect the next time the application starts. This one is for every module at once.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // On every tab, unlike the switch above: somebody who has just worked through
            // the Wi-Fi tab should not have to go and find the IP tab to undo it.
            Section {
                HStack {
                    Spacer()
                    // Icons have their own button, on their own tab: someone who has spent
                    // time picking icons should not lose them by switching a notification
                    // back on, and someone tidying up their icons should not have their
                    // notification choices reset underneath them.
                    Button("Restore Defaults") { model.resetAll() }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// A labelled slider with its own explanation under it, the way the original lays
    /// these out.
    private static func describeMinutes(_ m: Int) -> String {
        m % 60 == 0 && m >= 60 ? "\(m / 60) h" : "\(m) min"
    }

    /// One battery level, as a row of the table: its name, colour, percentage and repeat time.
    @ViewBuilder
    private func batteryRow(_ name: String, percent: Binding<Int>, range: ClosedRange<Int>, rgb: Binding<[Double]>, repeatMinutes: Binding<Int>) -> some View {
        let color = Color(.sRGB, red: rgb.wrappedValue[0], green: rgb.wrappedValue[1], blue: rgb.wrappedValue[2])
        GridRow {
            HStack(spacing: 6) {
                Image(systemName: "battery.25percent").foregroundStyle(color)
                Text(name).fontWeight(.medium)
            }
            ColorPicker("", selection: Binding(
                get: { color },
                set: { new in
                    if let c = NSColor(new).usingColorSpace(.sRGB) {
                        rgb.wrappedValue = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
                    }
                }
            ), supportsOpacity: false)
            .labelsHidden()
            HStack(spacing: 4) {
                Text("\(percent.wrappedValue)%").monospacedDigit().frame(width: 40, alignment: .trailing)
                Stepper("", value: percent, in: range).labelsHidden()
            }
            HStack(spacing: 4) {
                Text(repeatMinutes.wrappedValue == 0 ? "Once" : Self.describeMinutes(repeatMinutes.wrappedValue))
                    .monospacedDigit().frame(width: 52, alignment: .trailing)
                Stepper("", value: repeatMinutes, in: 0...1440, step: 5).labelsHidden()
            }
        }
    }

    private func slider(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        caption: String,
        /// Spelled out by the caller: the helper started life with seconds baked in, and
        /// the first slider that was not a duration read "90 s" for a percentage.
        unit: String = "s"
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            HStack {
                Slider(value: value, in: range, step: 1)
                Text("\(Int(value.wrappedValue))\(unit)")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Icons

    /// One row per notification: its picture, its name, and whether it arrives.
    ///
    /// The checkbox is here rather than on the subject tabs because these two questions
    /// are asked together — somebody scanning for the notification they want to silence
    /// recognises it by its icon before they read its name.
    /// Where a new camera kind starts in the Icons list — Webcam, Continuity Camera, and
    /// Desk View each open with a "Connected" row, so a divider drawn just above one of
    /// these three names is a divider between kinds, without touching Camera's own pair
    /// (nothing precedes it) or turning any of this into real sub-tab navigation.
    private static let cameraKindDividerNames: Set<String> = [
        "CameraWebcamConnected",
        "CameraContinuityConnected",
        "CameraDeskViewConnected"
    ]

    private var iconsPane: some View {
        ScrollViewReader { proxy in
            iconsForm
                .task(id: highlightedEvent) {
                    guard let name = highlightedEvent else { return }
                    // After the rows exist: the pane has only just been switched to.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    withAnimation { proxy.scrollTo(name, anchor: .center) }
                    try? await Task.sleep(nanoseconds: 2_200_000_000)
                    if highlightedEvent == name { withAnimation { highlightedEvent = nil } }
                }
        }
    }

    private var iconsForm: some View {
        Form {
            notificationIconSourceSection

            Section("Module icon") {
                HStack(spacing: 8) {
                    EventIconPicker(
                        event: IconOverrideStore.moduleIconEvent,
                        category: module.category,
                        defaultIcon: module.icon,
                        store: iconOverrides,
                        systemImage: iconSources.moduleImage(for: module.category)
                    )
                    Text("Shown beside this module's name in the list")
                        .foregroundStyle(.secondary)
                    Spacer()
                    EventIconButtons(
                        event: IconOverrideStore.moduleIconEvent,
                        category: module.category,
                        store: iconOverrides,
                        systemWouldApply: iconSources.moduleImage(for: module.category) != nil
                    )
                }
            }

            ForEach(module.eventGroups) { group in
                Section(group.title ?? ModulePane.plainTitle) {
                    ForEach(group.rows, id: \.name) { event in
                        // Camera lists four kinds back to back with nothing else between
                        // them — Camera, Webcam, Continuity Camera, Desk View — and a row
                        // ends where its "Disconnected" pair does. A divider there is
                        // enough to read them as four kinds rather than one long list;
                        // going further, into an actual tab per kind, was asked for and
                        // then explicitly turned down in favour of keeping this the same
                        // shape every other module's icon list already is.
                        if Self.cameraKindDividerNames.contains(event.name) {
                            Divider().padding(.vertical, 4)
                        }
                        HStack(spacing: 8) {
                            // Leading, not trailing: the icon is how someone recognises the
                            // row they came to change, so it has to be where the eye lands
                            // first rather than at the end of a line of text.
                            EventIconPicker(
                                event: event.name,
                                category: module.category,
                                defaultIcon: event.icon,
                                store: iconOverrides,
                                systemImage: iconSources.previewImage(forKind: event.iconKind?.rawValue, in: module.category),
                                badge: IconBadge.representative(forEventName: event.name)
                            )
                            Text(event.title)
                            if keepsAppIconUnderSystem(event) {
                                Text("App icon — no macOS equivalent")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            EventIconButtons(
                                event: event.name,
                                category: module.category,
                                store: iconOverrides,
                                systemWouldApply: iconSources.previewImage(forKind: event.iconKind?.rawValue, in: module.category) != nil
                            )
                            // A checkbox rather than a switch: this is one item in a long
                            // list of the same question, which is what checkboxes are for,
                            // and it is how the original presents it.
                            Toggle("", isOn: binding(for: event, in: module.category))
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .disabled(!model.isEnabled(module.category))
                        }
                        .id(event.name)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.accentColor.opacity(highlightedEvent == event.name ? 0.25 : 0))
                        )
                    }
                }
            }

            if module.category.rawValue == "Printer" {
                Section {
                    Text("\u{201C}Needs Attention\u{201D} is read from the printer's own IPP state reasons \u{2014} a heuristic (any reason other than \u{201C}none\u{201D}), not a guarantee of what is actually wrong. \u{201C}Supply Low\u{201D} is checked separately, roughly every 30 seconds, and not every printer or driver reports it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Restore Default Icons") { iconOverrides.resetAll() }
                        .disabled(iconOverrides.overrides.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: module.id) {
            await iconSources.load(kinds: module.events.compactMap { $0.iconKind?.rawValue })
        }
    }

    // MARK: - Where icons come from

    /// The kinds of device this module's rows depict, without repeats.
    private var deviceKinds: Set<String> {
        Set(module.events.compactMap { $0.iconKind?.rawValue })
    }

    /// App, System, or — row by row below — Custom.
    ///
    /// Only offered for a module with devices in it: Power and Thermal draw ideas (a charge
    /// level, a temperature), and macOS has no picture to put in their place.
    @ViewBuilder
    private var notificationIconSourceSection: some View {
        if !deviceKinds.isEmpty {
            Section {
                Picker("Notification icons", selection: Binding(
                    get: { iconSources.source(for: module.category) },
                    set: { iconSources.setSource($0, for: module.category) }
                )) {
                    Text("App").tag(IconSource.app)
                    Text("System").tag(IconSource.system)
                }
                .pickerStyle(.segmented)

                Text(sourceExplanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } footer: {
                Text("A choice made for a single notification below — App, Symbol or Custom — always takes precedence.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sourceExplanation: String {
        switch iconSources.source(for: module.category) {
        case .app:
            return "This application's own artwork, with the state drawn into each picture."
        case .system:
            let available = deviceKinds.filter { iconSources.images[$0] != nil }.count
            let looked = deviceKinds.filter { iconSources.images[$0] != nil || iconSources.unavailable.contains($0) }.count
            let summary = looked < deviceKinds.count
                ? ""
                : " macOS has a picture for \(available) of the \(deviceKinds.count) kinds of device here; the rest keep this application's."
            return "macOS's own picture of each device, read from this Mac, with a mark for connected, disconnected or needing attention." + summary
        }
    }

    /// Whether this row stays on the application's artwork even though the module is set
    /// to System — said beside it, so the choice does not look as if it did not take.
    private func keepsAppIconUnderSystem(_ event: MonitorEventDescription) -> Bool {
        guard iconSources.source(for: module.category) == .system,
              iconOverrides.override(for: event.name, in: module.category) == nil,
              let kind = event.iconKind?.rawValue
        else { return false }
        return iconSources.unavailable.contains(kind)
    }

    private func binding(for event: MonitorEventDescription, in category: NotificationCategory) -> Binding<Bool> {
        Binding(
            get: { model.isEnabled(event, in: category) },
            set: { model.setEnabled($0, for: event, in: category) }
        )
    }

    private func binding(for field: MonitorFieldDescription, in category: NotificationCategory) -> Binding<Bool> {
        Binding(
            get: { model.isShown(field, in: category) },
            set: { model.setShown($0, for: field, in: category) }
        )
    }
}


/// The paragraphs some tabs carry instead of, or as well as, a list of switches.
///
/// Kept here rather than in the monitors: a monitor declares what it can say and what it
/// can be asked, and how a settings screen explains a detection technique to somebody
/// reading it is not the same kind of fact.
enum ModuleNotes {
    static func note(for category: NotificationCategory, group: String) -> String? {
        switch (category.rawValue, group) {
        case ("Printer", "Notifications"):
            return "Detects USB, Bluetooth and network (IPP/AirPrint/Bonjour) printers alike, by polling the system's printer list every few seconds — CUPS has no push notification for this, and its configuration cannot be watched directly without root. A network printer is only detected once it has actually been added in System Settings \u{2192} Printers & Scanners, not merely discoverable on the network."
        case ("Bluetooth", "Signal strength"):
            return "These five rows both pick the icon shown at each signal level and can notify when a connected device crosses into that level, checked every 10 seconds. So the natural wobble of a radio reading does not read as five notifications in a row, a level change only notifies again after 15 seconds have passed since the last one for that device."
        case ("Scanner", "Notifications"):
            return "This is the one module that stays off until switched on: browsing for network scanners is the first thing in this application to ask macOS for Local Network permission, a prompt it has otherwise never shown. Detection uses Bonjour (\u{201C}_scanner._tcp\u{201D} for network/WSD scanners and \u{201C}_uscan._tcp\u{201D} for eSCL/AirScan), and does not start until this module's own switch, on the left, is turned on."
        case ("Network", "VPN"):
            return """
            Detected through utun/ppp/ipsec virtual interfaces, which is what most VPN             clients use, including macOS's own. It is a heuristic: a few system features             that are not VPNs use a utun interface too. Whether these arrive is a             checkbox beside "VPN connected" and "VPN disconnected" on the Icons tab.
            """
        default:
            return nil
        }
    }
}


/// Fires one thermal transition on demand, so the Serious and Critical notifications can
/// be seen without making the Mac hot.
///
/// Worth its own controls because the interesting states are the ones a Mac rarely
/// reaches: under ordinary load an M-series machine may never go past Fair, so the two
/// notifications that are on by default — and that somebody most wants to have seen once
/// before they matter — would otherwise be unverifiable.
private struct ThermalSimulator: View {
    let simulate: (ThermalState, ThermalState) -> Void

    @State private var from: ThermalState = .nominal
    @State private var to: ThermalState = .serious

    var body: some View {
        Section("Simulate Test Notification") {
            HStack {
                Picker("From:", selection: $from) { levels }
                Picker("To:", selection: $to) { levels }
            }
            HStack {
                Button("Simulate") { simulate(from, to) }
                Spacer()
            }
            Text("Fires the notification for that change without waiting for the Mac to get hot. It does not touch what the application believes the real state is.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var levels: some View {
        ForEach(ThermalState.allCases, id: \.self) { state in
            Text(state.label).tag(state)
        }
    }
}

/// Shows a notice at a value of your choosing, for the modules whose notices say little
/// without a figure: how full a battery is, how little space is left, how strong a signal is.
///
/// Thermal has its own, which asks "from which state to which"; the rest of the modules need
/// only a name and a picture, which `GenericEventSimulator` gives them. These three are the
/// ones in between — the picture and the wording both change with the number — so a fixed
/// example would show one point of a range and say nothing about the rest.
private struct ValueSimulator: View {
    let module: String
    let simulate: (MonitorSimulation) -> Void

    @State private var percentage = 20.0
    @State private var isCharging = false
    @State private var freePercent = 4.0
    @State private var rssi = -70.0

    var body: some View {
        if module == "Power" || module == "Volume" || module == "Network" {
            Section("Simulate at a Value") {
                switch module {
                case "Power":
                    LabeledContent("Battery at") {
                        HStack {
                            Slider(value: $percentage, in: 0...100, step: 1)
                            Text("\(Int(percentage))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                        }
                    }
                    Toggle("On a charger", isOn: $isCharging)
                    simulateButton { .power(percentage: Int(percentage), isCharging: isCharging) }
                    note("Shows the notice for that level, with the low-battery wording at 10% or less on battery.")
                case "Volume":
                    LabeledContent("Space left") {
                        HStack {
                            Slider(value: $freePercent, in: 0...30, step: 1)
                            Text("\(Int(freePercent))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                        }
                    }
                    simulateButton { .lowDiskSpace(freePercent: Int(freePercent)) }
                    note("Shows the low-space notice for an imaginary volume with that much left.")
                default:
                    LabeledContent("Signal") {
                        HStack {
                            Slider(value: $rssi, in: -95...(-30), step: 1)
                            Text("\(Int(rssi)) dBm").monospacedDigit().frame(width: 62, alignment: .trailing)
                        }
                    }
                    simulateButton { .wifiSignal(rssi: Int(rssi)) }
                    note("Shows the notice for the bar that signal lands on.")
                }
            }
        }
    }

    private func simulateButton(_ make: @escaping () -> MonitorSimulation) -> some View {
        HStack {
            Button("Simulate") { simulate(make()) }
            Spacer()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text + " Nothing on this Mac changes, and what the application believes about the real state is left alone.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// Shows the battery notice at a chosen percentage, using the levels, colours and picture as configured.
/// Lets one device use its own percentages instead of the global ones.
private struct BatteryDeviceLevels: View {
    @Bindable var tuning: MonitorTuningModel
    @State private var present: [BluetoothBatteryReading] = []

    private var names: [String] {
        Array(Set(present.map(\.name)).union(tuning.batteryDevices.keys)).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Levels for one device").font(.subheadline.weight(.semibold))
            Text("A mouse and a keyboard rarely need the same warning. Give a device its own percentages; colours and repeat times stay as above.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if names.isEmpty {
                Text("No Bluetooth accessory is reporting a battery right now.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(names, id: \.self) { name in row(name) }
            HStack {
                Button("Refresh devices") { Task { present = await SystemBluetoothBatterySource().readings() } }
                Spacer()
            }
        }
        .task { present = await SystemBluetoothBatterySource().readings() }
    }

    @ViewBuilder
    private func row(_ name: String) -> some View {
        let custom = tuning.batteryDevices[name]
        let percent = present.first { $0.name == name }?.percent
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { custom != nil },
                set: { on in
                    if on {
                        let g = tuning.batteryThresholds
                        tuning.batteryDevices[name] = [g.yellow, g.orange, g.red]
                    } else {
                        tuning.batteryDevices[name] = nil
                    }
                }
            )) {
                Text(name).fontWeight(.medium) + Text(percent.map { "  \($0)%" } ?? "  (not connected)").foregroundStyle(.secondary)
            }
            if let c = custom, c.count == 3 {
                HStack(spacing: 16) {
                    stepper("Warning", index: 0, name: name, value: c[0], range: 3...99)
                    stepper("Alert", index: 1, name: name, value: c[1], range: 2...98)
                    stepper("Critical", index: 2, name: name, value: c[2], range: 1...97)
                }
                .padding(.leading, 20)
            }
        }
    }

    private func stepper(_ label: String, index: Int, name: String, value: Int, range: ClosedRange<Int>) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text("\(value)%").monospacedDigit().frame(width: 40, alignment: .trailing)
            Stepper("", value: Binding(
                get: { value },
                set: { new in
                    guard var c = tuning.batteryDevices[name], c.count == 3 else { return }
                    c[index] = new
                    tuning.batteryDevices[name] = c
                }
            ), in: range).labelsHidden()
        }
    }
}

private struct BatterySimulator: View {
    let simulate: (MonitorSimulation) -> Void
    @Bindable var tuning: MonitorTuningModel
    @State private var devices: [BluetoothBatteryReading] = []
    @State private var percent = 8.0
    @State private var kind = BluetoothDeviceKind.mouse
    @State private var device = ""
    @State private var part = ""

    /// What the notice is for: a real accessory by name, or a made-up one of the chosen type.
    private var deviceName: String {
        guard !device.isEmpty else { return part.isEmpty ? "" : "\(kind.rawValue.capitalized) (simulated) \u{2014} \(part)" }
        return part.isEmpty ? device : "\(device) \u{2014} \(part)"
    }

    private func percentFor(_ level: BatteryLevel) -> Int {
        let r = tuning.batteryThresholds.resolved(for: deviceName)
        switch level {
        case .yellow: return r.yellow
        case .orange: return r.orange
        case .red: return r.red
        }
    }

    /// One choice for what is simulated: a real accessory by name, or a made-up one of a type
    /// (tagged with a leading "~"). A real accessory brings its own type.
    private var choice: Binding<String> {
        Binding(
            get: { device.isEmpty ? "~" + kind.rawValue : device },
            set: { value in
                if value.hasPrefix("~") {
                    device = ""
                    kind = BluetoothDeviceKind(rawValue: String(value.dropFirst())) ?? kind
                } else {
                    device = value
                    if let k = devices.first(where: { $0.name == value })?.kind { kind = k }
                }
            }
        )
    }

    private var thresholds: BatteryThresholds { tuning.batteryThresholds.resolved(for: deviceName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Preview").font(.caption.weight(.semibold)).foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 16) {
                // The one reference picture: the notice as it would look at the chosen charge.
                Group {
                    if let image = BatteryPreview.noticeImage(kind: kind, thresholds: thresholds, percent: Int(percent)) {
                        Image(nsImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 84, height: 84)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Device", selection: choice) {
                            if !devices.isEmpty {
                                Section("Your accessories") {
                                    ForEach(devices, id: \.name) { Text($0.name).tag($0.name) }
                                }
                            }
                            Section("Made-up") {
                                ForEach(BluetoothDeviceKind.allCases, id: \.self) {
                                    Text($0.rawValue.capitalized).tag("~" + $0.rawValue)
                                }
                            }
                        }
                        Picker("Part", selection: $part) {
                            Text("Whole").tag("")
                            Text("Left").tag("Left")
                            Text("Right").tag("Right")
                            Text("Case").tag("Case")
                        }
                    }
                    HStack {
                        Slider(value: $percent, in: 1...40, step: 1)
                        Text("\(Int(percent))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                        Button("Simulate") { simulate(.bluetoothBattery(percent: Int(percent), device: deviceName, kind: kind.rawValue)) }
                    }
                    Text(BatteryPreview.level(percent: Int(percent), thresholds: thresholds).map { "\($0.shortName) level" } ?? "Above the Warning level \u{2014} no notice")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Warning (\(percentFor(.yellow))%)") { fire(.yellow) }
                Button("Alert (\(percentFor(.orange))%)") { fire(.orange) }
                Button("Critical (\(percentFor(.red))%)") { fire(.red) }
                Button("All three in turn") { simulate(.bluetoothBatterySweep(device: deviceName, kind: kind.rawValue)) }
                Spacer()
            }
            .task { devices = await SystemBluetoothBatterySource().readings().sorted { $0.name < $1.name } }

            Text("Shows the notice for that device, type and part at the chosen charge, or at the exact percentage of a level (a real device uses its own levels). Nothing on this Mac changes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fire(_ level: BatteryLevel) {
        simulate(.bluetoothBattery(percent: percentFor(level), device: deviceName, kind: kind.rawValue))
    }
}

/// Fires one of a module's own declared events on demand, with its real title and icon —
/// what every module gets unless its events need more than a name to mean anything, the
/// way Thermal's do. See `ThermalSimulator` for that case, and `AppDelegate.simulateEvent`
/// for why nothing module-specific has to be written to offer this: the event already
/// says everything a simulated one needs to.
private struct GenericEventSimulator: View {
    let events: [MonitorEventDescription]
    let simulate: (MonitorEventDescription) -> Void

    @State private var chosen: MonitorEventDescription?

    private var selected: MonitorEventDescription? {
        chosen ?? events.first
    }

    var body: some View {
        Section("Simulate a Notification") {
            Picker(
                "Event:",
                selection: Binding(
                    get: { selected?.name },
                    set: { name in chosen = events.first { $0.name == name } }
                )
            ) {
                ForEach(events, id: \.name) { event in
                    Text(event.title).tag(Optional(event.name))
                }
            }
            HStack {
                Button("Simulate") {
                    guard let selected else { return }
                    simulate(selected)
                }
                .disabled(selected == nil)
                Spacer()
            }
            Text("Fires that notification with its real title and icon, so its appearance can be checked without waiting for the real thing. It does not touch what the application believes the real state is.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The volumes whose comings and goings are not worth a notification.
///
/// Worth its own editor because the alternative is switching the whole module off. A Time
/// Machine disk that mounts on a schedule, or a virtual-machine image that mounts every
/// time a VM starts, is a notification nobody caused — and losing every other volume's
/// notifications to silence that one is a bad trade.
private struct IgnoredDrivesEditor: View {
    @Binding var drives: [String]
    @State private var selection: String?
    @State private var typed = ""

    var body: some View {
        Section("Ignored Drives") {
            Text("A volume whose name or mount path matches one of these is never announced — neither arriving nor leaving. A trailing * matches anything after it, so \"VM *\" covers every disk image whose name starts that way.")
                .font(.caption)
                .foregroundStyle(.secondary)

            List(selection: $selection) {
                ForEach(drives, id: \.self) { drive in
                    Text(drive).tag(drive)
                }
            }
            .frame(minHeight: 90)

            HStack {
                TextField("Volume name, mount path, or a pattern ending in *", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add", action: add)
                    // A bare "*" would silence the module while appearing to run, and a
                    // duplicate would sit in the list doing nothing twice.
                    .disabled(!canAdd)
                // the original application's own way of building this list: a Finder-style picker rooted at
                // /Volumes rather than typing a name from memory — the typed field stays
                // for the one thing a picker cannot do, a wildcard pattern.
                Button("Choose…", action: choose)
                Button("Remove") {
                    guard let selection else { return }
                    drives.removeAll { $0 == selection }
                    self.selection = nil
                }
                .disabled(selection == nil)
            }

            if typed.trimmingCharacters(in: .whitespaces) == "*" {
                Text("A pattern of just \"*\" would silence every volume, which is what switching the module off is for.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var canAdd: Bool {
        let pattern = typed.trimmingCharacters(in: .whitespaces)
        return !pattern.isEmpty && pattern != "*" && !drives.contains(pattern)
    }

    /// A native, Finder-style picker rooted at `/Volumes`, exactly where the original application's own
    /// "Add" opens one — someone silencing a drive is choosing from what is actually
    /// attached, not remembering how its name is spelled.
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.prompt = "Ignore"
        panel.message = "Choose the drive(s) to ignore"

        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            // The volume's own localized name ("Macintosh HD"), not the raw last path
            // component — reading it through the panel's own security-scoped URL, so it
            // never prompts for permission the way resolving an arbitrary path would.
            let values = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey])
            let name = values?.volumeLocalizedName ?? url.lastPathComponent
            guard !name.isEmpty, name != "/", !drives.contains(name) else { continue }
            drives.append(name)
        }
    }

    private func add() {
        guard canAdd else { return }
        drives.append(typed.trimmingCharacters(in: .whitespaces))
        typed = ""
    }
}
