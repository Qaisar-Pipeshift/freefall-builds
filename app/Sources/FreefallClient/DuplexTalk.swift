import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - The session the app drives

/// What the app needs from a live talk session, whichever server it talks to:
/// `LiveTalk` (a Live talk relay such as the Gander server) or `DuplexTalk`
/// (a full-duplex omni model served by vLLM-Omni, spoken to directly).
public protocol LiveTalkSession: AnyObject {
    var onReady: (() -> Void)? { get set }
    var onVoice: (() -> Void)? { get set }
    /// A request as text (a relay without the app's speech-to-text); duplex sessions send audio (`onClip`).
    var onRequest: ((String) -> Void)? { get set }
    var onClip: ((Data, String) -> Void)? { get set }
    var onStopped: ((LiveTalkStop) -> Void)? { get set }
    var isRunning: Bool { get }
    func start() throws
    func stop(_ reason: LiveTalkStop)
    func sendResult(ok: Bool, text: String, card: Bool)
    /// A frame of the live screen capture (JPEG). Sessions without vision ignore it.
    func queueFrame(_ jpeg: Data)
}

extension LiveTalk: LiveTalkSession {
    public func queueFrame(_ jpeg: Data) {}  // the relay protocol has no video
}

// MARK: - Address

public extension LiveTalkURL {
    /// An address ending in vLLM-Omni's realtime path (`wss://host/v1/realtime`
    /// or `/v1/duplex`) is a duplex model spoken to directly; anything else is a
    /// Live talk relay (`<address>/live`).
    static func isDuplex(_ base: URL) -> Bool {
        var path = base.path
        while path.hasSuffix("/") { path.removeLast() }
        return path.hasSuffix("/v1/realtime") || path.hasSuffix("/v1/duplex")
    }

    /// `<address>?duplex=1&autostart=0`: one full-duplex session that starts on `session.update`.
    static func duplexEndpoint(_ base: URL) -> URL? {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        while c.path.hasSuffix("/") && c.path.count > 1 { c.path.removeLast() }
        c.queryItems = [URLQueryItem(name: "duplex", value: "1"), URLQueryItem(name: "autostart", value: "0")]
        return c.url
    }
}

// MARK: - Live screen as the model's video track

/// Frames for a duplex omni model's video track: one base frame per model unit
/// plus, when the screen changed inside the unit, one composite of the frames
/// captured during it. This is MiniCPM-o's own stacking (vLLM-Omni
/// `vllm_omni/clients/video_stacking.py`, ported): 4 frames tile 2x2; 2 and 3
/// take the arrangement closest to square; cells keep each frame's aspect
/// ratio on white, with a 6 px black band in the inner seams.
public enum FrameStack {
    static let line = 6

    /// Rows and columns, as the official `_grid_shape`.
    static func grid(_ sizes: [CGSize], cellW: Int, cellH: Int) -> (rows: Int, cols: Int) {
        let n = sizes.count
        if n == 4 { return (2, 2) }
        if n == 1 { return (1, 1) }
        guard n == 2 || n == 3 else { return (1, n) }
        func squareness(_ rows: Int, _ cols: Int) -> Double {
            let w = Double(cols * cellW + (cols - 1) * line), h = Double(rows * cellH + (rows - 1) * line)
            return abs(w / max(1, h) - 1)
        }
        let row = squareness(1, n), column = squareness(n, 1)
        if n == 2 && row == column {
            let aspect = sizes.map { $0.width / max(1, $0.height) }.reduce(0, +) / Double(n)
            return aspect >= 1 ? (1, 2) : (2, 1)
        }
        return row <= column ? (1, n) : (n, 1)
    }

