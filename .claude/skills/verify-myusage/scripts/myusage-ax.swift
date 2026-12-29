// Drives one MyUsage process through the Accessibility API, the way the owner uses it: the menu bar item, the
// popover, its buttons and its … menu. Compiled and called by `myusage-verify`; it prints no secret, because MyUsage's
// popover shows none.
//
// usage: myusage-ax <pid> <command> [argument]
//   trusted          exit 0 when this process may use Accessibility
//   item             the menu bar item's frame in screen points: "x y w h"
//   window           the popover's window id, or "none"
//   open | close     open or close the popover through the menu bar item, then print the window id
//   tree             the popover's accessibility tree, one element per line
//   texts            every name and text in the popover, one per line
//   press <name>     press the button, menu button, check box or link whose name is <name>, and print what changed;
//                    with MYUSAGE_AX_SHOT=<png> also capture the answer. Buttons that open Chrome are refused.
//   shot <png>       capture the popover as <png> and its tree beside it
//   menu-list        the items of the … menu, "✓" before a chosen one; the menu is closed again
//   menu <A>[><B>]   choose an item of the … menu; ">" walks into a submenu
//   settings [<pane>]          open the Settings window through the … menu, or switch its pane; print the window's title
//   settings-tree              the Settings window's accessibility tree
//   settings-press <c>[=<v>]   press the control named <c>; with a value, choose <v> in a pop-up button or set a slider
//   settings-shot <png>        capture the Settings window as <png> and its tree beside it
import AppKit
import ApplicationServices

/// One attribute of an element, or nil when the element does not have it.
func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func text(_ element: AXUIElement, _ name: String) -> String? {
    guard let value = attribute(element, name) else { return nil }
    if let string = value as? String { return string.isEmpty ? nil : string }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

/// The names a person or VoiceOver would use for an element: its title, description and value.
func names(_ element: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute].compactMap { text(element, $0) }
}

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2, let pid = pid_t(arguments[0]) else {
    fail("usage: myusage-ax <pid> trusted|item|window|open|close|tree|texts|press <name>|shot <png>|menu-list|menu <A>[><B>]|settings [<pane>]|settings-tree|settings-press <c>[=<v>]|settings-shot <png>", 64)
}
let command = arguments[1]
let argument = arguments.count > 2 ? arguments[2...].joined(separator: " ") : nil

guard AXIsProcessTrusted() else {
    fail("not trusted for Accessibility: allow the terminal app under Privacy & Security → Accessibility", 4)
}
if command == "trusted" { print("trusted"); exit(0) }
guard NSRunningApplication(processIdentifier: pid) != nil else { fail("no process \(pid)", 2) }

let app = AXUIElementCreateApplication(pid)
// A slow main thread, such as one waiting for a Keychain answer, must not hang the helper.
AXUIElementSetMessagingTimeout(app, 3)

/// MyUsage's status item: the only child of the app's extras menu bar.
func menuBarItem() -> AXUIElement {
    guard let bar = attribute(app, "AXExtrasMenuBar"), let item = children(bar as! AXUIElement).first else {
        fail("no menu bar item: MyUsage has not placed it yet", 3)
    }
    return item
}

/// The popover's window: the on-screen window of this process that is taller than the menu bar. The … menu is a window
/// of this process too, at the pop-up menu level above the popover's, so windows from that level up are left out. The
/// Settings window is at the normal level, 0, below the popover's.
func popoverWindow() -> Int? {
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
    return list.first { info in
        (info[kCGWindowOwnerPID as String] as? pid_t) == pid
            && ((info[kCGWindowBounds as String] as? [String: CGFloat])?["Height"] ?? 0) > 100
            && (1..<menuLevel).contains(info[kCGWindowLayer as String] as? Int ?? 0)
    }?[kCGWindowNumber as String] as? Int
}

func walk(_ element: AXUIElement, depth: Int = 0, _ visit: (AXUIElement, Int) -> Void) {
    visit(element, depth)
    for child in children(element) { walk(child, depth: depth + 1, visit) }
}

/// Waits up to `seconds` for `done`, polling every 100 ms.
func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if done() { return true }
        usleep(100_000)
    }
    return done()
}

func openPopover() -> AXUIElement? {
    children(menuBarItem()).first { text($0, kAXRoleAttribute) == "AXPopover" }
}

/// The popover's root element, opened first when it is closed. AppKit hangs it under the menu bar item, not under the
/// app's windows. MyUsage closes it whenever another app comes forward, so a command opens it again the way the owner
/// does, with a press of the item.
func popoverRoot() -> AXUIElement {
    if let root = openPopover(), popoverWindow() != nil { return root }
    guard showPopover(), let root = openPopover() else { fail("the popover did not open after three presses of the item", 5) }
    // SwiftUI fills the popover a moment after AppKit shows it.
    _ = wait(1, until: { !children(root).isEmpty })
    return root
}

