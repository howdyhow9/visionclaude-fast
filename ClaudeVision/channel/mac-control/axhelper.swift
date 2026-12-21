// axhelper: drive Mac apps through the Accessibility API, without moving the pointer.
// Called by the VisionClaude channel server (server.ts), which adds the safety gate.
//
//   axhelper apps
//   axhelper observe  <app>
//   axhelper describe <app> <id>
//   axhelper act      <app> <id> press|focus|type [text]
//   axhelper key      <app> <combo> [--confirmed]       e.g. cmd+t, ctrl+tab, return
//   axhelper menu     <app> "File > New Window"
//
// Every command prints one JSON object. Exit status 0 means ok.
import Cocoa
import ApplicationServices

// MARK: - Output

func out(_ d: [String: Any]) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit((d["ok"] as? Bool) == true ? 0 : 1)
}

func fail(_ code: String, _ message: String) -> Never {
    out(["ok": false, "code": code, "error": message])
}

// MARK: - AX helpers

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
    guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

func text(_ el: AXUIElement, _ name: String) -> String? {
    guard let s = attr(el, name) as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

func children(_ el: AXUIElement) -> [AXUIElement] {
    (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func actionNames(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success, let a = names as? [String] else { return [] }
    return a
}

func clip(_ s: String, _ n: Int) -> String {
    let one = s.replacingOccurrences(of: "\n", with: " ")
    return one.count > n ? String(one.prefix(n)) + "…" : one
}

// MARK: - Apps

func regularApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
}

func findApp(_ name: String) -> NSRunningApplication {
    let n = name.lowercased().trimmingCharacters(in: .whitespaces)
    let apps = regularApps()
    let match = apps.first { $0.localizedName?.lowercased() == n || $0.bundleIdentifier?.lowercased() == n }
        ?? apps.first { ($0.localizedName?.lowercased() ?? "").hasPrefix(n) }
        ?? apps.first { ($0.localizedName?.lowercased() ?? "").contains(n) }
    guard let app = match else { fail("no_app", "\(name) isn't running.") }
    return app
}

func axApp(_ app: NSRunningApplication) -> AXUIElement {
    let el = AXUIElementCreateApplication(app.processIdentifier)
    // Chromium and Electron apps only build their accessibility tree when asked.
    // Chrome, Brave, Edge and Arc use AXEnhancedUserInterface instead. Setting either is harmless elsewhere.
    let chromium = ["com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser", "com.vivaldi.vivaldi"]
        .contains { (app.bundleIdentifier ?? "").lowercased().hasPrefix($0) }
    let name = chromium ? "AXEnhancedUserInterface" : "AXManualAccessibility"
    let wasOn = (attr(el, name) as? Bool) ?? false
    if !wasOn, AXUIElementSetAttributeValue(el, name as CFString, kCFBooleanTrue) == .success {
        usleep(400_000) // give the app a moment to build the tree
    }
    return el
}

func rootWindow(_ app: AXUIElement) -> AXUIElement? {
    element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
        ?? (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first
}

// MARK: - Walking the tree

struct Item {
    let el: AXUIElement
    let role: String
    let label: String
    let value: String?
    let secure: Bool
    let enabled: Bool
}

let interactiveRoles: Set<String> = [
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink",
    "AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXSearchField", "AXDisclosureTriangle",
    "AXIncrementor", "AXColorWell",
]
let leafRoles: Set<String> = ["AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXPopUpButton", "AXCheckBox", "AXRadioButton"]
let containerRoles: Set<String> = ["AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup", "AXWebArea", "AXToolbar", "AXList", "AXTable", "AXOutline", "AXLayoutArea", "AXSheet"]

func childText(_ el: AXUIElement, depth: Int = 0) -> String? {
    guard depth < 3 else { return nil }
    for c in children(el) {
        if text(c, kAXRoleAttribute) == "AXStaticText", let v = text(c, kAXValueAttribute) { return v }
        if let t = text(c, kAXTitleAttribute) { return t }
        if let t = childText(c, depth: depth + 1) { return t }
    }
    return nil
}

let subroleNames: [String: String] = [
    "AXCloseButton": "close window", "AXMinimizeButton": "minimize window",
    "AXFullScreenButton": "full screen", "AXZoomButton": "zoom window",
]

func label(_ el: AXUIElement) -> String {
    let s = text(el, kAXTitleAttribute) ?? text(el, kAXDescriptionAttribute)
        ?? text(el, kAXSubroleAttribute).flatMap { subroleNames[$0] }
        ?? text(el, kAXPlaceholderValueAttribute) ?? text(el, kAXHelpAttribute)
        ?? childText(el) ?? ""
    return clip(s, 80)
}

/// Deterministic depth-first walk. The same UI gives the same ids, which lets `act` recheck its target.
func walk(_ root: AXUIElement) -> (items: [Item], texts: [String]) {
    var items: [Item] = [], texts: [String] = [], seen = Set<String>(), visited = 0

    func visit(_ el: AXUIElement, _ depth: Int) {
        visited += 1
        guard visited < 5000, depth < 45 else { return }
        let role = text(el, kAXRoleAttribute) ?? ""
        let subrole = text(el, kAXSubroleAttribute) ?? ""

        if role == "AXStaticText" {
            if texts.count < 120, let v = text(el, kAXValueAttribute), v.count > 1 {
                let t = clip(v, 160)
                if seen.insert(t).inserted { texts.append(t) }
            }
            return
        }

        var include = interactiveRoles.contains(role)
        if !include, !containerRoles.contains(role), actionNames(el).contains(kAXPressAction as String) {
            include = !label(el).isEmpty // clickable rows, cells, web "buttons" with a name
        }
        if include {
            let secure = subrole == "AXSecureTextField"
            let editable = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role)
            let value = (editable && !secure) ? text(el, kAXValueAttribute).map { clip($0, 120) } : nil
            let enabled = (attr(el, kAXEnabledAttribute) as? Bool) ?? true
            let shownRole = subrole == "AXSearchField" ? "AXSearchField" : (secure ? "AXSecureTextField" : role)
            items.append(Item(el: el, role: shownRole, label: label(el), value: value, secure: secure, enabled: enabled))
            if leafRoles.contains(role) { return }
        }
        for c in children(el) { visit(c, depth + 1) }
    }
    visit(root, 0)
    return (items, texts)
}

// MARK: - Cache for rechecking

let cacheDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/channels/visionclaude/mac-control", isDirectory: true)

func cacheURL(_ pid: pid_t) -> URL { cacheDir.appendingPathComponent("observe-\(pid).json") }

func saveCache(_ pid: pid_t, _ items: [Item]) {
    try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let rows = items.map { [$0.role, $0.label] }
    if let data = try? JSONSerialization.data(withJSONObject: rows) {
        try? data.write(to: cacheURL(pid), options: .atomic)
    }
}

/// Finds element `id` again and checks it's still the one Jarvis saw.
func resolve(_ app: NSRunningApplication, _ id: Int) -> (Item, AXUIElement) {
    guard let data = try? Data(contentsOf: cacheURL(app.processIdentifier)),
          let rows = try? JSONSerialization.jsonObject(with: data) as? [[String]] else {
        fail("observe_first", "Observe \(app.localizedName ?? "the app") first.")
    }
    let ax = axApp(app)
    guard let root = rootWindow(ax) else { fail("no_window", "\(app.localizedName ?? "The app") has no open window.") }
    let items = walk(root).items
    guard id >= 0, id < rows.count else { fail("bad_id", "No element #\(id). Observe again.") }
    guard id < items.count, items[id].role == rows[id][0], items[id].label == rows[id][1] else {
        fail("stale", "The window changed since it was observed. Observe again.")
    }
    return (items[id], ax)
}

// MARK: - Safety checks

func userIsActive() -> Bool {
    // Real keyboard/mouse input only; events Jarvis posts to an app don't count.
    let any = CGEventType(rawValue: UInt32.max)!
    return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any) < 3
}

func requireIdleUser() {
    if userIsActive() { fail("user_active", "You're using the Mac right now, so I've paused.") }
}

func requireTrust() {
    if !AXIsProcessTrusted() {
        fail("no_permission", "Accessibility permission is needed. In System Settings, Privacy & Security, Accessibility, allow the terminal app that runs Jarvis.")
    }
}

// MARK: - Keys

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
    "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
    "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
    "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
    "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

func parseCombo(_ combo: String) -> (CGKeyCode, CGEventFlags, String) {
    var flags: CGEventFlags = []
    var key: String?
    for part in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "opt", "option", "alt": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: key = part
        }
    }
    guard let k = key, let code = keyCodes[k] else { fail("bad_key", "I don't know the key \(combo).") }
    return (code, flags, k)
}

