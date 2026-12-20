import AppKit
import CoreGraphics
import FreefallClient
import FreefallCore
import ImageIO

/// `freefall-client viewcheck --app NAME --probe X,Y,W,H [--out DIR]`: Background mode's view of an app behind
/// other windows, on this Mac's real screen. Captures the whole display, then asks the capture to show only NAME
/// (as a Background task does when the app it works in is covered), and prints the mean colour of the probe
/// rectangle (global points) in both pictures. CI covers a coloured page with another window: the whole display
/// shows the cover there, the app alone shows the page.
enum ViewCheck {
    final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [CapturedFrame] = []
        func add(_ f: CapturedFrame) { lock.withLock { all.append(f) } }
        func first(where ok: (CapturedFrame) -> Bool) -> CapturedFrame? { lock.withLock { all.first(where: ok) } }
    }

    static func run(_ args: Args) {
        guard let name = args.app, let probe = args.options["probe"]?.split(separator: ",").compactMap({ Double($0) }),
              probe.count == 4 else {
            print("viewcheck needs --app NAME --probe X,Y,W,H")
            exit(2)
        }
        let app = Probe.app(name)
        let frames = Frames()
        var options = CaptureOptions()
        options.mode = .screen
        let capturer = ScreenCapturer(options: options, clock: SessionClock()) { frames.add($0) }
        capturer.onLog = { print("capture: \($0)") }
        capturer.onError = { print("capture error: \($0)") }
        final class Started: @unchecked Sendable { var error: Error? }
        let started = DispatchSemaphore(value: 0), box = Started()
        Task {
            do { try await capturer.start() } catch { box.error = error }
            started.signal()
        }
        started.wait()
        if let startError = box.error {
            print("VIEWCHECK: capture did not start: \(startError.localizedDescription)")
            exit(1)
        }
        let whole = wait(10) { frames.first { $0.app == nil } }
        capturer.showOnly(ScreenCapturer.ShownApp(pid: app.processIdentifier, name: app.localizedName ?? name))
        let alone = wait(10) { frames.first { $0.app != nil } }
        capturer.stop()
        let out = args.options["out"]
        for (label, f) in [("whole", whole), ("alone", alone)] {
            guard let f else {
                print("\(label.uppercased()): no frame")
                continue
            }
            if let out { try? f.jpeg.write(to: URL(fileURLWithPath: out).appendingPathComponent("view-\(label).jpg")) }
            let rgb = mean(f, probe: probe).map { "\(Int($0.r)),\(Int($0.g)),\(Int($0.b))" } ?? "?"
            print("\(label.uppercased()): app=\(f.app ?? "-") size=\(f.width)x\(f.height) probe rgb=\(rgb)")
        }
        exit(alone == nil ? 1 : 0)
    }

    static func wait(_ seconds: Double, _ found: () -> CapturedFrame?) -> CapturedFrame? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let f = found() { return f }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        return found()
    }

    /// Mean colour of a rectangle (global points) in a frame, or nil when it is off the frame.
    static func mean(_ f: CapturedFrame, probe: [Double]) -> (r: Double, g: Double, b: Double)? {
        let m = f.mapping
        guard let a = m.toShot(probe[0], probe[1]), let b = m.toShot(probe[0] + probe[2] - 1, probe[1] + probe[3] - 1),
              b.x > a.x, b.y > a.y,
              let src = CGImageSourceCreateWithData(f.jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let crop = img.cropping(to: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)) else { return nil }
        let w = crop.width, h = crop.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = (0.0, 0.0, 0.0)
        for i in stride(from: 0, to: px.count, by: 4) {
            sum.0 += Double(px[i]); sum.1 += Double(px[i + 1]); sum.2 += Double(px[i + 2])
        }
        let n = Double(w * h)
        return (sum.0 / n, sum.1 / n, sum.2 / n)
    }
}
