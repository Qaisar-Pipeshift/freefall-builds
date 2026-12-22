import AudioToolbox
import AVFoundation
import Combine
import Foundation

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let converter: AVAudioConverter

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        // A discrete microphone layout has no speaker positions for a mono
        // downmix. Core Audio may return full buffers of zeros in that case.
        // Take the first input channel, leaving standard layouts unchanged.
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
    }
}

/// RMS level in 0...1 (dBFS -50...0 mapped linearly), drives the listening rings.
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func level(_ s: [Int16]) -> Double {
        let r = rms(s)
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Request access without opening an audio stream.
@MainActor
public final class MicrophonePermission: ObservableObject {
    @Published public private(set) var status: AVAuthorizationStatus
    @Published public private(set) var requesting = false
    private let readStatus: () -> AVAuthorizationStatus
    private let request: () async -> Bool

    public convenience init() {
        self.init(readStatus: { MicStreamer.permission },
                  request: { await AVCaptureDevice.requestAccess(for: .audio) })
    }

    init(readStatus: @escaping () -> AVAuthorizationStatus, request: @escaping () async -> Bool) {
        self.readStatus = readStatus
        self.request = request
        status = readStatus()
    }

    public func refresh() {
        let current = readStatus()
        if current != status { status = current }
    }

    public func resolve(openSettings: () -> Void) async {
        guard !requesting else { return }
        refresh()
        guard status == .notDetermined else {
            openSettings()
            return
        }
        requesting = true
        defer { requesting = false }
        _ = await request()
        refresh()
    }
}

/// The microphone stream `AppState` drives. `MicStreamer` is the real one;
/// tests substitute a fake that records calls and feeds synthetic PCM.
public protocol MicrophoneStreaming: AnyObject {
    var onChunk: ((Data) -> Void)? { get set }
    var onLevel: ((Double) -> Void)? { get set }
    var deviceID: UInt32? { get set }
    func start() throws
    func stop()
}

/// Microphone -> 24 kHz mono PCM16 chunks. Starting it opens the mic (and may
/// prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer: MicrophoneStreaming {
    /// Replaced once when the live talk voice kept it from starting (see start()).
    var engine = AVAudioEngine()
    var converter: PCMConverter?
    var chunker = PCMChunker()
    public var onChunk: ((Data) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public private(set) var running = false
    /// Core Audio device to open; nil = the system default input.
    public var deviceID: UInt32?
    /// Echo cancellation on the input node (live talk, where the speaker plays
    /// while the microphone stays open). Off for push to talk.
    let voiceProcessing: Bool

    public init(voiceProcessing: Bool = false) { self.voiceProcessing = voiceProcessing }

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    public func start() throws {
        guard !running else { return }
        echoVia = nil
        voiceProblem = nil
        if voiceProcessing {
            var problems: [String] = []
            for attempt in Self.echoAttempts(chosen: deviceID, defaultInput: AudioDevices.defaultInput()) {
                do {
                    try startEngine(voice: true, echo: attempt)
                    echoCancelsVoice = voiceFormat != nil && engine.inputNode.isVoiceProcessingEnabled
                    if echoCancelsVoice { echoVia = ([attempt.rawValue] + problems.map { "after " + $0 }).joined(separator: ", ") }
                    break
                } catch {
                    let ns = error as NSError
                    problems.append("\(attempt.rawValue): \(ns.domain) \(ns.code)")
                    freshEngine()
                }
            }
            if !echoCancelsVoice {
                if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop(); freshEngine() }
                voiceProblem = (problems.isEmpty ? "voice processing not available" : problems.joined(separator: "; "))
                    + "; " + AudioDevices.summary(chosenInput: deviceID)
                // The voice player on the microphone's engine kept it from
                // starting (live talk: "Microphone unavailable", 2026-12-20).
                // Start the microphone exactly as before; the server's voice
                // then plays on an engine of its own.
                try startEngine(voice: false)
            }
        } else {
            try startEngine(voice: false)
        }
        voiceLock.withLock { running = true }
    }

    /// Ways to turn echo cancelling on, tried in order until the Mac takes one. 2026-12-22, an M1 MacBook Pro with
    /// a chosen microphone: the engine would not start (-10875, kAudioUnitErr_FailedInitialization) and the voice
    /// could not be talked over. Voice processing runs an I/O unit of its own: a device set on the plain unit
    /// before it, or a tap forcing the hardware's format on its output, can each keep it from initialising.
    enum EchoAttempt: String, CaseIterable, Sendable {
        /// As before: the chosen device, then voice processing; the tap in the hardware's format.
        case asBefore = "chosen mic first"
        /// Voice processing first, then the chosen device; the tap in voice processing's own format.
        case processingFirst = "voice processing first"
        /// Nothing set by hand: the Mac's own default devices (only when the chosen mic is the default one).
        case defaults = "default devices"
    }

    static func echoAttempts(chosen: UInt32?, defaultInput: UInt32?) -> [EchoAttempt] {
        guard let chosen else { return [.asBefore, .processingFirst] }  // nothing chosen: nothing set by hand anyway
        return chosen == defaultInput ? EchoAttempt.allCases : [.asBefore, .processingFirst]
    }

    /// A failed attempt's engine is never reused: its voice player is detached (a node belongs to one engine only).
    private func freshEngine() {
        voiceLock.withLock {  // flushVoice and voiceQueued read these under it
            if voiceFormat != nil { engine.detach(voicePlayer) }
            engine = AVAudioEngine()
            voiceFormat = nil
        }
        echoCancelsVoice = false
    }

    private func startEngine(voice: Bool, echo: EchoAttempt? = nil) throws {
        let input = engine.inputNode
        func setDevice() {
            // A device that vanished since Settings listed it: keep the default.
            if var id = deviceID, let unit = input.audioUnit {
                _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                         &id, UInt32(MemoryLayout<UInt32>.size))
            }
        }
        if echo == nil || echo == .asBefore { setDevice() }
        // Before the formats are read: voice processing changes them.
        if let echo {
            try input.setVoiceProcessingEnabled(true)  // a refusal is this attempt's failure, named in the log
            if echo == .processingFirst { setDevice() }
            // Voice processing turns other audio down: keep that to the least.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let own = input.outputFormat(forBus: 0)
        let fmt = echo != nil && echo != .asBefore && own.sampleRate > 0 && own.channelCount > 0
            ? own : Self.tapFormat(hardware: input.inputFormat(forBus: 0), node: own)
        converter = PCMConverter(from: fmt)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf) }
        // Live talk: the server's voice plays through this same engine, so the
        // echo canceller knows it and removes it from the microphone.
        if voice { attachVoice(rate: Self.voiceRateDefault) }
        do {
            try engine.start()
        } catch {
            // Left in place, this tap makes the next start install a second
            // one on bus 0, and AVAudioEngine raises an uncaught exception.
            input.removeTap(onBus: 0)
            throw error
        }
    }

    // MARK: Server voice (live talk)

    static let voiceRateDefault = 24_000
    /// Live talk: the server's voice plays through this engine, where echo cancelling hears it.
    public private(set) var echoCancelsVoice = false
    public private(set) var voiceProblem: String?
    /// How echo cancelling came on (which attempt, after which refusals), for the live talk log.
    public private(set) var echoVia: String?
    // Voice jitter buffer (see playVoice): pending under voiceLock, queued time under countLock.
    private var pendingVoice = Data()
    private var pendingRate = voiceRateDefault
    private var startedReply = false
    private var voiceGeneration = 0
    private let countLock = NSLock()
    private var queuedSeconds = 0.0
    private let voicePlayer = AVAudioPlayerNode()
    private var voiceFormat: AVAudioFormat?
    private let voiceLock = NSLock()

    /// The voice's own engine (no microphone), only when the microphone's engine could not carry it.
    private var outEngine: AVAudioEngine?
    private let outPlayer = AVAudioPlayerNode()
    private var outFormat: AVAudioFormat?
    private var outFailedAt: TimeInterval?

    /// Under voiceLock. The separate player, started on first use; nil when it cannot start.
    private func separatePlayer(rate: Int) -> AVAudioFormat? {
        if let f = outFormat, Int(f.sampleRate) == rate, outEngine?.isRunning == true { return f }
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false) else { return nil }
        // A start that failed is not retried on every voice chunk (20-50 a second, under the lock).
        if let failed = outFailedAt, ProcessInfo.processInfo.systemUptime - failed < 5 { return nil }
        let e = outEngine ?? AVAudioEngine()
        if outEngine == nil { e.attach(outPlayer) } else { e.disconnectNodeOutput(outPlayer) }
        e.connect(outPlayer, to: e.mainMixerNode, format: f)
        outEngine = e
        outFormat = f
        if !e.isRunning {
            do { try e.start() } catch {
                outFailedAt = ProcessInfo.processInfo.systemUptime
                let ns = error as NSError
                voiceProblem = "voice engine \(ns.domain) \(ns.code): \(error.localizedDescription)"  // shown, never silent
                return nil
            }
        }
        outFailedAt = nil
        return f
    }

    /// Called with voiceLock free: before the engine starts, or under the lock by playVoice.
    private func attachVoice(rate: Int) {
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false) else { return }
        if voiceFormat == nil { engine.attach(voicePlayer) } else { engine.disconnectNodeOutput(voicePlayer) }
        engine.connect(voicePlayer, to: engine.mainMixerNode, format: f)
        voiceFormat = f
    }

    /// The format the microphone tap is installed with: the input hardware's
    /// own (public #1207). After a switch to the saved device, the node's
    /// output format can still carry the output device's rate (44.1 kHz with
    /// the input at 48 kHz), and installTap then raises "format mismatch" and
    /// the mic never starts. `PCMConverter` resamples either way. The node's
    /// format stays the fallback when the hardware reports none.
    static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    public func stop() {
        guard running else { return }
        voiceLock.withLock {
            running = false
            if voiceFormat != nil { voicePlayer.stop() }
            if let e = outEngine {
                outPlayer.stop()
                e.stop()
            }
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        if converter == nil { converter = PCMConverter(from: buf.format) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }
}

extension MicStreamer: LiveVoicePlaying {
    /// The voice arrives in pieces as the model makes it; playing each piece the moment it lands turned every
    /// network or generation hiccup into a gap (user, 2026-12-21: "lags and breaks in middle"). A reply starts
    /// once `startBuffer` is queued, and after running dry it waits for `refillBuffer` again; a short last piece
    /// plays after `tailWait` even when nothing follows.
    static let startBuffer = 0.25
    static let refillBuffer = 0.15
    static let tailWait = 0.3

    public func playVoice(_ pcm: Data, rate: Int) {
        voiceLock.withLock {
            guard running, voiceProcessing else { return }  // push to talk, or stopped
            pendingVoice.append(pcm)
            pendingRate = rate
            let queued = countLock.withLock { queuedSeconds }
            let need = queued > 0.02 ? 0 : (startedReply ? Self.refillBuffer : Self.startBuffer)
            if Double(pendingVoice.count / 2) / Double(rate) >= need {
                scheduleVoice()
            } else {
                let generation = voiceGeneration
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.tailWait) { [weak self] in
                    guard let self else { return }
                    self.voiceLock.withLock {
                        if self.running, self.voiceGeneration == generation, !self.pendingVoice.isEmpty { self.scheduleVoice() }
                    }
                }
            }
        }
    }

    /// Under voiceLock: queue everything pending on the voice's player.
    private func scheduleVoice() {
        let rate = pendingRate
        let player: AVAudioPlayerNode
        let format: AVAudioFormat
        if let current = voiceFormat {
            if Int(current.sampleRate) != rate { attachVoice(rate: rate) }
            guard let f = voiceFormat else { return }
            (player, format) = (voicePlayer, f)
        } else {
            guard let f = separatePlayer(rate: rate) else {
                pendingVoice = Data()  // no player to hear it on: dropped, never left waiting (it read as speaking)
                return
            }
            (player, format) = (outPlayer, f)
        }
        guard let buf = Self.floatBuffer(pendingVoice, format: format) else { return }
        pendingVoice = Data()
        startedReply = true
        let seconds = Double(buf.frameLength) / format.sampleRate
        countLock.withLock { queuedSeconds += seconds }
        // The completion runs on an audio thread, maybe inside stop(): it takes only countLock, never voiceLock.
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.countLock.withLock { self.queuedSeconds = max(0, self.queuedSeconds - seconds) }
        }
        if !player.isPlaying { player.play() }
    }

    /// Voice scheduled or waiting to be (any thread).
    public var voiceQueued: Bool {
        voiceLock.withLock {
            // A stopped engine plays nothing, whatever is still counted as queued on it.
            let playing = voiceFormat != nil ? engine.isRunning : (outEngine?.isRunning ?? false)
            // Over 10 ms: adding and taking away buffer lengths leaves a rounding crumb (3e-17 s) that never
            // plays, and "> 0" read it as speaking forever, so live talk never listened again (2026-12-21).
            return !pendingVoice.isEmpty || (playing && countLock.withLock { queuedSeconds > 0.01 })
        }
    }

    public func flushVoice() {
        voiceLock.withLock {
            pendingVoice = Data()
            startedReply = false
            voiceGeneration &+= 1
            // stop() drops every scheduled buffer
            if voiceFormat != nil { voicePlayer.stop() }
            if outEngine != nil { outPlayer.stop() }
            countLock.withLock { queuedSeconds = 0 }
        }
    }

    /// Little-endian 16-bit PCM to one float buffer; nil when empty.
    static func floatBuffer(_ pcm: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let dst = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        pcm.withUnsafeBytes { raw in
            for i in 0..<n { dst[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        return buf
    }
}

/// Watches whether PCM is still arriving while capture is active. Pure and
/// clock-injected so tests can drive stalls and recoveries without waiting.
/// Any PCM counts, including silence: only missing callbacks are a stall.
public struct MicrophoneAudioWatch: Equatable, Sendable {
    public static let defaultTimeout: TimeInterval = 2.0
    public let timeout: TimeInterval
    private var startedAt: TimeInterval?
    private var lastPCM: TimeInterval?
    private var warned = false

    public init(timeout: TimeInterval = Self.defaultTimeout) { self.timeout = timeout }

    public var isActive: Bool { startedAt != nil }

    public mutating func start(now: TimeInterval) {
        startedAt = now
        lastPCM = nil
        warned = false
    }

    public mutating func stop() {
        startedAt = nil
        lastPCM = nil
        warned = false
    }

    /// A PCM callback arrived. Returns true when this ends a stall that was
    /// already warned about, so the caller can clear the warning once.
    @discardableResult
    public mutating func pcm(now: TimeInterval) -> Bool {
        guard startedAt != nil else { return false }
        lastPCM = now
        let recovered = warned
        warned = false
        return recovered
    }

    /// While a warned stall goes on: seconds since the last PCM (or since
    /// capture started). nil when there is no warned stall.
    public func stalledFor(now: TimeInterval) -> TimeInterval? {
        guard let start = startedAt, warned else { return nil }
        return now - (lastPCM ?? start)
    }

    /// True once per stall, when no PCM arrived for `timeout` seconds since
    /// capture started or the last callback.
    public mutating func check(now: TimeInterval) -> Bool {
        guard let start = startedAt, !warned else { return false }
        guard now - (lastPCM ?? start) >= timeout else { return false }
        warned = true
        return true
    }
}


/// Live talk with Freefall's own brain: its streamed voice plays on the microphone's engine, where echo cancelling
/// hears it and takes it out of what the microphone sends, so the user can talk over it on the Mac's speakers.
extension MicStreamer: PCMSink {
    public func play(_ pcm: Data) { playVoice(pcm, rate: Self.voiceRateDefault) }
    public func flush() { flushVoice() }
    public var isPlaying: Bool { voiceQueued }
}
