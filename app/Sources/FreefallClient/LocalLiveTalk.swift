import Foundation

/// Live talk with Freefall's own brain: no voice model and no server of its own. One brain listens, talks and acts,
/// so what the user hears is always what was done (2026-12-21: a separate voice model said "not written" after the
/// planner had typed the line).
///
/// The echo-cancelled microphone feeds the app's speech detector (SpeechGate); each finished sentence goes, as the
/// user's own audio, to the planner in live talk conversation mode (it answers aloud with `say` lines the app speaks,
/// then acts); speaking over Freefall's voice stops it at once and the new words steer the running task.
public final class LocalLiveTalk: LiveTalkSession, @unchecked Sendable {
    /// A clip starts this long before the user's first detected sound (the detector needs a moment).
    public static let preroll: TimeInterval = 0.3

    public var onReady: (() -> Void)?
    public var onVoice: (() -> Void)?  // unused: Freefall's own voice speaks
    public var onRequest: ((String) -> Void)?  // unused: turns go as audio (onClip)
    public var onClip: ((Data, String) -> Void)?
    public var onStopped: ((LiveTalkStop) -> Void)?
    /// A short live status for the popover ("listening", "hearing you", "speaking").
    public var onStatus: ((String) -> Void)?
    public var onLog: ((String) -> Void)?
    /// A task is running (read on the main thread): live talk stays open through a long silent task.
    public var isBusy: (() -> Bool)?

