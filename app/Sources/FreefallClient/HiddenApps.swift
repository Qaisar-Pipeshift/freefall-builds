import AppKit
import CoreGraphics
import FreefallCore

/// Which running processes belong to apps the user hides (HiddenApp).
enum HiddenApps {
    static func owns(_ pid: pid_t?, in hidden: Set<String>) -> Bool {
        guard !hidden.isEmpty, let pid else { return false }
        return HiddenApp.hides(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, in: hidden)
    }

    static func inFront(_ hidden: Set<String>) -> Bool {
        !hidden.isEmpty && HiddenApp.hides(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, in: hidden)
    }

    /// A hidden app shows a window the capture filter does not leave out yet:
    /// it started after the filter was made (`covered`: the processes it knew).
    static func uncovered(_ hidden: Set<String>, covered: Set<pid_t>) -> Bool {
        guard !hidden.isEmpty else { return false }
        let new = Set(NSWorkspace.shared.runningApplications.filter { HiddenApp.hides($0.bundleIdentifier, in: hidden) }
            .map(\.processIdentifier)).subtracting(covered)
        guard !new.isEmpty, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                                     kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? pid_t).map(new.contains) ?? false }
    }
}
