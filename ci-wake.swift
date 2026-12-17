// What makes a Chromium app build its accessibility tree? Usage: wake PID manual|enhanced|none
import AppKit
import ApplicationServices
let pid = pid_t(CommandLine.arguments[1])!, how = CommandLine.arguments[2]
let app = AXUIElementCreateApplication(pid)
func attr(_ e: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
func walk(_ e: AXUIElement, _ d: Int, _ roles: inout [String: Int]) {
    roles[attr(e, kAXRoleAttribute) as? String ?? "?", default: 0] += 1
    if d < 45 { for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(c, d + 1, &roles) } }
}
func look(_ t: String) { var r: [String: Int] = [:]; walk(app, 0, &r); print("  \(t): \(r.values.reduce(0, +)) nodes, web areas \(r["AXWebArea"] ?? 0), text \(r["AXTextArea"] ?? 0), buttons \(r["AXButton"] ?? 0), groups \(r["AXGroup"] ?? 0)") }
look("before")
if how == "manual" { print("  set manual:", AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue).rawValue) }
if how == "enhanced" { print("  set enhanced:", AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue) }
for ms in [200, 500, 1000, 1500, 2500] as [UInt32] { usleep(ms * 1000 / 2); look("+\(ms)") }
if how == "enhanced" { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse); usleep(800_000); look("after switching it off") }

// What macOS says about the rows of the page, and the elements around them.
func acts(_ e: AXUIElement) -> [String] { var n: CFArray?; AXUIElementCopyActionNames(e, &n); return n as? [String] ?? [] }
func rows(_ e: AXUIElement, _ d: Int) {
    let text = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attr(e, $0) as? String }.joined(separator: "|")
    if ["Bruno", "Erika", "Send"].contains(where: text.contains) {
        var line = "", n: AXUIElement? = e
        for _ in 0..<4 { guard let x = n else { break }; line += " <- \(attr(x, kAXRoleAttribute) as? String ?? "?")\(acts(x).contains("AXPress") ? "[press]" : "")"; n = attr(x, kAXParentAttribute).map { $0 as! AXUIElement } }
        print("  row \(text):\(line)")
    }
    if d < 45 { for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { rows(c, d + 1) } }
}
if how == "none" { rows(app, 0) }
