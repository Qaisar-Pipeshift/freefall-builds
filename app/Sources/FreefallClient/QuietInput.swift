import AppKit
import CoreGraphics
import FreefallCore

/// Mouse clicks for one process that leave the real pointer, and the app the
/// user is in, alone.
///
/// A plain CGEvent posted to a process never reaches a web page (Chrome,
/// Slack and everything else drawn by Chromium): the page drops an event that
/// does not say which window it is for and where in it. With both, it arrives,
/// in front or behind other windows (measured on macOS 26, ci/quiet.swift).
/// The window-relative place can only be set with a function Apple does not
/// document; without it (a later macOS) `mouse` returns nil and the caller
/// says that the click could not be delivered.
enum QuietInput {
    struct Window: Equatable { var id: CGWindowID; var origin: CGPoint }

    private typealias SetLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private typealias PostRecord = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32
    private typealias SerialNumber = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        (dlsym(skyLight, name) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)).map { unsafeBitCast($0, to: type) }
    }
    private static let setLocation = symbol("CGEventSetWindowLocation", as: SetLocation.self)
    private static let postRecord = symbol("SLPSPostEventRecordTo", as: PostRecord.self)
    private static let serialNumber = symbol("GetProcessForPID", as: SerialNumber.self)

    static var canClick: Bool { setLocation != nil }

    /// Apps drawn by Chromium: browsers, and Electron apps such as Slack.
    /// Native apps keep the plain events they always got.
    static func isWebApp(_ pid: pid_t) -> Bool {
        guard let id = ProcessIdentity.of(pid) else { return false }
        kindsLock.lock()
        defer { kindsLock.unlock() }
        if let known = kinds[id] { return known }
        let app = NSRunningApplication(processIdentifier: pid)
        let framework = app?.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let web = SecureFieldMask.wantsManualAccessibility(
            bundleID: app?.bundleIdentifier, electron: framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        if kinds.count > 200 { kinds.removeAll() }
        kinds[id] = web
        return web
    }
    private static let kindsLock = NSLock()
    private static var kinds: [ProcessIdentity: Bool] = [:]

    /// While an element is clicked: the frame of its own window, so that of
    /// two overlapping windows of one app the right one gets the click. Set
    /// and read on the executor's queue only.
    nonisolated(unsafe) static var elementWindow: CGRect?

    /// The process's window on screen under `p`, else its front normal
    /// window. nil: none on this Space (minimised, hidden, elsewhere).
    static func window(pid: pid_t, at p: CGPoint?) -> Window? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var first: Window?
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID, let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let found = Window(id: id, origin: r.origin)
            if let want = elementWindow {
                if abs(r.minX - want.minX) < 3, abs(r.minY - want.minY) < 3, abs(r.width - want.width) < 3, abs(r.height - want.height) < 3 { return found }
                continue
            }
            if let p, r.contains(p) { return found }
            if first == nil, r.width > 80, r.height > 80 { first = found }
        }
        return first
    }

    static func mouse(_ type: CGEventType, at p: CGPoint, button: CGMouseButton, clicks: Int, pid: pid_t, window w: Window) -> CGEvent? {
        guard let setLocation, let kind = NSEvent.EventType(rawValue: UInt(type.rawValue)) else { return nil }
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        let moved = type == .mouseMoved
        guard let e = NSEvent.mouseEvent(with: kind, location: NSPoint(x: p.x, y: height - p.y), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(w.id), context: nil,
                                         eventNumber: 1, clickCount: moved ? 0 : clicks, pressure: down ? 1 : 0)?.cgEvent else { return nil }
        e.location = p
        if !moved { e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        e.setIntegerValueField(.mouseEventSubtype, value: 3)
        e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        for field: UInt32 in [51, 91, 92] { e.setIntegerValueField(CGEventField(rawValue: field)!, value: Int64(w.id)) }
        setLocation(e, CGPoint(x: p.x - w.origin.x, y: p.y - w.origin.y))
        return e
    }

    /// Aims an event at `w` the way a web page needs it (window under the pointer and the place inside it),
    /// like `mouse` does for clicks. False when the window-relative place cannot be set (a later macOS).
    @discardableResult
    static func aim(_ e: CGEvent, at p: CGPoint, pid: pid_t, window w: Window) -> Bool {
        guard let setLocation else { return false }
        e.location = p
        e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        for field: UInt32 in [51, 91, 92] { e.setIntegerValueField(CGEventField(rawValue: field)!, value: Int64(w.id)) }
        setLocation(e, CGPoint(x: p.x - w.origin.x, y: p.y - w.origin.y))
        return true
    }

    /// Lets the window take keys as if it were the active one. Nothing is
    /// raised, the front app stays in front and keeps the user's keyboard.
    /// `active` false takes it back, once the task is over.
    @discardableResult
    static func focus(pid: pid_t, window w: Window, active: Bool = true) -> Bool {
        guard let postRecord, let serialNumber else { return false }
        var psn: [UInt32] = [0, 0]
        guard psn.withUnsafeMutableBytes({ serialNumber(pid, $0.baseAddress!) }) == 0 else { return false }
        func send(_ fill: (inout [UInt8]) -> Void) -> Bool {
            var b = [UInt8](repeating: 0, count: 0xF8)
            b[0x04] = 0xF8
            fill(&b)
            withUnsafeBytes(of: w.id) { id in for i in 0..<4 { b[0x3C + i] = id[i] } }
            return psn.withUnsafeMutableBytes { p in b.withUnsafeMutableBufferPointer { postRecord(p.baseAddress!, $0.baseAddress!) } } == 0
        }
        var ok = send { $0[0x08] = 0x0D; $0[0x8A] = active ? 0x01 : 0x02 }  // "your window is (no longer) active"
        guard active else { return ok }
        usleep(20_000)
        for step: UInt8 in [1, 2] {  // "and it has the keys"
            ok = send { b in
                b[0x08] = step
                b[0x3A] = 0x10
                for i in 0x20..<0x30 { b[i] = 0xFF }
            } && ok
        }
        usleep(40_000)
        return ok
    }
}