/// Opens the popover with up to three presses of the menu bar item. The item toggles the popover, and the owner's own
/// clicks can close it in between, or close it right after a press.
func showPopover() -> Bool {
    let shown = { openPopover() != nil && popoverWindow() != nil }
    for _ in 0..<3 where !shown() {
        AXUIElementPerformAction(menuBarItem(), kAXPressAction as CFString)
        _ = wait(1.5, until: shown)
    }
    return shown()
}

/// Every name and text in the popover, in reading order, without repeats.
func popoverTexts(_ root: AXUIElement) -> [String] {
    var seen = Set<String>(), lines: [String] = []
    walk(root) { element, _ in
        for name in names(element) where seen.insert(name).inserted { lines.append(name) }
    }
    return lines
}

/// The popover's accessibility tree, one element per line, indented by depth: role, subrole, names, "(off)".
func treeText(_ root: AXUIElement) -> String {
    var lines = ""
    walk(root) { element, depth in
        let role = text(element, kAXRoleAttribute) ?? "?"
        let subrole = text(element, kAXSubroleAttribute).map { "[\($0)]" } ?? ""
        let enabled = (attribute(element, kAXEnabledAttribute) as? Bool) == false ? " (off)" : ""
        let label = names(element).map { "\"\($0)\"" }.joined(separator: " ")
        lines += String(repeating: "  ", count: depth) + role + subrole + (label.isEmpty ? "" : " " + label) + enabled + "\n"
    }
    return lines
}

/// Saves the open popover as `<png>` and its tree beside it, before the owner's next click can close it. Returns
/// whether the popover was still open after the capture, so that the picture shows it and not its closing.
func capture(_ root: AXUIElement, to png: String, window find: () -> Int? = popoverWindow) -> Bool {
    guard let window = find() else { return false }
    try? treeText(root).write(toFile: (png as NSString).deletingPathExtension + ".tree.txt", atomically: true, encoding: .utf8)
    let screencapture = Process()
    screencapture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    screencapture.arguments = ["-x", "-o", "-l", String(window), png]
    guard (try? screencapture.run()) != nil else { return false }
    screencapture.waitUntilExit()
    return screencapture.terminationStatus == 0 && find() == window
}

/// The Settings window's id: this process's on-screen window at the normal level that is no alert, which has no title.
func settingsWindowID() -> Int? {
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    return list.first { info in
        (info[kCGWindowOwnerPID as String] as? pid_t) == pid && (info[kCGWindowLayer as String] as? Int) == 0
            && !((info[kCGWindowName as String] as? String) ?? "").isEmpty
    }?[kCGWindowNumber as String] as? Int
}

let settingsPanes: Set<String> = ["General", "Appearance", "Accounts"]