func postKey(_ pid: pid_t, _ code: CGKeyCode, _ flags: CGEventFlags) {
    let src = CGEventSource(stateID: .privateState)
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
        e.flags = flags
        e.postToPid(pid)
        usleep(8_000)
    }
}

func postText(_ pid: pid_t, _ s: String) {
    let src = CGEventSource(stateID: .privateState)
    let units = Array(s.utf16)
    var i = 0
    while i < units.count {
        let chunk = Array(units[i..<min(i + 16, units.count)])
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
            e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            e.postToPid(pid)
        }
        usleep(10_000)
        i += 16
    }
}

/// Return in a search box or address bar is fine; elsewhere it may send a message, so it needs a yes.
func returnIsSafe(_ ax: AXUIElement) -> Bool {
    guard var el = element(ax, kAXFocusedUIElementAttribute) else { return false }
    if text(el, kAXSubroleAttribute) == "AXSearchField" || text(el, kAXRoleAttribute) == "AXComboBox" { return true }
    for _ in 0..<6 {
        guard let parent = element(el, kAXParentAttribute) else { break }
        if text(parent, kAXRoleAttribute) == "AXToolbar" { return true }
        el = parent
    }
    return false
}

// MARK: - Menus

func findMenuChild(_ el: AXUIElement, _ title: String) -> AXUIElement? {
    let want = title.lowercased()
    for c in children(el) {
        if text(c, kAXRoleAttribute) == "AXMenu" { if let f = findMenuChild(c, title) { return f } }
        let t = (text(c, kAXTitleAttribute) ?? "").lowercased()
            .replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
        if t == want { return c }
    }
    return nil
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { fail("usage", "apps | observe | describe | act | key | menu") }

switch cmd {
case "apps":
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    out(["ok": true, "frontmost": front, "apps": regularApps().compactMap { $0.localizedName }.sorted()])

case "observe":
    requireTrust()
    guard args.count >= 2 else { fail("usage", "observe <app>") }
    let app = findApp(args[1])
    let ax = axApp(app)
    guard let root = rootWindow(ax) else { fail("no_window", "\(app.localizedName ?? "The app") has no open window.") }
    // Browsers and Electron apps build their tree lazily: walk again until it stops growing.
    var (items, texts) = walk(root)
    for _ in 0..<4 {
        usleep(300_000)
        let again = walk(root)
        if again.items.count == items.count && again.texts.count == texts.count { break }
        (items, texts) = again
    }
    saveCache(app.processIdentifier, items)
    let list: [[String: Any]] = items.enumerated().map { i, it in
        var d: [String: Any] = ["id": i, "role": it.role.replacingOccurrences(of: "AX", with: ""), "label": it.label]
        if let v = it.value { d["value"] = v }
        if it.secure { d["secure"] = true }
        if !it.enabled { d["enabled"] = false }
        return d
    }
    out(["ok": true, "app": app.localizedName ?? args[1], "window": text(root, kAXTitleAttribute) ?? "",
         "frontmost": app.isActive, "elements": list, "texts": texts])

case "describe":
    requireTrust()
    guard args.count >= 3, let id = Int(args[2]) else { fail("usage", "describe <app> <id>") }
    let app = findApp(args[1])
    let (item, _) = resolve(app, id)
    out(["ok": true, "app": app.localizedName ?? args[1], "id": id, "role": item.role.replacingOccurrences(of: "AX", with: ""),
         "label": item.label, "secure": item.secure, "enabled": item.enabled])

case "act":
    requireTrust()
    guard args.count >= 4, let id = Int(args[2]) else { fail("usage", "act <app> <id> press|focus|type [text]") }
    let app = findApp(args[1])
    requireIdleUser()
    let (item, _) = resolve(app, id)
    let action = args[3]
    switch action {
    case "press":
        guard item.enabled else { fail("disabled", "\"\(item.label)\" is greyed out.") }
        var err = AXUIElementPerformAction(item.el, kAXPressAction as CFString)
        if err != .success { err = AXUIElementPerformAction(item.el, kAXConfirmAction as CFString) }
        guard err == .success else { fail("press_failed", "Pressing \"\(item.label)\" didn't work.") }
        out(["ok": true, "did": "pressed", "label": item.label])
    case "focus":
        AXUIElementSetAttributeValue(item.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        out(["ok": true, "did": "focused", "label": item.label])
    case "type":
        guard !item.secure else { fail("secure_field", "That's a password field. I never type into those.") }
        let value = args.count >= 5 ? args[4...].joined(separator: " ") : ""
        AXUIElementSetAttributeValue(item.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let setOK = AXUIElementSetAttributeValue(item.el, kAXValueAttribute as CFString, value as CFString) == .success
        if !setOK || text(item.el, kAXValueAttribute) != value.trimmingCharacters(in: .whitespacesAndNewlines) {
            // Some fields (web pages) ignore AXValue; type into the app instead.
            postText(app.processIdentifier, value)
        }
        out(["ok": true, "did": "typed", "label": item.label])
    default:
        fail("usage", "act <app> <id> press|focus|type [text]")
    }

case "key":
    requireTrust()
    guard args.count >= 3 else { fail("usage", "key <app> <combo> [--confirmed]") }
    let app = findApp(args[1])
    requireIdleUser()
    let confirmed = args.contains("--confirmed")
    let (code, flags, key) = parseCombo(args[2])
    let ax = axApp(app)
    if !confirmed {
        if (key == "return" || key == "enter"), !returnIsSafe(ax) {
            fail("needs_confirmation", "Pressing Return here may send or submit something.")
        }
        if (key == "delete" || key == "backspace" || key == "forwarddelete"), flags.contains(.maskCommand) {
            fail("needs_confirmation", "That shortcut deletes things.")
        }
        if key == "q", flags.contains(.maskCommand) {
            fail("needs_confirmation", "That quits the app.")
        }
    }
    postKey(app.processIdentifier, code, flags)
    out(["ok": true, "did": "key", "combo": args[2]])

case "menu":
    requireTrust()
    guard args.count >= 3 else { fail("usage", "menu <app> \"File > New Window\"") }
    let app = findApp(args[1])
    requireIdleUser()
    let ax = axApp(app)
    guard var current = element(ax, kAXMenuBarAttribute) else { fail("no_menu", "No menu bar found.") }
    let parts = args[2].components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    for part in parts {
        guard let next = findMenuChild(current, part) else { fail("no_menu_item", "No menu item \"\(part)\".") }
        current = next
    }
    if (attr(current, kAXEnabledAttribute) as? Bool) == false { fail("disabled", "That menu item is greyed out.") }
    guard AXUIElementPerformAction(current, kAXPressAction as CFString) == .success else {
        fail("press_failed", "Choosing that menu item didn't work.")
    }
    out(["ok": true, "did": "menu", "path": parts.joined(separator: " > ")])

default:
    fail("usage", "apps | observe | describe | act | key | menu")
}
