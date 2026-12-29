import AppKit

/// Builds MyUsage's main menu.
///
/// macOS draws no menu bar for an app that lives in the menu bar only, but the menu's shortcuts still work while one of
/// its windows or the popover has the keyboard. Without it Command-V could not paste a token into the popover's
/// fields, and Command-W did not close a window. `AppDelegate` sets it at launch.
@MainActor enum MainMenu {
    /// - Parameter delegate: The target of About MyUsage and Settings…, which no window answers.
    static func make(delegate: AppDelegate) -> NSMenu {
        let main = NSMenu()
        add(to: main, "MyUsage", [
            item("About MyUsage", #selector(AppDelegate.showAbout(_:)), target: delegate),
            .separator(),
            item("Settings…", #selector(AppDelegate.showSettings(_:)), ",", target: delegate),
            .separator(),
            item("Hide MyUsage", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit MyUsage", #selector(NSApplication.terminate(_:)), "q")
        ])
        add(to: main, "Edit", [
            // AppKit's text system answers these two; no public declaration names them.
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a")
        ])
        add(to: main, "Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w")
        ])
        return main
    }

    private static func add(to main: NSMenu, _ title: String, _ items: [NSMenuItem]) {
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        holder.submenu = menu
        main.addItem(holder)
    }

    /// An item whose action goes to whatever has the keyboard, unless a target is given.
    private static func item(_ title: String, _ action: Selector, _ key: String = "",
                             _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
}
