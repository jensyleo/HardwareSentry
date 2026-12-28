import SwiftUI

@main
struct HardwareSentryApp: App {
    static let settingsWindowID = "settings"
    static let helpWindowID = "help"
    static let aboutWindowID = "about"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The application's own icon rather than a system symbol: in a menu bar full of
        // other people's glyphs, the thing that makes this one findable is that it looks
        // like the application it belongs to.
        MenuBarExtra(isInserted: Binding(
            get: { delegate.menuBarIcon.isVisible },
            set: { delegate.menuBarIcon.isVisible = $0 }
        )) {
            Button("About HardwareSentry") {
                NSApplication.shared.orderFrontStandardAboutPanel(nil)
                NSApplication.shared.activate()
            }

            HelpButton()

            Button("Send a Test Notification") {
                delegate.sendTestNotification()
            }

            Divider()

            SettingsButton()

            Divider()

            Button("Uninstall HardwareSentry…") {
                Uninstaller.confirmAndRun()
            }

            Divider()

            Button("Quit HardwareSentry") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            MenuBarIcon(delegate: delegate)
        }
        // Hidden when somebody has asked for the dock only, or for nothing at all. The
        // application keeps running either way — this is where it shows itself, not
        // whether it works.


        // A plain window rather than the `Settings` scene: that one sizes itself to the
        // content's intrinsic height and refuses to resize, which leaves the appearance
        // tab permanently cut off — and it grows with every setting added. The menu item
        // and ⌘, are wired by hand below, which is the whole of what `Settings` gave us.
        Window("HardwareSentry Settings", id: Self.settingsWindowID) {
            SettingsView(appearance: delegate.appearance, bannerThemes: delegate.bannerThemes, showTestBanner: { delegate.showTestBanner() }, events: delegate.eventSettings, history: delegate.history, iconOverrides: delegate.iconOverrides, iconSources: delegate.iconSourceModel, general: delegate.general, tuning: delegate.tuning, checkBatteryHealthNow: { delegate.checkBatteryHealthNow() }, checkSerialVendorUpdateNow: { delegate.checkSerialVendorUpdateNow() }, simulateThermal: { delegate.simulateThermal(from: $0, to: $1) }, simulateEvent: { delegate.simulateEvent($0, category: $1) }, simulate: { delegate.simulate($0) }, previewNotification: { delegate.previewNotification($0, category: $1, badge: $2, source: $3, artIsTheState: $4) })
                .onAppear { delegate.general.settingsWindowOpened() }
                .onDisappear { delegate.general.settingsWindowClosed() }
        }
        .defaultSize(width: 620, height: 720)
        .windowResizability(.contentMinSize)

        Window("HardwareSentry Help", id: Self.helpWindowID) {
            HelpView(registry: delegate.registry)
        }
        .defaultSize(width: 860, height: 620)
        .commands {
            HelpMenuCommands()
            AboutMenuCommands()
            CloseWindowCommands()
        }

        // A single, unique window: choosing About again while one is already showing
        // brings that one forward rather than opening a second copy.
        Window("About HardwareSentry", id: Self.aboutWindowID) {
            AboutView()
        }
        .windowResizability(.contentSize)
    }
}

/// Replaces AppKit's own Help menu item.
///
/// A `Window` scene makes SwiftUI stand up the ordinary macOS menu bar — File, Edit, View,
/// Window, Help — even though this application otherwise lives entirely in the status
/// item. Its Help entry is AppKit's default, which does nothing but announce that no help
/// book is registered ("Help isn't available for HardwareSentry"), confirmed live: the
/// status item's own Help button is a second, separate route to the same window, and never
/// touches this one. Replacing the group is what makes the menu bar's Help menu actually
/// open it, rather than leaving both entries — this one broken, the other easy to miss —
/// pointing at the same feature from two different corners of the screen.
struct HelpMenuCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("HardwareSentry Help") {
                openWindow(id: HardwareSentryApp.helpWindowID)
                NSApplication.shared.activate()
            }
            .keyboardShortcut("?", modifiers: .command)
        }
    }
}

/// ⌘W. The application's windows (Settings, Help, About) are plain `Window` scenes, and the
/// menu bar SwiftUI stands up for them has no File menu — so nothing answered ⌘W and a window
/// could only be closed with the mouse. Closes whichever window is key.
struct CloseWindowCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            Button("Close Window") {
                NSApplication.shared.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w", modifiers: .command)
        }
    }
}

/// Replaces macOS's own auto-generated About panel with one that says what the
/// application is, not just its version number.
struct AboutMenuCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About HardwareSentry") {
                openWindow(id: HardwareSentryApp.aboutWindowID)
                NSApplication.shared.activate()
            }
        }
    }
}

/// Opens the help window, and puts it in the Help menu where macOS users look for it.
private struct HelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("HardwareSentry Help") {
            openWindow(id: HardwareSentryApp.helpWindowID)
            NSApplication.shared.activate()
        }
        .keyboardShortcut("?")
    }
}

/// Opens the settings window and brings the application forward with it — without the
/// second part, a menu-bar-only application puts the window up behind whatever the person
/// was already looking at.
///
private struct SettingsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            openWindow(id: HardwareSentryApp.settingsWindowID)
            NSApplication.shared.activate()
        }
        .keyboardShortcut(",")
    }
}

/// The menu bar's own icon: the application icon, drawn small.
///
/// Not a template image — the artwork is colourful, and flattening it to a monochrome
/// silhouette would make it one more indistinguishable grey glyph among a dozen.
private struct MenuBarIcon: View {
    let delegate: AppDelegate
    /// Lends the delegate the ability to open the settings window, since only a scene can
    /// and the delegate is what hears about a second launch.
    ///
    /// Wired from the menu bar label rather than from the Settings menu item: the label is
    /// built the moment the application launches, whereas the menu's contents are not
    /// built until somebody opens the menu — so wiring it there meant a second launch did
    /// nothing at all unless the menu happened to have been opened first.
    @Environment(\.openWindow) private var openWindow

    /// The menu bar sizes itself to whatever it is handed, so the image has to be resized
    /// rather than merely displayed small: a SwiftUI `.frame` on the view leaves the
    /// underlying `NSImage` at its full 1024pt and the status item grows to match, which
    /// pushes it off the bar entirely.
    private static let image: NSImage? = {
        guard let icon = NSApplication.shared.applicationIconImage else { return nil }
        let side: CGFloat = 18
        let resized = NSImage(size: NSSize(width: side, height: side))
        resized.lockFocus()
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        resized.unlockFocus()
        return resized
    }()

    var body: some View {
        Group {
            if let image = Self.image {
                Image(nsImage: image)
            } else {
                Image(systemName: "dot.radiowaves.left.and.right")
            }
        }
        .onAppear {
            delegate.openSettingsWindow = { openWindow(id: HardwareSentryApp.settingsWindowID) }
        }
    }
}