    private let mic: MicrophoneStreaming
    private let voiceSpeaking: () -> Bool
    private let stopVoice: () -> Void
    /// The voice plays through headphones: the user may talk over it (AudioOutput.keepsVoiceFromMic).
    private let voiceStaysOutOfMic: () -> Bool
    private let now: () -> TimeInterval
    private let idleTimeout: TimeInterval
    private let work = DispatchQueue(label: "freefall.local-live-talk")

    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var ring = PCMRing(capacity: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
    private var mark = 0
    private var turns = TurnDetector()
    /// Freefall's voice was heard until then (its echo lingers a moment after the audio ends).
    private var voiceUntil = -Double.infinity
    /// Levels heard while the voice played through headphones (what leaks in), newest last.
    private var leak: [(t: Double, db: Double, audible: Bool)] = []
    /// The turn under way began over the voice (the user cut in), so the voice going on does not end it.
    private var turnCutIn = false
    private var lastStatus = ""
    /// Diagnostics for the log every `diagEvery` s: the room and the loudest sound heard, turns detected and sent.
    private var diag = (quietest: 0.0, loudest: -120.0, turns: 0, sent: 0, since: 0.0)
    static let diagEvery = 10.0
    private var lastActivity: TimeInterval
    private var watcher: Task<Void, Never>?

    public init(mic: MicrophoneStreaming, voiceSpeaking: @escaping () -> Bool, stopVoice: @escaping () -> Void,
                voiceStaysOutOfMic: @escaping () -> Bool = { false },
                idleTimeout: TimeInterval = LiveTalk.idleTimeout,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.mic = mic
        self.voiceSpeaking = voiceSpeaking
        self.stopVoice = stopVoice
        self.voiceStaysOutOfMic = voiceStaysOutOfMic
        self.idleTimeout = idleTimeout
        self.now = now
        lastActivity = now()
    }

    public var isRunning: Bool { lock.withLock { started && !stopped } }

    public func start() throws {
        let go = lock.withLock { () -> Bool in
            guard !started, !stopped else { return false }
            started = true
            lastActivity = now()
            return true
        }
        guard go else { return }
        mic.onChunk = { [weak self] chunk in self?.work.async { self?.process(chunk) } }
        do {
            try mic.start()
        } catch {
            lock.withLock { stopped = true }  // the caller reports the microphone itself
            mic.onChunk = nil
            throw error
        }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                let busy = await MainActor.run { self?.isBusy?() ?? false }
                self?.tick(busy: busy)
            }
        }
        lock.withLock { watcher = task }
        DispatchQueue.main.async { [weak self] in self?.onReady?() }
    }

    public func stop(_ reason: LiveTalkStop = .user) {
        let task = lock.withLock { () -> Task<Void, Never>?? in
            guard !stopped else { return nil }
            stopped = true
            defer { watcher = nil }
            return .some(watcher)
        }
        guard let task else { return }
        task?.cancel()
        mic.onChunk = nil
        mic.stop()
        DispatchQueue.main.async { [weak self] in self?.onStopped?(reason) }
    }

    public func sendResult(ok: Bool, text: String, card: Bool) {}  // the planner speaks its own results
    public func queueFrame(_ jpeg: Data) {}  // the planner has the screen itself

    /// Tests: wait until queued microphone work is done.
    func drain() { work.sync {} }

    /// Freefall's voice reaches the microphone while it talks and `voiceTail` after. Speech that beats what leaks
    /// in by `overLeak` dB is the user talking over it: the voice stops at once and the words are the next turn.
    /// Anything quieter is the voice itself (it once heard itself, cut its own reply off and sent the echo as "嗯。",
    /// 2026-12-21). Esc or the talk shortcut stop it too.
    static let voiceTail: TimeInterval = 0.5
    /// Headphones (or echo cancelling): what leaks in over this long sets the bar.
    static let leakWindow: TimeInterval = 1.5
    static let overLeak = 10.0
    /// Speakers without echo cancelling (2026-12-22: the user could not cut in on speakers at all): the voice
    /// reaches the microphone loud, so the bar is the loudest of it over `speakerLeakWindow` (the room and the
    /// volume stay from reply to reply), and nothing counts as the user until `speakerLearn` of it was heard. Close
    /// to the microphone the user beats it; the speakers' echo never does.
    static let speakerLeakWindow: TimeInterval = 30
    static let speakerLearn: TimeInterval = 1.5

    /// Longer than any spoken line: a voice that seems to play for this long without a break is stuck, not
    /// speaking, and live talk listens again (it heard no one while a voice sat queued, 2026-12-21).
    static let stuckVoice: TimeInterval = 30
    private var speakingSince: TimeInterval?
    /// The user's level and the voice's loudest leak when they last cut in (for the log).
    private var cutInLevels = (0.0, 0.0)

    func process(_ chunk: Data) {
        var speaking = voiceSpeaking()
        let overHeadphones = voiceStaysOutOfMic()
        let t = now()
        if speaking {
            let since = lock.withLock { () -> TimeInterval in
                if speakingSince == nil { speakingSince = t }
                return speakingSince ?? t
            }
            if t - since > Self.stuckVoice {
                if t - since - Double(chunk.count / 2) / Double(LiveTalkURL.sampleRate) <= Self.stuckVoice {
                    onLog?("live talk: the voice has seemed to play for \(Int(Self.stuckVoice)) s; listening again")
                }
                speaking = false
            }
        } else {
            lock.withLock { speakingSince = nil }
        }
        let level = SpeechGate.level(chunk), seconds = Double(chunk.count / 2) / Double(LiveTalkURL.sampleRate)
        var cutIn = false
        let (_, clip, log) = lock.withLock { () -> (TurnDetector.Event?, Data?, String?) in
            guard !stopped else { return (nil, nil, nil) }
            ring.append(pcm: chunk)
            if diag.since == 0 { diag.since = t; diag.quietest = level }
            diag.quietest = min(diag.quietest, level)
            diag.loudest = max(diag.loudest, level)
            var log: String?
            if t - diag.since >= Self.diagEvery {
                log = String(format: "live talk: %.0f s: room %.0f dB, loudest %.0f dB, speech level %.0f dB, turns %d, sent %d",
                             t - diag.since, turns.noiseDB, diag.loudest, turns.speechLevel, diag.turns, diag.sent)
                diag = (level, level, 0, 0, t)
            }
            if speaking { voiceUntil = t + Self.voiceTail }
            let voiceOn = speaking || t < voiceUntil
            if voiceOn && !overHeadphones && turns.active && !turnCutIn {
                // A turn under way when the voice began: from the speakers the voice would run on inside it.
                turns.reset()
                mark = ring.total
            }
            var bar: Double?
            if voiceOn && !turns.active {  // only to start a turn: once the user talks over it, the voice is stopped
                // Whatever leaks in (a loud headset, the speakers) sets the bar: speech must beat the loudest of it
                // by `overLeak` dB. The newest moments are left out, so the user's own first syllables never raise it.
                let window = overHeadphones ? Self.leakWindow : Self.speakerLeakWindow
                leak.removeAll { t - $0.t > window }
                let heard = leak.filter { t - $0.t >= turns.startSeconds + 0.04 }
                let loudest = heard.map(\.db).max()
                // Speakers: only time the voice was audible teaches the bar (a voice still loading is silence).
                let learned = overHeadphones || Double(heard.filter(\.audible).count) * seconds + 1e-9 >= Self.speakerLearn
                // Speakers: the leak is the voice while it plays, up to a little over its loudest once learned. The
                // user's own words (a try below the bar, a word in the tail) never raise the bar against them.
                if overHeadphones || (speaking && (!learned || level <= (loudest ?? level) + 3)) {
                    leak.append((t, level, level > turns.noiseDB + 6))
                }
                // Nothing measured yet (the voice just started): nothing counts as the user until it is.
                bar = learned ? loudest.map { $0 + Self.overLeak } ?? .infinity : .infinity
            } else if !voiceOn && overHeadphones {
                leak.removeAll()
            }
            let event = turns.feed(db: level, seconds: seconds, bar: bar, learnRoom: !voiceOn)
            if event == .started && voiceOn {
                cutIn = speaking  // in the tail the voice has ended: nothing to stop (a new reply may have begun)
                turnCutIn = true
                cutInLevels = (level, (bar ?? 0) - Self.overLeak)
            }
            switch event {
            case .started:
                // The clip starts a little before the first sound the detector was sure of.
                if voiceOn {
                    // Speakers: what was heard of the voice stays (same room, same volume); only the user's first
                    // syllables go.
                    if overHeadphones { leak.removeAll() } else { leak.removeAll { t - $0.t < turns.startSeconds + 0.1 } }
                }
                mark = max(0, ring.total - Int((turns.startSeconds + Self.preroll) * Double(LiveTalkURL.sampleRate)))
                lastActivity = t
                diag.turns += 1
                return (event, nil, log)
            case .ended(let sendable):
                // The sentence ended: hand it over now (one brain decides what it was). A click or a breath is not.
                let s = ring.samples(since: mark, maxCount: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
                mark = ring.total
                turnCutIn = false
                if sendable { diag.sent += 1 }
                return (event, sendable ? PCMChunker.littleEndian(s) : nil, log)
            case nil:
                return (nil, nil, log)
            }
        }
        if let log { onLog?(log) }
        if cutIn {
            stopVoice()  // the user talks over it: it stops at once, and their words are the next turn
            let (you, voice) = lock.withLock { cutInLevels }
            onLog?(String(format: "live talk: you talked over the voice (you %.0f dB, its loudest %.0f dB); it stopped", you, voice))
        }
        if let clip, !clip.isEmpty {
            onLog?(String(format: "live talk: heard you (%.1f s), sent", Double(clip.count / 2) / Double(LiveTalkURL.sampleRate)))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.onClip?(clip, "")
            }
        }
    }

    func tick(busy: Bool = false) {
        let t = now()
        // As process() sees it: a voice stuck past `stuckVoice` is not speaking.
        let speaking = voiceSpeaking() && lock.withLock { speakingSince.map { t - $0 <= Self.stuckVoice } ?? true }
        let cutInByVoice = speaking && voiceStaysOutOfMic()
        let (status, idle) = lock.withLock { () -> (String?, Bool) in
            let doing = cutInByVoice ? "speaking (talk to cut in)" : speaking ? "speaking (speak up to cut in, or Esc)"
                : turns.active ? "hearing you" : "listening"
            var line: String?
            if doing != lastStatus { lastStatus = doing; line = doing }
            if speaking || busy { lastActivity = t }
            return (line, t - lastActivity >= idleTimeout)
        }
        if let status { DispatchQueue.main.async { [weak self] in self?.onStatus?(status) } }
        if idle { stop(.idle) }
    }
}