func openSettings() -> AXUIElement? {
    ((attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).first {
        settingsPanes.contains(text($0, kAXTitleAttribute) ?? "")
    }
}

/// The Settings window, opened first through the … menu's Settings… when it is closed.
func settingsRoot() -> AXUIElement {
    if let root = openSettings() { return root }
    let menu = openEllipsisMenu()
    guard let item = menuItems(of: menu).first(where: { text($0, kAXTitleAttribute) == "Settings…" }) else {
        closeMenu(menu)
        fail("the … menu has no Settings…: run menu-list", 12)
    }
    AXUIElementPerformAction(item, kAXPressAction as CFString)
    guard wait(4, until: { openSettings() != nil }), let root = openSettings() else { fail("the Settings window did not open", 15) }
    usleep(300_000)
    return root
}

/// The names of a control and of the text beside it that macOS links to it as its title, which is what VoiceOver reads
/// for a switch in a form.
func controlNames(_ element: AXUIElement) -> [String] {
    names(element) + (attribute(element, kAXTitleUIElementAttribute).map { names($0 as! AXUIElement) } ?? [])
}

let pressable: Set<String> = ["AXButton", "AXMenuButton", "AXCheckBox", "AXLink", "AXRadioButton", "AXPopUpButton",
                              "AXDisclosureTriangle", "AXMenuItem"]

/// The … menu's open menu, searched under the menu button and then under the app.
func openMenu(under button: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    for root in [button, app] where found == nil {
        walk(root) { element, _ in
            if found == nil, text(element, kAXRoleAttribute) == "AXMenu" { found = element }
        }
    }
    return found
}

func menuItems(of menu: AXUIElement) -> [AXUIElement] {
    children(menu).filter { text($0, kAXRoleAttribute) == "AXMenuItem" }
}

func describeMenuItem(_ item: AXUIElement) -> String? {
    guard let title = text(item, kAXTitleAttribute) else { return nil }  // a separator has no title
    let checked = text(item, "AXMenuItemMarkChar") != nil
    let enabled = (attribute(item, kAXEnabledAttribute) as? Bool) ?? true
    let submenu = children(item).contains { text($0, kAXRoleAttribute) == "AXMenu" }
    return (checked ? "✓ " : "  ") + title + (submenu ? " >" : "") + (enabled ? "" : "  (off)")
}

func ellipsisMenuButton() -> AXUIElement {
    var button: AXUIElement?
    walk(popoverRoot()) { element, _ in
        if button == nil, text(element, kAXRoleAttribute) == "AXMenuButton" { button = element }
    }
    guard let button else { fail("no … menu button in the popover", 6) }
    return button
}

/// Opens the … menu and returns it. A popover that has just opened can drop the first press, so press up to three
/// times.
func openEllipsisMenu() -> AXUIElement {
    for _ in 0..<3 {
        let button = ellipsisMenuButton()
        AXUIElementPerformAction(button, kAXPressAction as CFString)
        var menu: AXUIElement?
        if wait(1, until: { menu = openMenu(under: button); return menu != nil }), let menu { return menu }
    }
    fail("the … menu did not open after three presses", 11)
}

func closeMenu(_ menu: AXUIElement) {
    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
}

switch command {
case "item":
    let item = menuBarItem()
    var origin = CGPoint.zero, size = CGSize.zero
    if let position = attribute(item, kAXPositionAttribute) { AXValueGetValue(position as! AXValue, .cgPoint, &origin) }
    if let extent = attribute(item, kAXSizeAttribute) { AXValueGetValue(extent as! AXValue, .cgSize, &size) }
    print("\(Int(origin.x)) \(Int(origin.y)) \(Int(size.width)) \(Int(size.height))")

case "window":
    print(popoverWindow().map(String.init) ?? "none")

case "open":
    guard showPopover(), let window = popoverWindow() else { fail("the popover did not open after three presses of the item", 7) }
    print(window)

case "close":
    if popoverWindow() != nil {
        AXUIElementPerformAction(menuBarItem(), kAXPressAction as CFString)
        _ = wait(3, until: { popoverWindow() == nil })
    }
    print(popoverWindow().map(String.init) ?? "none")

case "tree":
    print(treeText(popoverRoot()), terminator: "")

case "texts":
    popoverTexts(popoverRoot()).forEach { print($0) }

case "press":
    guard let name = argument else { fail("press needs a name", 64) }
    let blockedBrowserAction: (String) -> Bool = { label in
        label.hasPrefix("Sign In to") || label.hasPrefix("Open ") || label.hasPrefix("Install ")
    }
    // Sign In to …, Open …, and Install … open a page in the owner's browser.
    if blockedBrowserAction(name) {
        fail("\"\(name)\" opens the owner's browser: never press it", 14)
    }
    let root = popoverRoot()
    var target: AXUIElement?
    walk(root) { element, _ in
        if target == nil, pressable.contains(text(element, kAXRoleAttribute) ?? ""), names(element).contains(name) {
            target = element
        }
    }
    guard let target else { fail("no pressable element named \"\(name)\" in the popover: run tree", 8) }
    if let blocked = names(target).first(where: blockedBrowserAction) {
        fail("\"\(blocked)\" opens the owner's browser: never press it", 14)
    }
    if (attribute(target, kAXEnabledAttribute) as? Bool) == false { fail("\"\(name)\" is off", 9) }
    let before = popoverTexts(root)
    let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
    guard result == .success else { fail("pressing \"\(name)\" failed: AXError \(result.rawValue)", 10) }
    print("pressed \(name)")
    // The popover answers a press in place and clears that answer at the next opening, so report the change at once:
    // what the press added and removed, after it settles or after 3 s.
    var after = before
    _ = wait(3, until: { after = popoverTexts(root); return after != before })
    usleep(150_000)
    after = openPopover().map(popoverTexts) ?? after
    // With MYUSAGE_AX_SHOT set, the answer is captured here, while it is on screen.
    let shot = ProcessInfo.processInfo.environment["MYUSAGE_AX_SHOT"].flatMap { $0.isEmpty ? nil : $0 }
    let captured = shot.map { capture(root, to: $0) }
    for line in after where !before.contains(line) { print("+ \(line)") }
    for line in before where !after.contains(line) { print("- \(line)") }
    if after == before { print("(no change in the popover within 3 s)") }
    if let shot, let captured {
        guard captured else { fail("the popover closed before the shot: press again once the owner pauses", 13) }
        print(shot)
        print((shot as NSString).deletingPathExtension + ".tree.txt")
    }

case "shot":
    guard let png = argument else { fail("shot needs a file name", 64) }
    guard capture(popoverRoot(), to: png) else { fail("the popover closed during the shot: run it again", 13) }
    print(png)
    print((png as NSString).deletingPathExtension + ".tree.txt")

case "menu-list":
    let menu = openEllipsisMenu()
    for item in menuItems(of: menu) {
        if let line = describeMenuItem(item) { print(line) }
        // Submenus are listed one level deep, indented.
        if let submenu = children(item).first(where: { text($0, kAXRoleAttribute) == "AXMenu" }) {
            for subitem in menuItems(of: submenu) { if let line = describeMenuItem(subitem) { print("    " + line) } }
        }
    }
    closeMenu(menu)

case "menu":
    guard let path = argument?.split(separator: ">").map({ $0.trimmingCharacters(in: .whitespaces) }), !path.isEmpty else {
        fail("menu needs a path such as \"Theme>Classic\"", 64)
    }
    let menu = openEllipsisMenu()
    var current = menu
    for (index, title) in path.enumerated() {
        guard let item = menuItems(of: current).first(where: { text($0, kAXTitleAttribute) == title }) else {
            closeMenu(menu)
            fail("no menu item \"\(title)\": run menu-list", 12)
        }
        if (attribute(item, kAXEnabledAttribute) as? Bool) == false { closeMenu(menu); fail("\"\(title)\" is off", 9) }
        if index == path.count - 1 {
            AXUIElementPerformAction(item, kAXPressAction as CFString)
            // AppKit runs the item's action once the menu has closed: wait for that, so that the caller reads its
            // effect and not the state before it.
            _ = wait(2, until: { openMenu(under: app) == nil })
            usleep(300_000)
            print("chose \(path.joined(separator: " > "))")
        } else {
            guard let submenu = children(item).first(where: { text($0, kAXRoleAttribute) == "AXMenu" }) else {
                closeMenu(menu)
                fail("\"\(title)\" has no submenu", 12)
            }
            current = submenu
        }
    }

case "settings":
    var root = settingsRoot()
    if let pane = argument {
        guard settingsPanes.contains(pane) else { fail("no pane \"\(pane)\": General, Appearance or Accounts", 12) }
        walk(root) { element, _ in
            if text(element, kAXRoleAttribute) == "AXButton", names(element).contains(pane) {
                AXUIElementPerformAction(element, kAXPressAction as CFString)
            }
        }
        guard wait(2, until: { openSettings().flatMap { text($0, kAXTitleAttribute) } == pane }) else {
            fail("the window did not switch to \(pane)", 15)
        }
        // The window grows or shrinks to the pane.
        usleep(400_000)
        root = settingsRoot()
    }
    print(text(root, kAXTitleAttribute) ?? "?")

case "settings-tree":
    print(treeText(settingsRoot()), terminator: "")

case "settings-press":
    guard let whole = argument else { fail("settings-press needs a control", 64) }
    let parts = whole.split(separator: "=", maxSplits: 1).map(String.init)
    var target: AXUIElement?
    walk(settingsRoot()) { element, _ in
        let role = text(element, kAXRoleAttribute) ?? ""
        if target == nil, pressable.contains(role) || role == "AXSlider", controlNames(element).contains(parts[0]) { target = element }
    }
    guard let target else { fail("no control named \"\(parts[0])\" in this pane: run settings-tree", 8) }
    if (attribute(target, kAXEnabledAttribute) as? Bool) == false { fail("\"\(parts[0])\" is off", 9) }
    if text(target, kAXRoleAttribute) == "AXSlider" {
        guard parts.count == 2, let value = Double(parts[1]) else { fail("a slider needs a value, such as =0.55", 64) }
        // SwiftUI's slider takes no value through Accessibility, only steps, which is how VoiceOver moves it.
        for _ in 0..<20 {
            guard let now = attribute(target, kAXValueAttribute) as? Double, abs(now - value) > 0.01 else { break }
            AXUIElementPerformAction(target, (now < value ? kAXIncrementAction : kAXDecrementAction) as CFString)
            usleep(80_000)
        }
    } else {
        AXUIElementPerformAction(target, kAXPressAction as CFString)
        if parts.count == 2 {
            var menu: AXUIElement?
            guard wait(2, until: { menu = openMenu(under: target); return menu != nil }), let menu,
                  let item = menuItems(of: menu).first(where: { text($0, kAXTitleAttribute) == parts[1] }) else {
                fail("no choice \"\(parts[1])\" in \"\(parts[0])\"", 12)
            }
            AXUIElementPerformAction(item, kAXPressAction as CFString)
        }
    }
    usleep(400_000)
    print("pressed \(whole)")

case "settings-shot":
    guard let png = argument else { fail("settings-shot needs a file name", 64) }
    guard capture(settingsRoot(), to: png, window: settingsWindowID) else { fail("the Settings window closed during the shot", 13) }
    print(png)
    print((png as NSString).deletingPathExtension + ".tree.txt")

default:
    fail("unknown command \(command)", 64)
}
