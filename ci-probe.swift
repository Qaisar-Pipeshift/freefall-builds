// Which ways of clicking, typing and pressing Return does a web app in Chrome accept, in front and behind another window?
// Usage: probe PID X Y  (global points). The page (ci-web.py) reports every event it really gets.
import AppKit
import ApplicationServices

let a = CommandLine.arguments
let pid = pid_t(a[1])!, at = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
let src = CGEventSource(stateID: .privateState)
func nap(_ ms: UInt32) { usleep(ms * 1000) }
func mark(_ s: String) {
    var r = URLRequest(url: URL(string: "http://127.0.0.1:8899/mark")!); r.httpMethod = "POST"; r.httpBody = "\"\(s)\"".data(using: .utf8)
    let g = DispatchSemaphore(value: 0); URLSession.shared.dataTask(with: r) { _, _, _ in g.signal() }.resume(); _ = g.wait(timeout: .now() + 2)
}
func window() -> Int64 {
    let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in info where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        if CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(at) { return Int64(w[kCGWindowNumber as String] as? Int ?? 0) }
    }
    return 0
}
let wid = window()
enum To { case hid, pid }
func post(_ e: CGEvent, _ to: To) { if to == .hid { e.post(tap: .cghidEventTap) } else { e.postToPid(pid) } }
func mouse(_ t: CGEventType, _ to: To, win: Bool, click: Int64 = 1) {
    let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: at, mouseButton: .left)!
    if t != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: click) }
    if win { for f: UInt32 in [91, 92, 51] { e.setIntegerValueField(CGEventField(rawValue: f)!, value: wid) } }
    post(e, to)
}
func click(_ to: To, win: Bool = false, move: Bool = false) {
    if move { mouse(.mouseMoved, to, win: win); nap(30) }
    mouse(.leftMouseDown, to, win: win); nap(30); mouse(.leftMouseUp, to, win: win); nap(250)
}
func type(_ s: String, _ to: To) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)!
        let u = Array(s.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u); post(e, to); nap(20)
    }
    nap(200)
}
func ret(_ to: To) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: down)!
        var u: UniChar = 13; e.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u); post(e, to); nap(20)
    }
    nap(400)
}
let app = AXUIElementCreateApplication(pid)
func attr(_ e: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
func find(_ e: AXUIElement, _ depth: Int = 0) -> AXUIElement? {
    let role = attr(e, kAXRoleAttribute) as? String ?? ""
    if role == "AXTextArea" || role == "AXTextField" { return e }
    if depth > 40 { return nil }
    for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let f = find(c, depth + 1) { return f } }
    return nil
}
func report(_ s: String) { print("   ", s) }

print("pid \(pid) window \(wid) trusted \(AXIsProcessTrusted()) front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
let tests: [(String, () -> Void)] = [
    ("A pid, plain", { click(.pid); type("A", .pid); ret(.pid) }),
    ("B pid, window fields", { click(.pid, win: true); type("B", .pid); ret(.pid) }),
    ("C pid, move first, window fields", { click(.pid, win: true, move: true); type("C", .pid); ret(.pid) }),
    ("D AX focus, then pid keys", {
        report("manual AX: \(AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue).rawValue)"); nap(1500)
        guard let f = find(app) else { return report("no text field in the AX tree") }
        report("focus: \(AXUIElementSetAttributeValue(f, kAXFocusedAttribute as CFString, kCFBooleanTrue).rawValue)"); nap(200)
        type("D", .pid); ret(.pid)
    }),
    ("E AX focus and AX text, pid Return", {
        guard let f = find(app) else { return report("no text field in the AX tree") }
        AXUIElementSetAttributeValue(f, kAXFocusedAttribute as CFString, kCFBooleanTrue); nap(150)
        report("selected text: \(AXUIElementSetAttributeValue(f, kAXSelectedTextAttribute as CFString, "E" as CFString).rawValue) value now: \(attr(f, kAXValueAttribute) as? String ?? "nil")"); nap(200)
        ret(.pid)
    }),
    ("F AX app frontmost attribute, then pid click and keys", {
        report("frontmost: \(AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue).rawValue)"); nap(500)
        click(.pid, win: true); type("F", .pid); ret(.pid)
    }),
    ("G hid (Drive)", { click(.hid); type("G", .hid); ret(.hid) }),
]
for (name, run) in tests { mark(name); print("--", name); run(); nap(300) }
print("front after: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