    /// The composite of `images` (at least one).
    public static func composite(_ images: [CGImage]) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let cellW = images.map(\.width).max()!, cellH = images.map(\.height).max()!
        let (rows, cols) = grid(images.map { CGSize(width: $0.width, height: $0.height) }, cellW: cellW, cellH: cellH)
        let w = cols * cellW + (cols - 1) * line, h = rows * cellH + (rows - 1) * line
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))  // the separator bands
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        for (i, img) in images.prefix(rows * cols).enumerated() {
            let (r, c) = (i / cols, i % cols)
            // CoreGraphics' origin is bottom-left: row 0 is the top row.
            let cell = CGRect(x: c * (cellW + line), y: h - (r + 1) * cellH - r * (cellH > 0 ? line : 0), width: cellW, height: cellH)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(cell)
            let s = min(Double(cellW) / Double(img.width), Double(cellH) / Double(img.height))
            let fw = (Double(img.width) * s).rounded(), fh = (Double(img.height) * s).rounded()
            ctx.draw(img, in: CGRect(x: cell.minX + ((Double(cellW) - fw) / 2).rounded(.down),
                                     y: cell.minY + ((Double(cellH) - fh) / 2).rounded(.down), width: fw, height: fh))
        }
        return ctx.makeImage()
    }

    /// A JPEG frame decoded and scaled so its longer edge is at most `maxEdge`.
    public static func decode(_ jpeg: Data, maxEdge: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    public static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

// MARK: - Speech on the (echo-cancelled) microphone

/// When the user starts and stops speaking, from the level of the microphone
/// after echo cancellation. The threshold follows the room's own noise floor
/// (no fixed level), and while the model's voice plays the bar is higher, so
/// what is left of its echo does not count as the user.
public struct SpeechGate: Sendable {
    public enum Event: Equatable, Sendable { case started, stopped }

    /// Above the room's floor by this much (dB) starts speech; while the voice plays, `duringVoice` more.
    public var startOver: Double = 12
    public var duringVoice: Double = 8
    /// While the voice plays, speech must also beat the loudest of the voice's echo, as the microphone heard it
    /// over the last `echoWindow` seconds, by this much (dB). The newest `startAfter` of audio is left out, so
    /// the user's own first syllables never raise the bar against them.
    public var overEcho: Double = 10
    public var echoWindow: Double = 1.5
    /// The first moments of each reply: its echo is being measured, so nothing cuts in yet.
    public var voiceWarmup: Double = 0.3
    /// Below floor + this (dB) for `endAfter` seconds ends speech.
    public var stayOver: Double = 6
    public var startAfter: Double = 0.12
    public var endAfter: Double = 0.6
    public private(set) var floor: Double = -60
    public private(set) var speaking = false
    private var loudFor = 0.0
    private var quietFor = 0.0
    private var primed = false
    private var clock = 0.0
    private var voiceFor = 0.0
    private var heard: [(t: Double, db: Double)] = []  // levels while the voice played, newest last

    public init() {}

    /// The loudest echo heard long enough ago to be the voice, not a user who just started (dB; nil: none yet).
    public var echo: Double? {
        heard.filter { clock - $0.t >= startAfter + 0.04 }.map(\.db).max()
    }

    /// One chunk of 16-bit PCM: its level, length in seconds, whether the model's voice is playing.
    public mutating func feed(level db: Double, seconds: Double, voicePlaying: Bool) -> Event? {
        clock += seconds
        if !primed {
            floor = min(max(db, -90), -20)  // the room's own level from the first chunk, not an assumed one
            primed = true
        } else if !speaking && !voicePlaying {
            // The floor falls quickly and rises slowly, so it settles on the room, not on a voice.
            floor += (db - floor) * (db < floor ? 0.3 : 0.05)
            floor = min(max(floor, -90), -20)
        }
        var bar = floor + startOver
        if voicePlaying {
            voiceFor += seconds
            if !speaking && loudFor == 0 { heard.append((clock, db)) }
            heard.removeAll { clock - $0.t > echoWindow }
            bar = voiceFor < voiceWarmup ? .infinity : max(floor + startOver + duringVoice, (echo ?? -120) + overEcho)
        } else {
            voiceFor = 0
            heard.removeAll()
        }
        if !speaking {
            loudFor = db > bar ? loudFor + seconds : 0
            if loudFor + 1e-9 >= startAfter {
                speaking = true
                quietFor = 0
                return .started
            }
        } else {
            quietFor = db < floor + stayOver ? quietFor + seconds : 0
            if quietFor + 1e-9 >= endAfter {
                speaking = false
                loudFor = 0
                return .stopped
            }
        }
        return nil
    }

    /// dBFS of little-endian 16-bit PCM (-120 for silence).
    public static func level(_ pcm: Data) -> Double {
        let n = pcm.count / 2
        guard n > 0 else { return -120 }
        var sum = 0.0
        pcm.withUnsafeBytes { raw in
            for i in 0..<n {
                let s = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                sum += s * s
            }
        }
        let rms = (sum / Double(n)).squareRoot()
        return rms > 0 ? max(-120, 20 * log10(rms)) : -120
    }
}

// MARK: - DuplexTalk

/// Live talk straight to a full-duplex omni model served by vLLM-Omni
/// (`/v1/realtime?duplex=1`), such as Sage-Interaction: no relay. One
/// component owns the whole conversation:
///
/// - the echo-cancelled microphone goes up; while the model's voice plays
///   it hears silence, unless the user really speaks over it (SpeechGate,
///   measured against the voice's own echo), and then it is cut off
///   (`barge_in`) and its late audio dropped;
/// - the live screen rides the audio as the model's own video track (one
///   base frame per 1 s unit plus the official stacked composite);
/// - each finished user turn goes, as the user's own audio, to Freefall's
///   planner, which acts only on computer requests (live talk mode);
/// - the model's own `delegate` calls are answered with the planner's result
///   (or closed after `callTimeout`), so it never waits forever.
public final class DuplexTalk: LiveTalkSession, @unchecked Sendable {
    /// The model hears 16-bit PCM at the microphone's rate.
    static let micRate = LiveTalkURL.sampleRate
    /// Frames are scaled to twice the model's 448 px vision slice before they are sent.
    public static let frameEdge = 896
    /// Official MiniCPM-o stacking: one base frame plus a composite of up to 3 sub-frames per unit.
    public static let stackFrames = 4
    /// A turn the model did not answer is still handed to the planner this long after the user stopped.
    public static let quietHandoff: TimeInterval = 1.5
    /// The voice still counts as playing this long after its last sample (output latency, room tail).
    public static let voiceHold: TimeInterval = 0.3
    /// A clip starts this long before the user's first detected sound (the detector needs a moment).
    public static let preroll: TimeInterval = 0.3
    /// The model's `delegate` call is closed this long after it was made when no task answered it.
    public static let callTimeout: TimeInterval = 30
    /// A frame older than this is not sent again: the capture stopped (Private mode, hidden app, a quiet session).
    public static let frameMaxAge: TimeInterval = 3
    /// Messages handed to the socket and not yet sent. Past `maxSendsForFrames` the screen waits (it is the bulk of
    /// the upload); the voice never does, until `maxSends` (a dead link: 60 s of audio) so memory stays bounded.
    /// Dropping audio at 5 s left the model hearing fragments of the user on a slow uplink (2026-12-21).
    static let maxSendsForFrames = 6
    static let maxSends = 1500

    public var onReady: (() -> Void)?
    public var onVoice: (() -> Void)?
    public var onRequest: ((String) -> Void)?  // unused: every turn goes as audio (onClip)
    public var onClip: ((Data, String) -> Void)?
    public var onStopped: ((LiveTalkStop) -> Void)?
    /// Diagnostics for the app's log (when, never what).
    public var onLog: ((String) -> Void)?
    /// A short live status for the popover, about once a second ("speaking · screen ✓").
    public var onStatus: ((String) -> Void)?
    /// What the model said in one answer, once that answer ends (its transcript).
    public var onTranscript: ((String) -> Void)?

    private let mic: MicrophoneStreaming
    private let player: LiveVoicePlaying?
    private let socket: LiveTalkSocket
    private let now: () -> TimeInterval
    private let idleTimeout: TimeInterval
    /// Sending and frame work, in order and off the audio thread.
    private let work = DispatchQueue(label: "freefall.duplex-talk")

    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var ready = false
    private var ring = PCMRing(capacity: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
    private var mark = 0
    private var samplesSent = 0
    private var voiceRate = 24_000
    private var voiceUntil: TimeInterval = 0
    private var gate = SpeechGate()
    private var turnOpen = false
    private var speechEndedAt: TimeInterval?
    private var answeredAfterSpeech = false
    /// The model answered while the user was still speaking: hand the turn over when they stop.
    private var handoffWhenQuiet = false
    private var calls: [(id: String, at: TimeInterval)] = []
    /// The response now speaking, and responses cut off (their late audio is dropped).
    private var speaking: String?
    private var cut: [String] = []
    private var dropUntilNextResponse = false
    private var lastFrame: (image: CGImage, jpeg: String)?
    private var lastFrameAt: TimeInterval = -1000
    private var unitFrames: [CGImage] = []
    private var decoding = false
    private var inFlight = 0
    private var stats = (audio: 0, dropped: 0, frames: 0, frameBytes: 0, maxInFlight: 0, since: 0.0)
    private var said: [(id: String, text: String)] = []  // transcripts of answers in progress (newest last, bounded)
    private var lastStatus = ""
    private var statusAt: TimeInterval = -1000
    private var lastActivity: TimeInterval
    private var tasks: [Task<Void, Never>] = []

    public init(mic: MicrophoneStreaming, socket: LiveTalkSocket, player: LiveVoicePlaying?,
                idleTimeout: TimeInterval = LiveTalk.idleTimeout,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.mic = mic
        self.player = player
        self.socket = socket
        self.idleTimeout = idleTimeout
        self.now = now
        lastActivity = now()
    }

    public var isRunning: Bool { lock.withLock { started && !stopped } }

    /// The session the model starts with: its own system prompt and voice, the
    /// microphone's rate, and its `delegate` tool (the only one it has).
    public static func sessionUpdate() -> String {
        let session: [String: Any] = [
            "modalities": ["audio", "text"],
            "input_audio_format": "pcm16", "output_audio_format": "pcm16", "sample_rate_hz": micRate,
            "turn_detection": NSNull(),  // the model decides when to speak; vLLM-Omni's server VAD stops it answering
            "playback_commit_policy": "commit_all_on_done",
            "extra_body": ["auto_response": true, "realtime_tools": [["type": "function", "name": "delegate"]]],
        ]
        return json(["type": "session.update", "session": session])
    }

    public func start() throws {
        let go = lock.withLock { () -> Bool in
            guard !started, !stopped else { return false }
            started = true
            lastActivity = now()
            return true
        }
        guard go else { return }
        mic.onChunk = { [weak self] chunk in self?.heard(chunk) }
        socket.resume()
        socket.send(text: Self.sessionUpdate(), completion: nil)
        do {
            try mic.start()
        } catch {
            lock.withLock { stopped = true }  // the caller reports the microphone itself: no onStopped
            mic.onChunk = nil
            socket.close(code: .goingAway)
            throw error
        }
        let receiver = Task { [weak self] in _ = await self?.receiveLoop() }
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                self?.tick()
            }
        }
        let late = lock.withLock { () -> Bool in
            if !stopped { tasks = [receiver, watcher] }
            return stopped
        }
        if late { receiver.cancel(); watcher.cancel() }
    }

    public func stop(_ reason: LiveTalkStop = .user) {
        let pending = lock.withLock { () -> [Task<Void, Never>]? in
            guard !stopped else { return nil }
            stopped = true
            defer { tasks = [] }
            return tasks
        }
        guard let pending else { return }
        for t in pending { t.cancel() }
        player?.flushVoice()
        mic.onChunk = nil
        mic.stop()
        socket.close(code: .goingAway)
        DispatchQueue.main.async { [weak self] in self?.onStopped?(reason) }
    }

    /// A live talk task ended. The model waits for an answer only to its own
    /// `delegate` calls (oldest first); it then says the result.
    public func sendResult(ok: Bool, text: String, card: Bool = false) {
        let call = lock.withLock { () -> String? in
            guard started, !stopped, !calls.isEmpty else { return nil }
            return calls.removeFirst().id
        }
        guard let call else { return }
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let out = ok ? (line.isEmpty ? "Done." : String(line.prefix(300))) : "Failed: " + String(line.prefix(290))
        answer(call, out)
    }

    public func queueFrame(_ jpeg: Data) {
        // One frame in work at a time: a newer one replaces a frame that would wait (audio comes first).
        let take = lock.withLock { () -> Bool in
            guard started, !stopped, !decoding else { return false }
            decoding = true
            return true
        }
        guard take else { return }
        work.async { [weak self] in
            guard let self else { return }
            let img = FrameStack.decode(jpeg, maxEdge: Self.frameEdge)
            let small = img.flatMap { FrameStack.jpeg($0, quality: 0.6) }
            self.lock.withLock {
                self.decoding = false
                guard let img, let small else { return }
                self.lastFrameAt = self.now()
                self.lastFrame = (img, small.base64EncodedString())
                self.unitFrames.append(img)
                if self.unitFrames.count > Self.stackFrames * 2 { self.unitFrames.removeFirst(self.unitFrames.count - Self.stackFrames * 2) }
            }
        }
    }

    /// Tests: wait until queued microphone and frame work is done.
    func drain() { work.sync {} }

    // MARK: Internals

    /// Microphone audio arrives on the audio thread; everything else happens on `work`.
    func heard(_ chunk: Data) {
        work.async { [weak self] in self?.process(chunk) }
    }

    private struct Step {
        var audio: String?
        var base: String?
        var subs: [CGImage]
        var event: SpeechGate.Event?
        var voice: Bool
        var handoff: Bool
    }

    func process(_ chunk: Data) {
        let t = now()
        let step = lock.withLock { () -> Step? in
            guard !stopped, ready else { return nil }
            ring.append(pcm: chunk)
            let n = chunk.count / 2
            let voice = t < voiceUntil + Self.voiceHold
            let event = gate.feed(level: SpeechGate.level(chunk), seconds: Double(n) / Double(Self.micRate), voicePlaying: voice)
            let before = samplesSent
            samplesSent += n
            var base: String?
            var subs: [CGImage] = []
            if samplesSent / Self.micRate > before / Self.micRate, let last = lastFrame,
               t - lastFrameAt < Self.frameMaxAge, inFlight < Self.maxSendsForFrames {
                // This append closes a 1 s unit: the screen rides it, as the model's video track.
                base = last.jpeg
                subs = Array(unitFrames.dropLast().suffix(Self.stackFrames - 1))
            }
            if samplesSent / Self.micRate > before / Self.micRate { unitFrames.removeAll() }
            var handoff = false
            switch event {
            case .started:
                if !turnOpen {
                    // A new turn: its clip starts just before the user's first sound, not at the last turn.
                    mark = max(mark, ring.total - Int(Self.preroll * Double(Self.micRate)))
                }
                turnOpen = true
                speechEndedAt = nil
                answeredAfterSpeech = false
                lastActivity = t
            case .stopped:
                speechEndedAt = t
                if handoffWhenQuiet {
                    handoffWhenQuiet = false
                    handoff = true
                }
            case nil:
                break
            }
            // While its voice plays the model hears silence, unless the user really speaks over it: what is left
            // of the echo (or all of it, where the voice plays outside echo cancelling) must never reach it.
            let up = voice && !gate.speaking ? Data(count: chunk.count) : chunk
            let audio: String? = inFlight < Self.maxSends ? up.base64EncodedString() : nil
            if audio == nil { stats.dropped += 1 } else { stats.audio += 1 }
            stats.maxInFlight = max(stats.maxInFlight, inFlight)
            return Step(audio: audio, base: base, subs: subs, event: event, voice: voice, handoff: handoff)
        }
        guard let step else { return }
        if let audio = step.audio {
            var append: [String: Any] = ["type": "input_audio_buffer.append", "audio": audio]
            if let base = step.base {
                var frames = [base]
                if !step.subs.isEmpty, let comp = FrameStack.composite(step.subs), let data = FrameStack.jpeg(comp, quality: 0.6) {
                    frames.append(data.base64EncodedString())
                }
                append["video_frames"] = frames
                let bytes = frames.reduce(0) { $0 + $1.utf8.count }
                lock.withLock { stats.frames += 1; stats.frameBytes += bytes }
            }
            send(append)
        }
        if step.event == .started && step.voice {
            // The user speaks over the model: it stops at once (the protocol's barge-in for clients with a VAD),
            // and the audio it already sent for that answer is dropped when it arrives.
            lock.withLock {
                voiceUntil = 0
                if let id = speaking { cut.append(id); if cut.count > 32 { cut.removeFirst() } } else { dropUntilNextResponse = true }
                speaking = nil
            }
            player?.flushVoice()
            send(["type": "barge_in"])
            onLog?("live talk: cut in")
        }
        if step.handoff { handoff(job: "") }
    }

    /// Four times a second: an unanswered turn still reaches the planner, an old delegate call is closed,
    /// the popover's status line is refreshed, and a long silence ends the session.
    func tick() {
        let t = now()
        let report = lock.withLock { () -> String? in
            guard ready, t - stats.since >= 10 else { return nil }
            defer { stats = (0, 0, 0, 0, inFlight, t) }
            guard stats.since > 0 else { return nil }
            let kb = stats.frames > 0 ? stats.frameBytes / stats.frames / 1024 : 0
            return "live talk: 10 s: audio sent \(stats.audio), dropped \(stats.dropped); frames \(stats.frames) (~\(kb) KB); most waiting to send \(stats.maxInFlight)"
        }
        if let report { onLog?(report) }
        let (quiet, expired, idle, status) = lock.withLock { () -> (Bool, [String], Bool, String?) in
            let q = turnOpen && !gate.speaking && !answeredAfterSpeech
                && (speechEndedAt.map { t - $0 >= Self.quietHandoff } ?? false)
            let old = calls.filter { t - $0.at >= Self.callTimeout }.map(\.id)
            calls.removeAll { t - $0.at >= Self.callTimeout }
            var line: String?
            if ready && t - statusAt >= 1 {
                statusAt = t
                let doing = t < voiceUntil ? "speaking" : gate.speaking ? "hearing you" : "listening"
                let screen = t - lastFrameAt < Self.frameMaxAge ? "screen ✓" : "no screen"
                let echoNote = (player?.echoCancelsVoice ?? true) ? "" : " · headphones advised"
                let slow = inFlight >= Self.maxSendsForFrames ? " · slow link" : ""
                if let problem = player?.voiceProblem, problem.hasPrefix("voice engine") {
                    // The voice cannot play at all: say so in the popover instead of a silent model.
                    let s = "\(doing) · can't play the voice (\(problem.prefix(60)))"
                    if s != lastStatus { lastStatus = s; line = s }
                    return (q, old, t - lastActivity >= idleTimeout, line)
                }
                let s = "\(doing) · \(screen)\(slow)\(echoNote)"
                if s != lastStatus { lastStatus = s; line = s }
            }
            return (q, old, t - lastActivity >= idleTimeout, line)
        }
        if quiet { handoff(job: "") }
        for id in expired { answer(id, "No computer task was run for this.") }
        if let status { DispatchQueue.main.async { [weak self] in self?.onStatus?(status) } }
        if idle { stop(.idle) }
    }

    /// The user's turn, as their own audio, to the planner (the app's speech-to-text writes it).
    func handoff(job: String) {
        let pcm = lock.withLock { () -> Data? in
            guard turnOpen, !stopped else { return nil }
            turnOpen = false
            handoffWhenQuiet = false
            let s = ring.samples(since: mark, maxCount: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
            mark = ring.total
            return PCMChunker.littleEndian(s)
        }
        guard let pcm, !pcm.isEmpty else { return }
        let title = job.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.onClip?(pcm, title)
        }
    }

    /// The model took the turn (it answers or delegates): hand the user's words over now, or, when it answered
    /// while the user is still talking, as soon as they stop, with the rest of what they said.
    private func modelTookTheTurn(job: String) {
        let now = lock.withLock { () -> Bool in
            answeredAfterSpeech = true
            lastActivity = self.now()
            if gate.speaking {
                handoffWhenQuiet = true
                return false
            }
            return true
        }
        if now { handoff(job: job) }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                switch try await socket.receive() {
                case .text(let s): handle(Data(s.utf8))
                case .data(let d): handle(d)
                }
            } catch {
                if Task.isCancelled { return }
                let code = socket.closeCode, status = socket.httpStatus
                stop(code <= 0 && status == nil ? .unreachable : LiveTalkStop.forClose(code: code, httpStatus: status))
                return
            }
        }
    }

    static func responseID(_ e: [String: Any]) -> String? {
        (e["response_id"] as? String) ?? ((e["response"] as? [String: Any])?["id"] as? String)
    }

    /// One server event (OpenAI Realtime names, vLLM-Omni duplex extensions).
    func handle(_ data: Data) {
        guard let e = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let type = e["type"] as? String else { return }
        switch type {
        case "session.created", "session.updated":
            let session = e["session"] as? [String: Any]
            let output = (session?["audio"] as? [String: Any])?["output"] as? [String: Any]
            let rate = ((output?["format"] as? [String: Any])?["rate"] as? NSNumber)?.intValue
            let first = lock.withLock { () -> Bool in
                if let rate, (8_000...48_000).contains(rate) { voiceRate = rate }
                defer { ready = true }
                return !ready
            }
            if first {
                onLog?("live talk: session ready, voice " + ((player?.echoCancelsVoice ?? false) ? "echo-cancelled" : "outside echo cancelling")
                       + (player?.voiceProblem.map { " (\($0))" } ?? ""))
                DispatchQueue.main.async { [weak self] in
                    self?.onReady?()
                    if self?.player != nil { self?.onVoice?() }
                }
            }
        case "response.created":
            lock.withLock {
                speaking = Self.responseID(e)
                dropUntilNextResponse = false
            }
            modelTookTheTurn(job: "")
        case "response.output_audio.delta":
            guard let b64 = e["delta"] as? String, let pcm = Data(base64Encoded: b64), !pcm.isEmpty else { return }
            let id = Self.responseID(e)
            let (rate, play, first) = lock.withLock { () -> (Int, Bool, Bool) in
                if dropUntilNextResponse || (id != nil && cut.contains(id!)) { return (voiceRate, false, false) }
                let t = now()
                let started = t >= voiceUntil
                voiceUntil = max(voiceUntil, t) + Double(pcm.count / 2) / Double(voiceRate)
                lastActivity = t
                return (voiceRate, true, started)
            }
            guard play else { return }
            if first { onLog?("live talk: voice starts") }
            player?.playVoice(pcm, rate: rate)
        case "response.output_audio_transcript.delta":
            guard let delta = e["delta"] as? String, !delta.isEmpty else { return }
            let id = Self.responseID(e) ?? ""
            lock.withLock {
                if let i = said.firstIndex(where: { $0.id == id }) { said[i].text += delta } else { said.append((id, delta)) }
                if said.count > 8 { said.removeFirst(said.count - 8) }
            }
        case "response.function_call_arguments.done":
            guard let call = e["call_id"] as? String else { return }
            var query = ""
            if let args = (e["arguments"] as? String)?.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any] {
                query = (obj["query"] as? String) ?? ""
            }
            lock.withLock {
                calls.append((call, now()))
                if calls.count > 8 { calls.removeFirst(calls.count - 8) }
            }
            modelTookTheTurn(job: query)
        case "response.done":
            let doneID = Self.responseID(e) ?? ""
            let words = lock.withLock { () -> String? in
                guard let i = said.firstIndex(where: { $0.id == doneID }) else { return nil }
                return said.remove(at: i).text
            }
            if let words, !words.isEmpty { DispatchQueue.main.async { [weak self] in self?.onTranscript?(words) } }
            let status = (e["response"] as? [String: Any])?["status"] as? String
            if let status, status != "completed" {
                let id = Self.responseID(e)
                lock.withLock {
                    voiceUntil = 0
                    if let id { cut.append(id); if cut.count > 32 { cut.removeFirst() } } else { dropUntilNextResponse = true }
                    if speaking == id { speaking = nil }
                }
                player?.flushVoice()
            }
        case "error":
            let code = ((e["error"] as? [String: Any])?["code"] as? String) ?? "error"
            onLog?("live talk: model error \(code)")
        default:
            break
        }
    }

    private func answer(_ call: String, _ output: String) {
        send(["type": "conversation.item.create", "item": ["type": "function_call_output", "call_id": call, "output": output]])
    }

    private func send(_ object: [String: Any]) {
        lock.withLock { inFlight += 1 }
        socket.send(text: Self.json(object)) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.inFlight -= 1 }
        }
    }

    static func json(_ object: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
}
