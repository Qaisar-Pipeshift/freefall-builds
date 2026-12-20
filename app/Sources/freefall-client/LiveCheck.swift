import CoreGraphics
import CoreText
import Foundation
import FreefallClient

/// `freefall-client livecheck --wav QUESTION.wav [--expect WORD] [--seconds N]`
///
/// End-to-end check of live talk against a real duplex model server, with the app's own client (DuplexTalk):
/// a recorded question stands in for the microphone, a drawn screen ("Weather in Paris") for the capture, and a
/// recorder for the speaker. Passes when the session opens, the model's voice arrives, and what it said mentions
/// `--expect` (default "paris": it must have looked at the screen). Address and key from the environment:
/// LIVE_URL (wss://host/v1/realtime) and LIVE_TOKEN. Prints timings, never the key.
enum LiveCheck {
    static func run(_ args: Args) {
        let env = ProcessInfo.processInfo.environment
        guard let urlText = args.options["url"] ?? env["LIVE_URL"], let base = LiveTalkURL.validate(urlText),
              LiveTalkURL.isDuplex(base), let url = LiveTalkURL.duplexEndpoint(base) else {
            fail("livecheck needs LIVE_URL (wss://host/v1/realtime)")
        }
        guard let wav = args.options["wav"], let question = readWAV(wav) else { fail("livecheck needs --wav (16-bit PCM WAV)") }
        let expect = (args.options["expect"] ?? "paris").lowercased()
        let tail = Double(args.options["seconds"] ?? "14") ?? 14

        let mic = FileMic(question: question)
        let player = RecordingPlayer()
        let live = DuplexTalk(mic: mic, socket: URLSessionLiveSocket(url: url, token: env["LIVE_TOKEN"]), player: player)
        var ready = false, transcript = "", stoppedWhy: LiveTalkStop?
        live.onReady = { ready = true }
        live.onTranscript = { transcript += ($0 + " ") }
        live.onStopped = { stoppedWhy = $0 }
        live.onLog = { print("  log:", $0) }

        let screen = drawnScreen()
        let frames = Thread {
            while live.isRunning || !mic.started {
                if let screen { live.queueFrame(screen) }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        do { try live.start() } catch { fail("livecheck could not start: \(error)") }
        frames.start()
        let end = Date().addingTimeInterval(mic.leadSeconds + question.seconds + tail)
        while Date() < end, stoppedWhy == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let speechEnd = mic.questionEndedAt
        live.stop(.user)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let voice = player.seconds
        let first = player.firstAt.flatMap { f in speechEnd.map { f - $0 } }
        print("ready: \(ready)  stopped: \(stoppedWhy.map { "\($0)" } ?? "no")")
        print(String(format: "voice: %.2f s, first voice %@ after the question ended", voice,
                     first.map { String(format: "%.2f s", $0) } ?? "never"))
        print(String(format: "largest gap between voice pieces: %.2f s", player.maxGap))
        print("said: \(transcript.trimmingCharacters(in: .whitespaces).prefix(300))")
        let saw = transcript.lowercased().contains(expect)
        let ok = ready && voice >= 0.5 && saw
        print("LIVECHECK: \(ok ? "PASS" : "FAIL")\(saw ? "" : " (did not mention \"\(expect)\")")")
        exit(ok ? 0 : 1)
    }

    struct PCM { var samples: [Int16]; var seconds: Double { Double(samples.count) / Double(LiveTalkURL.sampleRate) } }

    /// A 16-bit PCM WAV as mono samples at the microphone's rate (linear resampling when needed).
    static func readWAV(_ path: String) -> PCM? {
        guard let d = FileManager.default.contents(atPath: path), d.count > 44,
              String(data: d[0..<4], encoding: .ascii) == "RIFF" else { return nil }
        func u16(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var o = 12, rate = 0, channels = 0, bits = 0
        var data: Range<Int>?
        while o + 8 <= d.count {
            let id = String(data: d[o..<o + 4], encoding: .ascii), size = u32(o + 4)
            if id == "fmt " { channels = u16(o + 10); rate = u32(o + 12); bits = u16(o + 22) }
            if id == "data" { data = (o + 8)..<min(d.count, o + 8 + size) }
            o += 8 + size + (size & 1)
        }
        guard let data, bits == 16, channels > 0, rate > 0 else { return nil }
        let frames = data.count / (2 * channels)
        var mono = [Double](repeating: 0, count: frames)
        for i in 0..<frames {
            var sum = 0
            for c in 0..<channels { sum += Int(Int16(truncatingIfNeeded: u16(data.lowerBound + (i * channels + c) * 2))) }
            mono[i] = Double(sum) / Double(channels)
        }
        let target = LiveTalkURL.sampleRate
        let n = Int(Double(frames) * Double(target) / Double(rate))
        let out = (0..<n).map { j -> Int16 in
            let x = Double(j) * Double(rate) / Double(target)
            let i = min(frames - 1, Int(x)), k = min(frames - 1, i + 1), f = x - Double(i)
            return Int16(max(-32768, min(32767, mono[i] * (1 - f) + mono[k] * f)))
        }
        return PCM(samples: out)
    }

    /// A plain "browser page" with large text: what the model must describe.
    static func drawnScreen() -> Data? {
        let w = 1440, h = 900
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.93, green: 0.93, blue: 0.93, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 120, y: 40, width: 1200, height: 780))
        func text(_ s: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat, _ color: CGColor) {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                                                  NSAttributedString.Key(kCTForegroundColorAttributeName as String): color])
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }
        text("Weather in Paris", 72, 200, 620, CGColor(red: 0.08, green: 0.24, blue: 0.63, alpha: 1))
        text("Sunny, 24 °C", 72, 200, 480, CGColor(red: 0.78, green: 0.47, blue: 0, alpha: 1))
        return ctx.makeImage().flatMap { FrameStack.jpeg($0, quality: 0.8) }
    }
}