/// Turn taking for live talk with Freefall's own brain: the brain's own energy detector (src/freefall/audio/vad.py,
/// its end of speech measured in docs/benchmarks.md), so the app and the brain agree on what speech is. Speech must
/// be loud enough on its own (`minDB`) and above the room (`marginDB`); the room is learned only from what is not
/// speech. A turn ends after `hangover` of quiet, on steady noise after speech, or at `maxUtterance`. A turn with
/// less than `minVoiced` of sound in it (a click, a cough, a breath) is not sent: those came back from
/// speech-to-text as "嗯。", one task every two seconds (2026-12-21).
public struct TurnDetector: Sendable {
    public enum Event: Equatable, Sendable { case started, ended(sendable: Bool) }

    public var marginDB = 12.0
    /// Lower than the brain's -45: a Bluetooth earphone microphone can be that quiet. A noise this loud still needs
    /// `minVoiced` of sound to be sent, and the brain drops turns that were only a sound ("嗯。").
    public var minDB = -50.0
    public var startSeconds = 0.15
    public var hangover = 0.6
    public var maxUtterance = 20.0
    public var minVoiced = 0.35
    public var noiseEscape = 0.75
    public var noiseEscapeDB = 10.0
    public var noiseSteadyDB = 6.0
    public private(set) var noiseDB = -60.0
    public private(set) var active = false
    /// The loudest sound of the last turn (dB), for the log.
    public private(set) var speechLevel = -120.0
    private var voicedRun = 0.0
    private var silent = 0.0
    private var voiced = 0.0
    private var length = 0.0
    private var peak = -120.0
    private var steady = 0.0
    private var steadyLo = 0.0
    private var steadyHi = 0.0

