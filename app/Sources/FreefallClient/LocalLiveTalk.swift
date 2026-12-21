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
    private let now: () -> TimeInterval
    private let idleTimeout: TimeInterval
    private let work = DispatchQueue(label: "freefall.local-live-talk")

    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var ring = PCMRing(capacity: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
    private var mark = 0
    private var gate = SpeechGate()
    private var lastStatus = ""
    private var lastActivity: TimeInterval
    private var watcher: Task<Void, Never>?

    public init(mic: MicrophoneStreaming, voiceSpeaking: @escaping () -> Bool, stopVoice: @escaping () -> Void,
                idleTimeout: TimeInterval = LiveTalk.idleTimeout,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.mic = mic
        self.voiceSpeaking = voiceSpeaking
        self.stopVoice = stopVoice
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

    func process(_ chunk: Data) {
        let speaking = voiceSpeaking()
        let (event, clip) = lock.withLock { () -> (SpeechGate.Event?, Data?) in
            guard !stopped else { return (nil, nil) }
            ring.append(pcm: chunk)
            let event = gate.feed(level: SpeechGate.level(chunk), seconds: Double(chunk.count / 2) / Double(LiveTalkURL.sampleRate),
                                  voicePlaying: speaking)
            switch event {
            case .started:
                mark = max(0, ring.total - Int(Self.preroll * Double(LiveTalkURL.sampleRate)))
                lastActivity = now()
                return (event, nil)
            case .stopped:
                // The sentence ended: hand it over now (one brain decides what it was).
                let s = ring.samples(since: mark, maxCount: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
                mark = ring.total
                return (event, PCMChunker.littleEndian(s))
            case nil:
                return (nil, nil)
            }
        }
        if event == .started && speaking {
            stopVoice()  // the user talks over Freefall's voice: it stops at once
            onLog?("live talk: cut in")
        }
        if let clip, !clip.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.onClip?(clip, "")
            }
        }
    }

    func tick(busy: Bool = false) {
        let t = now()
        let speaking = voiceSpeaking()
        let (status, idle) = lock.withLock { () -> (String?, Bool) in
            let doing = gate.speaking ? "hearing you" : speaking ? "speaking" : "listening"
            var line: String?
            if doing != lastStatus { lastStatus = doing; line = doing }
            if speaking || busy { lastActivity = t }
            return (line, t - lastActivity >= idleTimeout)
        }
        if let status { DispatchQueue.main.async { [weak self] in self?.onStatus?(status) } }
        if idle { stop(.idle) }
    }
}