/// The question, then silence, in real time, as 40 ms chunks: a microphone that speaks a file.
final class FileMic: MicrophoneStreaming, @unchecked Sendable {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    let question: LiveCheck.PCM
    /// Silence first: the session opens while it plays, so no word of the question is lost.
    let leadSeconds = 2.0
    private let lock = NSLock()
    private var _started = false, _stop = false, _ended: Double?
    var started: Bool { lock.withLock { _started } }
    var questionEndedAt: Double? { lock.withLock { _ended } }

    init(question: LiveCheck.PCM) { self.question = question }

    func start() throws {
        lock.withLock { _started = true }
        let chunk = LiveTalkURL.sampleRate / 25
        let lead = [Int16](repeating: 0, count: Int(leadSeconds * Double(LiveTalkURL.sampleRate)))
        let all = lead + question.samples + [Int16](repeating: 0, count: 60 * LiveTalkURL.sampleRate)
        let questionEnd = lead.count + question.samples.count
        Thread { [weak self] in
            let t0 = ProcessInfo.processInfo.systemUptime
            var i = 0, n = 0
            while i < all.count {
                guard let self, !self.lock.withLock({ self._stop }) else { return }
                let wait = t0 + Double(n) * 0.04 - ProcessInfo.processInfo.systemUptime
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                let j = min(all.count, i + chunk)
                self.onChunk?(PCMChunker.littleEndian(Array(all[i..<j])))
                if i < questionEnd && j >= questionEnd { self.lock.withLock { self._ended = ProcessInfo.processInfo.systemUptime } }
                i = j
                n += 1
            }
        }.start()
    }

    func stop() { lock.withLock { _stop = true } }
}

/// The speaker: counts what would play and when the first sound arrived.
final class RecordingPlayer: LiveVoicePlaying, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    private var rate = 24_000
    private var _first: Double?
    private var last: Double?
    private var _maxGap = 0.0
    var maxGap: Double { lock.withLock { _maxGap } }
    var seconds: Double { lock.withLock { Double(bytes / 2) / Double(rate) } }
    var firstAt: Double? { lock.withLock { _first } }
    var echoCancelsVoice: Bool { true }
    func playVoice(_ pcm: Data, rate: Int) {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if _first == nil { _first = now }
            if let last { _maxGap = max(_maxGap, now - last) }
            last = now
            bytes += pcm.count
            self.rate = rate
        }
    }
    func flushVoice() {}
}
