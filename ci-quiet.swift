// Can a click reach a web page without moving the pointer or taking the front from the user's app?
// Usage: quiet PID X Y variant   (global points). Each variant clicks, types a letter and presses Return.
import AppKit
import ApplicationServices

let a = CommandLine.arguments, pid = pid_t(a[1])!, at = CGPoint(x: Double(a[2])!, y: Double(a[3])!), variant = a[4]
let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
typealias PostRecord = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32
typealias PostToPid = @convention(c) (pid_t, CGEvent) -> Void
typealias SetLocation = @convention(c) (CGEvent, CGPoint) -> Void
typealias ForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
func sym<T>(_ n: String, _ t: T.Type) -> T? { (dlsym(sky, n) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), n)).map { unsafeBitCast($0, to: t) } }
let postRecord = sym("SLPSPostEventRecordTo", PostRecord.self), slPost = sym("SLEventPostToPid", PostToPid.self)
let setLocation = sym("CGEventSetWindowLocation", SetLocation.self), forPID = sym("GetProcessForPID", ForPID.self)
print("  symbols: record \(postRecord != nil) post \(slPost != nil) location \(setLocation != nil) psn \(forPID != nil)")

var wid: UInt32 = 0, origin = CGPoint.zero
for w in CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
    let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:], r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    if r.contains(at) { wid = UInt32(w[kCGWindowNumber as String] as? Int ?? 0); origin = r.origin; break }
}
func nap(_ ms: UInt32) { usleep(ms * 1000) }

/// The target believes its window is active; nothing is raised and the front app is not told anything.
func focusQuietly() {
    guard let postRecord, let forPID else { return print("  no focus symbols") }
    var psn = [UInt32](repeating: 0, count: 2)
    let err = psn.withUnsafeMutableBytes { forPID(pid, $0.baseAddress!) }
    func send(_ fill: (inout [UInt8]) -> Void) -> Int32 {
        var b = [UInt8](repeating: 0, count: 0xf8); b[0x04] = 0xf8; fill(&b)
        withUnsafeBytes(of: wid) { for i in 0..<4 { b[0x3c + i] = $0[i] } }
        return psn.withUnsafeMutableBytes { p in b.withUnsafeMutableBufferPointer { postRecord(p.baseAddress!, $0.baseAddress!) } }
    }
    let r1 = send { $0[0x08] = 0x0d; $0[0x8a] = 0x01 }; nap(20)
    var r2: Int32 = 0
    if variant.contains("key") { for k: UInt8 in [1, 2] { r2 = send { $0[0x08] = k; $0[0x3a] = 0x10; for i in 0x20..<0x30 { $0[i] = 0xff } } } }
    print("  focus: psn \(err) active \(r1) key \(r2)"); nap(60)
}
func mouse(_ t: NSEvent.EventType, _ p: CGPoint, _ n: Int) {
    let main = CGDisplayBounds(CGMainDisplayID()).height
    guard let e = NSEvent.mouseEvent(with: t, location: NSPoint(x: p.x, y: main - p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: Int(wid), context: nil, eventNumber: n, clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1)?.cgEvent else { return print("  no event") }
    e.location = p
    for (f, v) in [(1, 1), (3, 0), (7, 3), (40, Int64(pid)), (51, Int64(wid)), (91, Int64(wid)), (92, Int64(wid))] as [(UInt32, Int64)] { e.setIntegerValueField(CGEventField(rawValue: f)!, value: v) }
    setLocation?(e, CGPoint(x: p.x - origin.x, y: p.y - origin.y))
    if variant.contains("sl"), let slPost { slPost(pid, e) } else { e.postToPid(pid) }
}
func click(_ p: CGPoint) { mouse(.mouseMoved, p, 0); nap(15); mouse(.leftMouseDown, p, 1); nap(20); mouse(.leftMouseUp, p, 1); nap(120) }
func key(_ code: CGKeyCode, _ s: String) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: down)!
        let u = Array(s.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
        if variant.contains("sl"), let slPost { slPost(pid, e) } else { e.postToPid(pid) }
        nap(15)
    }
}
let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?", pointer = CGEvent(source: nil)!.location
if variant.contains("focus") { focusQuietly() }
if variant.contains("primer") { click(CGPoint(x: -1, y: -1)) }
click(at)
if a.count > 5 { click(CGPoint(x: Double(a[5])!, y: Double(a[6])!)); key(0, "hello"); nap(150); key(36, "\r"); nap(300) }
print("  window \(wid) front \(front) -> \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") pointer moved \(CGEvent(source: nil)!.location != pointer)")