    public init() {}

    /// `bar`: a higher level speech must beat now (Freefall's voice leaking in); `learnRoom` false while it plays.
    public mutating func feed(db: Double, seconds: Double, bar: Double? = nil, learnRoom: Bool = true) -> Event? {
        let isVoiced = db > max(minDB, noiseDB + marginDB, bar ?? -.infinity)
        if !isVoiced && !active && learnRoom { noiseDB = 0.95 * noiseDB + 0.05 * db }
        if !active {
            voicedRun = isVoiced ? voicedRun + seconds : 0
            peak = isVoiced ? max(peak, db) : -120
            guard voicedRun + 1e-9 >= startSeconds else { return nil }
            active = true
            silent = 0
            steady = 0
            voiced = voicedRun
            length = voicedRun
            return .started
        }
        length += seconds
        if isVoiced {
            peak = max(peak, db)
            voiced += seconds
        }
        silent = isVoiced ? 0 : silent + seconds
        trackSteady(db, isVoiced, seconds)
        let escaped = noiseEscape > 0 && steady + 1e-9 >= noiseEscape
        if escaped { noiseDB = max(noiseDB, steadyHi) }  // that steady sound is the room now
        guard silent + 1e-9 >= hangover || escaped || length + 1e-9 >= maxUtterance else { return nil }
        let sendable = voiced + 1e-9 >= minVoiced
        speechLevel = peak
        reset()
        return .ended(sendable: sendable)
    }

    /// Drop the turn in progress (Freefall's own voice is playing); the room's level is kept.
    public mutating func reset() {
        active = false
        voicedRun = 0
        silent = 0
        voiced = 0
        length = 0
        peak = -120
        steady = 0
    }

    private mutating func trackSteady(_ db: Double, _ isVoiced: Bool, _ seconds: Double) {
        guard isVoiced else { return }
        if db > peak - noiseEscapeDB {
            steady = 0  // speech-loud: not noise
            return
        }
        let lo = min(steadyLo, db), hi = max(steadyHi, db)
        if steady > 0 && hi - lo <= noiseSteadyDB {
            steadyLo = lo
            steadyHi = hi
            steady += seconds
        } else {
            steadyLo = db
            steadyHi = db
            steady = seconds
        }
    }
}
