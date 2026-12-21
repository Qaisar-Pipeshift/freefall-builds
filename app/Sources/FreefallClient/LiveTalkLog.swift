import Foundation

/// Live talk's diagnostics in a file the user can open and paste: ~/Library/Logs/Freefall/live-talk.log (also to
/// the system log). Levels, turns, echo cancelling and its error: without them a failure is a guess (2026-12-21:
/// these lines went to the system log only, where the user never saw them). Kept under 512 KB.
public enum LiveTalkLog {
    public static let url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Freefall/live-talk.log")
    private static let queue = DispatchQueue(label: "freefall.live-talk-log")
    static let maxBytes = 512 * 1024

    public static func write(_ line: String) {
        NSLog("Freefall: %@", line)
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        let data = Data("\(stamp) \(line)\n".utf8)
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes {
                try? fm.removeItem(at: url)  // start over: the newest lines are the ones that matter
            }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
