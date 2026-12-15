import Foundation
import SentryContract

/// One page of the help window.
///
/// The prose pages are written out; the module reference is built from what the monitors
/// declare about themselves, so it cannot describe a notification that no longer exists or
/// miss one that was just added. Documentation generated from the thing it documents is the
/// only kind that stays true.
struct HelpTopic: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String
    let sections: [HelpSection]

    static func == (lhs: HelpTopic, rhs: HelpTopic) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct HelpSection: Identifiable, Hashable {
    let id = UUID()
    var heading: String?
    var paragraphs: [String] = []
    /// Term-and-explanation rows, for settings and events.
    var rows: [Row] = []

    struct Row: Identifiable, Hashable {
        let id = UUID()
        let term: String
        let detail: String
        /// A quiet tag beside the term — "On by default", a unit, a default value.
        var note: String?
    }
}

enum HelpLibrary {
    /// The pages that do not depend on which monitors exist.
    static let prose: [HelpTopic] = [
        HelpTopic(id: "what-it-does", title: "What HardwareSentry does", symbol: "sparkles", sections: [
            HelpSection(paragraphs: ["HardwareSentry watches the hardware attached to this Mac and tells you when something changes. A drive is plugged in, a display wakes, the Wi-Fi network changes, the Mac starts throttling because it is hot — each of those raises a notification you can read at a glance and then forget about.", "It lives in the menu bar and has no main window. Everything it does is either a notification on screen or a setting in this window."]),
            HelpSection(heading: "It draws its own notifications", paragraphs: ["The banners are drawn by HardwareSentry itself rather than handed to macOS. That is deliberate: handing a notification to the system means giving up everything on the Appearance tab, because macOS then decides the corner, the size, how long it stays and what it is drawn on. It would also make the application depend on a permission you have to grant, and stop working if you ever said no.", "One consequence worth knowing: these notifications do not appear in macOS's own Notification Centre, and Do Not Disturb does not silence them. The History tab is where past notifications live."]),
            HelpSection(heading: "What it does not do", paragraphs: ["It does not change anything. No setting here alters how a device behaves, ejects a disk, or reconfigures a network. It reads, and it reports."]),
        ]),
        HelpTopic(id: "startup", title: "What happens at launch", symbol: "power", sections: [
            HelpSection(paragraphs: ["When HardwareSentry starts it takes an inventory: every display, disk, camera, audio device, network link and Bluetooth device already attached gets announced. On a Mac with a few things plugged in that is a burst of notifications over a couple of seconds.", "That burst is treated as a burst rather than as a dozen separate events — no sounds play during it, and the flap detection that would normally flag something connecting repeatedly is held back. Otherwise launching would set off an alarm every time."]),
            HelpSection(heading: "Turning it off", paragraphs: ["General ▸ Show Connected Devices at Launch controls this. Switched off, HardwareSentry reads the same state silently and only speaks when something changes afterwards. The change takes effect the next time it starts."]),
        ]),
        HelpTopic(id: "appearance", title: "How notifications look", symbol: "paintbrush", sections: [
            HelpSection(paragraphs: ["Everything on the Appearance tab changes what is already on screen as you adjust it, so you can see the result rather than guess at it."]),
            HelpSection(heading: "Placement", rows: [.init(term: "Display", detail: "Which screen banners appear on: where the pointer is, the main display, or wherever the active window is. On a Mac with one screen every choice is that screen. The pointer is the default because it is the best guess at where you are looking — a notification on the display you are not looking at is a notification you did not get.", note: "Where the pointer is"), .init(term: "Corner", detail: "Which corner they stack from. Banners walk away from their corner, so the newest is always the one nearest it.", note: "Top right"), .init(term: "Distance from edge", detail: "How far the stack sits from the screen edge.", note: "12 pt")]),
            HelpSection(heading: "Appearance", rows: [.init(term: "Width", detail: "How wide a banner is. Banners already on screen keep the width they were built with — rebuilding one underneath you mid-read would be worse than a few seconds of the old size.", note: "300 pt"), .init(term: "Text size", detail: "Small, medium or large.", note: "Medium"), .init(term: "Background", detail: "Which system material a banner is drawn on. Three materials rather than free colours, so a banner always looks like part of macOS and stays legible in both light and dark.", note: "Popover"), .init(term: "Opacity", detail: "How solid a banner is.", note: "100%")]),
            HelpSection(heading: "By kind of notice", rows: [.init(term: "Good, Warning, Critical", detail: "Each kind of notice can have its own accent and border. Critical is a level of its own, apart from needing attention: a disk that cannot be read, a volume out of space, an unsafe eject, a severe thermal state or a failing battery carry the radiation mark, while a tick, a cross and a warning triangle stay for the rest."), .init(term: "Quiet hours", detail: "A time window in which banners stay silent or are held back.")]),
            HelpSection(heading: "By module", rows: [.init(term: "Corner", detail: "Each module can show its banners in a corner of its own — Thermal at the top left and Power at the bottom right, say. A corner stacks on its own, so a module in another corner never pushes the banners in this one."), .init(term: "Sound and time on screen", detail: "Each module can also have a sound and a time on screen of its own, in place of the shared ones.")]),
            HelpSection(heading: "Bursts", rows: [.init(term: "Group notices that arrive together", detail: "Off by default, so every notice is shown on its own. When on, plain notices that arrive within a few seconds of each other are held back and, if there are enough of them, drawn as one banner that lists them — plugging in a dock that brings six devices with it becomes one line. Anything that needs attention or is critical is never held back or grouped, and the History still records every notice separately.", note: "Off")]),
            HelpSection(heading: "Behaviour", rows: [.init(term: "Time on screen", detail: "How long a banner stays before it goes away by itself.", note: "5 seconds"), .init(term: "Animate", detail: "Whether banners slide in from the nearest edge or simply appear."), .init(term: "Sound", detail: "A macOS system sound to play with each notification. Silent to begin with. Sounds never play during the launch inventory, and two banners arriving within a second share one sound — so a handful arriving together do not become a burst of chimes.", note: "None")]),
        ]),
        HelpTopic(id: "choosing", title: "Choosing what arrives", symbol: "bell.badge", sections: [
            HelpSection(paragraphs: ["The Preview tab shows any notification on demand, in each state, with the application's pictures, macOS's or what is configured — nothing on the Mac changes."]),
            HelpSection(paragraphs: ["The Notifications tab has one section per module. There are three levels of control and they do different things."]),
            HelpSection(heading: "Two tabs per module", rows: [.init(term: "Notifications", detail: "Whether the module runs, which of its notifications arrive, and how much each message says. This is what you come here to change."), .init(term: "Icons", detail: "One row per notification, with nothing but its picture and its name. Separate because an icon is chosen once and then left alone, while the switches are changed often — and with a picker on every row the list of switches is twice as tall as it needs to be. Modules that raise a lot, like Network, are unreadable otherwise.")]),
            HelpSection(heading: "The three levels", rows: [.init(term: "The module switch", detail: "The switch in the section header. Off, the module stops watching altogether — not just stops talking. It releases what it was holding and, for the ones that need permission, stops asking for it."), .init(term: "Each notification", detail: "The switches in the list. Off, the module keeps watching but that particular thing is not announced. Useful when you want disconnections but not connections, or a warning but not the all-clear."), .init(term: "Include in the message", detail: "The checkboxes underneath. These are not events — they are extra lines inside a notification that is arriving anyway. Turning one on makes the message longer, never more frequent.")]),
            HelpSection(heading: "Low battery on accessories", paragraphs: ["A Bluetooth keyboard, mouse, trackpad, headset or controller that reports its battery is announced as it falls to each of three levels: Warning, Alert and Critical. The percentages are yours to set (25, 10 and 5 by default) under Settings → Notifications → Bluetooth → Battery, and they stay in descending order. Each level can be switched off with its checkbox in the Icons tab. A device is announced when it falls to a level and, while it stays there, again after that level's own timer: each level has a repeat time (60, 30 and 10 minutes by default; 0 says it once). It is armed again once it has charged a few points above that level. Each level has its own colour (yellow, orange and red by default), editable with the colour picker beside its percentage. The notice shows the device's own picture with a battery beside it, filled to the real charge in that colour. Critical is shown with the critical mark. A device can be given its own percentages in \"Levels for one device\" on the same tab. Earbuds such as AirPods are watched part by part (left, right, case) through undocumented system calls that a future macOS may remove. Batteries are read about once a minute. The Battery tab's Preview shows the notice for any device, type and part (whole, left, right, case) at any charge, with your colours; the Warning, Alert and Critical buttons fire a level at its exact percentage and \"All three in turn\" walks down all of them, without waiting for a battery to run down."]),
            HelpSection(heading: "Printers", paragraphs: ["A printer is announced only while it is really there. Installing a printer's driver leaves a queue on the Mac whether or not the printer is plugged in or on the network, so the application checks the printer itself: a cabled printer by looking for it on the USB ports, a network or AirPrint printer by trying to reach it. A printer that is not there is neither announced at launch nor mentioned afterwards; when it appears it is announced as connected, and everything about it — its state, its supplies, its jobs — follows from then on. A printer that misses one answer is not reported leaving, only one that misses two in a row."]),
            HelpSection(heading: "Simulating", paragraphs: ["Every module's Notifications tab can show any of its notices on demand, with its real title and picture. Thermal asks for the change it should show, and Power, Volume and Network ask for a value — how full the battery is and whether it is on a charger, how much space is left, how strong the Wi-Fi signal is — because their notices look different at every point of that range. Nothing on the Mac changes and the application's idea of the real state is left alone."]),
            HelpSection(heading: "Only what changed", paragraphs: ["Some notices used to repeat what was already known. IP Addresses Updated can list only the interfaces that changed, Proxy configuration changed can name only the settings that moved, and the Audio default-device and Power source-change notices can leave out the device or battery details. Each is a checkbox under its module."]),
            HelpSection(heading: "Why some are off to begin with", paragraphs: ["A notification is off by default when it would usually be noise: things that repeat, things that only matter if you went looking for them, and things whose answer never changes for a given device. A field is off when it is specification rather than news — a camera's maximum frame rate is the same every time that camera appears.", "Scanner is the one module that is off entirely. Looking for network scanners means browsing the local network, which makes macOS ask for permission, and a prompt nobody invited is worse than a feature nobody switched on."]),
            HelpSection(heading: "Restore Defaults", paragraphs: ["Puts every module, notification and field back to what its module declared — by forgetting your choices rather than by writing today's defaults over them. If a later version changes what a default is, you get the new one.", "Restore Default Icons is a separate button on the Icons tab, on purpose: time spent picking icons should not be lost by switching a notification back on, and tidying up icons should not reset notification choices underneath you."]),
        ]),
        HelpTopic(id: "timing", title: "How often it speaks", symbol: "timer", sections: [
            HelpSection(paragraphs: ["Most of what HardwareSentry says is triggered by something happening. Three settings on the General tab are about time rather than events, and they live there because they change when a module speaks rather than whether it does."]),
            HelpSection(heading: "Repeat the power status", rows: [.init(term: "What it does", detail: "Says what the Mac is running on, and at what charge, every so often — even though nothing changed. The message deliberately leaves out the \u{201C}from → to\u{201D} line, because nothing moved."), .init(term: "Only while on battery", detail: "On by default. Plugged in, the same message every fifteen minutes says the same thing every fifteen minutes; running down, it is the point."), .init(term: "Why it is off to begin with", detail: "A notification that arrives when nothing has happened is the definition of noise for anyone who did not ask for it.")]),
            HelpSection(heading: "Check the battery's health", paragraphs: ["Weekly, and on. Battery health is not something you can subscribe to — there is no notification when capacity drops, so the only way to know is to go and look. This looks for you.", "It reports only when the reading has actually moved. A weekly \u{201C}your battery is still fine\u{201D} is a weekly interruption that teaches you to ignore the one that matters. Check Now always answers, because a button that appears to do nothing is worse than a repeated message.", "A named fault or an internal failure is always said, even with every optional line switched off. That is the one thing nobody would choose to miss.", "A desktop Mac has no battery to report on and says nothing rather than inventing a figure. On some Macs the deeper drive-health reading is also unavailable — see Why something did not appear."]),
            HelpSection(heading: "How connection notifications read", paragraphs: ["Two questions are being answered at once when something is plugged in — how it is attached, and what it is — and which of them matters depends on you. Somebody who wants to know a hub appeared does not care that it came over USB; somebody working through a dock full of devices cares about very little else.", "So the title is yours to choose: \u{201C}USB Hub Connected\u{201D} or just \u{201C}Hub Connected\u{201D}. It is one setting for the whole application rather than one per module, because it is one decision about how notifications read, and having it answered differently for USB and for Bluetooth would be worse than either answer.", "A device that never said what it is reads \u{201C}Device\u{201D} either way. That is not a failure: most USB devices declare what they are on each interface rather than on the device itself, so it is what a great many perfectly ordinary things get."]),
            HelpSection(heading: "Network scanners", paragraphs: ["How often a scanner is asked what it is doing. This one is unlike everything else here: the scan and feeder notifications are not read from something macOS already knows, so each check is a real request sent to the scanner over the network, every few seconds, for as long as it is switched on. That is why both notifications are off to begin with and this interval is yours to set.", "It applies only to scanners that speak AirScan and only once they have been located on the network — a scanner found without a resolved address is announced but never asked, because there is nowhere to send the question."]),
            HelpSection(heading: "Low free space", paragraphs: ["The percentage at which a volume is called low. Five percent of a 4 TB disk is 200 GB, which is not low, so the line is yours to move.", "Recovery is announced five points higher than the warning. Without that gap, a volume sitting on the line would report low, recovered, low, recovered as files were written and deleted."]),
        ]),
        HelpTopic(id: "icons", title: "Choosing icons", symbol: "photo.badge.plus", sections: [
            HelpSection(paragraphs: ["Every notification in the Icons tab has its own icon beside it. The button is the icon it changes, so the row shows you what that notification looks like before you click anything."]),
            HelpSection(heading: "App or System, for the whole module", paragraphs: ["The switch at the top of the Icons tab decides where a module's pictures come from. System — the default — uses macOS's own picture of each device: the keyboard, mouse, AirPods, printer or disk the rest of the Mac shows. For Apple's own accessories it is the picture of your exact model. App uses this application's artwork instead.", "macOS has no picture of some devices — a USB hub, a Thunderbolt dock, a webcam — and for a network drive the closest it has is a disk with a Wi-Fi symbol, which reads as a wireless drive, so a NAS keeps this application's own picture too. Those rows keep this application's artwork and say so beside their name. Power and Thermal draw ideas rather than devices, so they have no switch at all.", "macOS's pictures are read from the Mac itself while the application runs; none of them is part of HardwareSentry. If a future macOS moves one, that icon quietly goes back to this application's own."]),
            HelpSection(heading: "The state mark", paragraphs: ["A picture from macOS, or one you chose, is the same picture whatever happened, so a small mark in its corner says which way it went: a green tick for connected or mounted, a red cross for disconnected or ejected, an orange mark for something that needs attention. This application's own artwork draws the state into the picture, so it gets no mark."]),
            HelpSection(heading: "One notification at a time", paragraphs: ["Any of these beats the module-wide switch: choosing for one notification is more specific than choosing for all of them."], rows: [.init(term: "App", detail: "Keep this application's own icon for this notification, even with the module set to System. Available only where it would change something."), .init(term: "Custom", detail: "A picture from a file of your own."), .init(term: "Symbol", detail: "One of macOS's symbols, by name — drawn by the system, so they stay sharp at any size and follow the light or dark theme."), .init(term: "Reset", detail: "Back to whatever the module's App/System switch gives this notification.")]),
            HelpSection(heading: "The module's own icon", paragraphs: ["The first row of the Icons tab changes the picture beside the module's name in the list on the left. It follows the module's App/System switch, takes the same four buttons, and is stored, exported and reset exactly like the notification icons below it."]),
            HelpSection(heading: "Using your own image", paragraphs: ["HardwareSentry keeps its own copy of the picture, shrunk to a sensible size, in its folder in Application Support — so the original can be moved, renamed or deleted afterwards without the icon breaking. A copy no icon uses any more is deleted, and removing the application removes them all."]),
            HelpSection(heading: "Typing a symbol name", paragraphs: ["Another Symbol… takes any name from Apple's SF Symbols application. A name that does not resolve cannot be committed, so a setting can never silently do nothing."]),
        ]),
        HelpTopic(id: "profiles", title: "Saving your setup", symbol: "square.and.arrow.up", sections: [
            HelpSection(paragraphs: ["General ▸ Export Profile writes every choice to one file: which modules run, which notifications arrive, what each message includes, how banners look, and any icon you picked. Import Profile reads one back.", "It is worth having because the choices are laborious to remake. Losing them to a reinstall — or being unable to carry them to a second Mac — is the kind of small loss that stops people customising anything at all."]),
            HelpSection(heading: "What importing does", paragraphs: ["Importing adds to what is already there rather than replacing it. A profile written before a setting existed will not silently reset that setting.", "Quit and reopen HardwareSentry afterwards. Which modules run is decided as they start, and several settings are read once at launch."]),
        ]),
        HelpTopic(id: "permissions", title: "Permissions it asks for", symbol: "lock.shield", sections: [
            HelpSection(paragraphs: ["HardwareSentry asks for two permissions, both only because macOS requires them to read something specific. Neither is used for anything else."]),
            HelpSection(rows: [.init(term: "Bluetooth", detail: "Needed to see Bluetooth devices connecting and disconnecting at all. Without it the Bluetooth module cannot report anything."), .init(term: "Location", detail: "Needed only to read the name of the Wi-Fi network you join. macOS treats a network name as a location, because knowing which network you are on does say where you are. HardwareSentry never reads your actual location. Without this permission, joining a network is still detected — the notification just cannot say which network.")]),
            HelpSection(heading: "Local network", paragraphs: ["Switching the Scanner module on makes macOS ask for permission to look at the local network, because finding network scanners means browsing it. That is why the module ships switched off."]),
        ]),
        HelpTopic(id: "where-it-lives", title: "Where it appears", symbol: "menubar.arrow.up.rectangle", sections: [
            HelpSection(heading: "General ▸ Icon", rows: [.init(term: "Show icon in the menubar", detail: "The default. HardwareSentry sits in the menu bar with no dock icon."), .init(term: "Show icon in the dock", detail: "A dock icon and no menu bar item."), .init(term: "Show icon in both", detail: "Both."), .init(term: "No icon visible", detail: "Neither. HardwareSentry keeps running and keeps notifying, but there is no icon to click. It asks you to confirm before doing this, because it hides every way of reaching the settings.")]),
            HelpSection(heading: "Getting back with no icon", paragraphs: ["Open HardwareSentry again from Applications or Launchpad. Opening it while it is already running brings this window up rather than doing nothing."]),
            HelpSection(heading: "Start at login", paragraphs: ["General ▸ Start HardwareSentry at login registers it with macOS. The switch reads the real state from the system rather than remembering what you chose, so if you turn the login item off in System Settings the switch reflects that."]),
        ]),
        HelpTopic(id: "history", title: "History", symbol: "clock.arrow.circlepath", sections: [
            HelpSection(paragraphs: ["The History tab lists what was actually shown, newest first — not everything the modules raised. A notification you switched off, or one suppressed as a duplicate, is not there, because the point of the list is to answer \"what did I miss\".", "It is kept for the current run and cleared when HardwareSentry quits."]),
        ]),
        HelpTopic(id: "several", title: "Why one device said several things", symbol: "square.stack.3d.up", sections: [
            HelpSection(paragraphs: [
                "One thing plugged in can be several things at once. A webcam with a microphone is a camera, an audio device and a USB device; a game controller is a controller and a Bluetooth accessory. Each module that can see it has something of its own to say — the camera's resolution, the audio device's sample rate, the USB device's port and firmware — so more than one notification for a single connection is usually the application working, not repeating itself.",
                "Where two modules would say the same thing, one of them stays quiet. Which one, and whether it does, is a setting:"
            ]),
            HelpSection(heading: "USB", rows: [
                .init(term: "Camera, Audio and Gamepad each have \"Notify for USB devices independently of USB Monitor\"", detail: "The module always speaks for its own device. This decides whether USB Monitor's more general notice for the same device arrives as well.", note: "On by default"),
                .init(term: "A device that is both a camera and a microphone", detail: "Folds USB Monitor's notice away only when Camera's and Audio's switches both say so, so turning one off alone never silences the other's say.")
            ]),
            HelpSection(heading: "Bluetooth", paragraphs: [
                "The Bluetooth side starts from the opposite place, on purpose: a pairing is worth hearing about in its own right, so Bluetooth Monitor's notice is the one kept and the other module is the one that stays quiet."
            ], rows: [
                .init(term: "Audio ▸ \"Notify for Bluetooth devices as well as Bluetooth Monitor\"", detail: "On, an accessory is announced by Audio too, for the part Bluetooth Monitor cannot say — sample rate, channel count, which device just became the default.", note: "Off by default"),
                .init(term: "Bluetooth ▸ \"Announce controllers Gamepad Monitor also reports\"", detail: "Off keeps only Gamepad Monitor's richer notice. Worth knowing before switching it off: macOS recognises only its own list of controllers, so one it does not know would then be announced by nothing at all.", note: "On by default")
            ]),
            HelpSection(heading: "Not the same thing", rows: [
                .init(term: "A dock and what is behind it", detail: "A hub, dock or adapter is its own device, and so is everything plugged into it. Several notifications there are several devices, not one device repeated."),
                .init(term: "A disk arriving and a volume mounting", detail: "The device attaching and its filesystem becoming available are two events, reported by two modules, and either can happen without the other.")
            ])
        ]),
        HelpTopic(id: "quiet", title: "Why something did not appear", symbol: "questionmark.circle", sections: [
            HelpSection(paragraphs: ["If you expected a notification and did not get one, the reasons in order of likelihood:"]),
            HelpSection(rows: [.init(term: "It is switched off", detail: "Check the Notifications tab. Some are off by default, and a module's section-header switch being off silences everything under it."), .init(term: "It repeated too quickly", detail: "The same thing happening twice within a few seconds is announced once. A device connecting and disconnecting repeatedly is reported as unstable rather than as a stream of separate notifications."), .init(term: "It needs a permission", detail: "Bluetooth reports nothing without Bluetooth access; a Wi-Fi network cannot be named without Location access."), .init(term: "The first reading is not a change", detail: "Some things are only reported when they change from a state HardwareSentry already saw. A Mac that was already hot when it launched has not got hotter."), .init(term: "It is not something HardwareSentry watches", detail: "The Modules reference lists everything each module can report.")]),
        ]),
    ]

    /// Builds the module reference from what the monitors declare about themselves.
    static func modules(from descriptions: [MonitorDescription]) -> HelpTopic {
        var sections: [HelpSection] = [
            HelpSection(paragraphs: [
                "Everything each module can report, and every extra line it can add to a message. This list is built from the modules themselves, so it is always what this version actually does.",
                "\"On by default\" means it arrives without you doing anything. Everything else is there when you want it."
            ])
        ]

        for module in descriptions.sorted(by: { $0.category.rawValue < $1.category.rawValue }) {
            sections.append(
                HelpSection(
                    heading: module.category.rawValue,
                    paragraphs: module.enabledByDefault
                        ? []
                        : ["This module is off to begin with — switch it on in the Notifications tab."],
                    rows: module.events.map { event in
                        .init(term: event.title, detail: "Notification name: \(event.name)",
                              note: event.enabledByDefault ? "On by default" : nil)
                    } + module.fields.map { field in
                        .init(term: field.title, detail: "Extra line in the message",
                              note: field.shownByDefault ? "Shown by default" : nil)
                    }
                )
            )
        }
        return HelpTopic(id: "modules", title: "Modules reference", symbol: "list.bullet.rectangle", sections: sections)
    }
}
