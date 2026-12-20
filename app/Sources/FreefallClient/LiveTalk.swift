import Foundation

/// Live talk (beta): the user's own server runs a full-duplex voice model that
/// listens all the time and says when a job was asked for. Off by default;
/// nothing here runs, and this feature never opens the microphone, until the
/// user starts it. The text of a job always comes from the app's own
/// speech-to-text of what the user said, never from the model's job title.

// MARK: - Events

/// One JSON message from the server.
public enum LiveTalkEvent: Equatable, Sendable {
    case ready
    case speak(text: String, unit: Int)
    case handoff(job: String, unit: Int)
    case turnEnd(unit: Int)
    case lag(droppedSeconds: Double)
    /// The server speaks with its own voice: from now on its binary frames are
    /// mono 16-bit PCM at `rate`, played as they arrive (no text to speech).
    case voice(rate: Int)
    /// The user cut in: drop the server's voice not yet played.
    case clear

    public static func parse(_ data: Data) -> LiveTalkEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        let unit = (object["unit"] as? NSNumber)?.intValue ?? 0
        switch type {
        case "ready":
            return .ready
        case "speak":
            guard let text = object["text"] as? String else { return nil }
            return .speak(text: text, unit: unit)
        case "handoff":
            return .handoff(job: (object["job"] as? String) ?? "", unit: unit)
        case "turn_end":
            return .turnEnd(unit: unit)
        case "lag":
            guard let s = (object["dropped_s"] as? NSNumber)?.doubleValue else { return nil }
            return .lag(droppedSeconds: s)
        case "voice":
            let rate = (object["rate"] as? NSNumber)?.intValue ?? 24_000
            guard (8_000...48_000).contains(rate) else { return nil }
            return .voice(rate: rate)
        case "clear":
            return .clear
        default:
            return nil
        }
    }

    public static func parse(_ text: String) -> LiveTalkEvent? { parse(Data(text.utf8)) }
}

/// Why a live talk session ended.
public enum LiveTalkStop: Equatable, Sendable {
    case user, off, idle, busy, badToken, unreachable, closed

    /// The short reason shown to the user; nil when the user asked for it.
    public var message: String? {
        switch self {
        case .user, .off: return nil
        case .idle: return "Live talk stopped: nothing was said for 10 minutes"
        case .busy: return "Live talk server is busy with another session"
        case .badToken: return "Live talk token was refused"
        case .unreachable: return "Live talk server is unreachable"
        case .closed: return "Live talk connection closed"
        }
    }

    /// What the pill says (40 characters at most).
    public var shortMessage: String? {
        switch self {
        case .user, .off: return nil
        case .idle: return "Live talk stopped: idle"
        case .busy: return "Live talk: server busy"
        case .badToken: return "Live talk: token refused"
        case .unreachable: return "Live talk: unreachable"
        case .closed: return "Live talk: connection closed"
        }
    }

    /// WebSocket close code (or HTTP status of a refused upgrade) to a reason.
    static func forClose(code: Int, httpStatus: Int?) -> LiveTalkStop {
        if code == 4409 { return .busy }
        if code == 4401 || httpStatus == 401 || httpStatus == 403 { return .badToken }
        if httpStatus == 409 || httpStatus == 503 { return .busy }
        return .closed
    }
}

// MARK: - URL

public enum LiveTalkURL {
    public static let sampleRate = 24_000

    /// The server address as typed (`wss://host/`): ws or wss with a host, no
    /// user name, password, query or fragment. nil otherwise.
    public static func validate(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, var c = URLComponents(string: t),
              let scheme = c.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        c.scheme = scheme
        return c.url
    }

    /// `<url>/live?rate=24000`.
    public static func endpoint(_ base: URL) -> URL? {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        c.path = path + "/live"
        c.queryItems = [URLQueryItem(name: "rate", value: String(sampleRate))]
        return c.url
    }
}

// MARK: - Rolling PCM buffer

/// The last `capacity` samples of the microphone: a ring, so memory is fixed.
/// Positions are absolute sample counts since the start (`total`).
public struct PCMRing: Sendable {
    public let capacity: Int
    private var storage: [Int16]
    /// Samples ever appended; the next sample's absolute index.
    public private(set) var total = 0

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = [Int16](repeating: 0, count: max(1, capacity))
    }

    public mutating func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        // Only the newest `capacity` samples can survive; skip the rest.
        let skipped = max(0, samples.count - capacity)
        var index = (total + skipped) % capacity
        for s in samples[skipped...] {
            storage[index] = s
            index += 1
            if index == capacity { index = 0 }
        }
        total += samples.count
    }

    public mutating func append(pcm: Data) { append(Self.samples(from: pcm)) }

    /// The samples from absolute index `mark` to now, at most `maxCount` (the
    /// newest ones) and never more than the ring still holds.
    public func samples(since mark: Int, maxCount: Int? = nil) -> [Int16] {
        let limit = min(maxCount ?? capacity, capacity)
        var from = max(mark, total - capacity, total - max(0, limit), 0)
        from = min(from, total)
        guard from < total else { return [] }
        var out: [Int16] = []
        out.reserveCapacity(total - from)
        for i in from..<total { out.append(storage[i % capacity]) }
        return out
    }

    /// Little-endian PCM16 bytes to samples.
    public static func samples(from pcm: Data) -> [Int16] {
        let n = pcm.count / 2
        guard n > 0 else { return [] }
        return pcm.withUnsafeBytes { raw in
            (0..<n).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }
}

// MARK: - Socket seam

public enum LiveTalkMessage: Sendable {
    case data(Data)
    case text(String)
}

/// The WebSocket `LiveTalk` drives. The real one wraps URLSessionWebSocketTask;
/// tests substitute a fake: no network.
public protocol LiveTalkSocket: AnyObject, Sendable {
    func resume()
    func send(binary: Data)
    /// `completion` runs once the message was handed over (or failed).
    func send(text: String, completion: (@Sendable () -> Void)?)
    func receive() async throws -> LiveTalkMessage
    func close(code: URLSessionWebSocketTask.CloseCode)
    /// After the connection ended: the close code and the HTTP status of a refused upgrade.
    var closeCode: Int { get }
    var httpStatus: Int? { get }
}

public final class URLSessionLiveSocket: LiveTalkSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let session: URLSession

    public init(url: URL, token: String?) {
        var request = URLRequest(url: url)
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: request)
    }

    public func resume() { task.resume() }
    /// Audio not yet handed to the network. A stalled link must not queue
    /// minutes of microphone audio: past ~5 s, newer chunks are dropped (the
    /// server drops late audio too, to stay live).
    private let sendLock = NSLock()
    private var inFlight = 0
    static let maxInFlight = 125  // 40 ms chunks: 5 s

    public func send(binary: Data) {
        let ok = sendLock.withLock { () -> Bool in
            guard inFlight < Self.maxInFlight else { return false }
            inFlight += 1
            return true
        }
        guard ok else { return }
        task.send(.data(binary)) { [weak self] _ in
            guard let self else { return }
            self.sendLock.withLock { self.inFlight -= 1 }
        }
    }
    public func send(text: String, completion: (@Sendable () -> Void)?) {
        task.send(.string(text)) { _ in completion?() }
    }

    public func receive() async throws -> LiveTalkMessage {
        switch try await task.receive() {
        case .data(let d): return .data(d)
        case .string(let s): return .text(s)
        @unknown default: return .text("")
        }
    }

    public func close(code: URLSessionWebSocketTask.CloseCode) {
        task.cancel(with: code, reason: nil)
        session.finishTasksAndInvalidate()
    }

    public var closeCode: Int { task.closeCode.rawValue }
    public var httpStatus: Int? { (task.response as? HTTPURLResponse)?.statusCode }
}

// MARK: - Server voice

/// Plays the server's own voice. The live talk microphone implements it on its
/// own audio engine, so echo cancellation hears what is played and the voice
/// does not come back in through the microphone. Called off the main thread.
public protocol LiveVoicePlaying: AnyObject {
    /// Queue mono little-endian 16-bit PCM at `rate` behind what is playing.
    func playVoice(_ pcm: Data, rate: Int)
    /// Drop everything queued or playing (the user cut in).
    func flushVoice()
    /// The voice plays where the microphone's echo cancelling hears it (false: on a separate engine).
    var echoCancelsVoice: Bool { get }
    /// Why the voice could not play through echo cancelling (the system's error), if it could not.
    var voiceProblem: String? { get }
}

public extension LiveVoicePlaying {
    var voiceProblem: String? { nil }
}

// MARK: - LiveTalk

/// One live talk session: the microphone streams to the server, the server's
/// events come back. Callbacks run on the main queue.
public final class LiveTalk: @unchecked Sendable {
    public static let windowSeconds = 20
    public static let idleTimeout: TimeInterval = 10 * 60

    /// The user asked for a job: the text from the app's own speech-to-text
    /// (the server's job title when that gave nothing).
    public var onRequest: ((String) -> Void)?
    /// When set, a job is delivered as the user's own audio (16-bit PCM at
    /// `LiveTalkURL.sampleRate`) plus the server's title, and `transcribe` is
    /// not used: the app sends the clip through the push-to-talk path, so the
    /// same speech-to-text the user chose writes the request.
    public var onClip: ((Data, String) -> Void)?
    public var onReady: (() -> Void)?
    /// The server said it speaks with its own voice (once per session): the app
    /// keeps its own voice quiet so the two do not talk over each other.
    public var onVoice: (() -> Void)?
    /// Called once, when the session ended, with why.
    public var onStopped: ((LiveTalkStop) -> Void)?

    private let mic: MicrophoneStreaming
    private let player: LiveVoicePlaying?
    private let socket: LiveTalkSocket
    private let transcribe: @Sendable (Data) async -> String?
    private let speak: (String) -> Void
    private let now: () -> TimeInterval
    private let idleTimeout: TimeInterval

    private let lock = NSLock()
    private var ring = PCMRing(capacity: LiveTalkURL.sampleRate * LiveTalk.windowSeconds)
    private var mark = 0
    private var started = false
    private var stopped = false
    private var ready = false
    /// Set by the server's `voice` event: binary frames are then its voice.
    private var voiceRate: Int?
    private var said = ""
    private var lastActivity: TimeInterval
    private var tasks: [Task<Void, Never>] = []

    public init(mic: MicrophoneStreaming, socket: LiveTalkSocket,
                transcribe: @escaping @Sendable (Data) async -> String?,
                speak: @escaping (String) -> Void,
                player: LiveVoicePlaying? = nil,
                idleTimeout: TimeInterval = LiveTalk.idleTimeout,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.mic = mic
        self.player = player
        self.socket = socket
        self.transcribe = transcribe
        self.speak = speak
        self.idleTimeout = idleTimeout
        self.now = now
        lastActivity = now()
    }

    public var isRunning: Bool { lock.withLock { started && !stopped } }

    /// Opens the socket and the microphone. Throws when the microphone cannot start.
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
        do {
            try mic.start()
        } catch {
            stop(.user)  // the caller reports the microphone problem itself
            throw error
        }
        let receiver = Task { [weak self] in _ = await self?.receiveLoop() }
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
                self?.checkIdle()
            }
        }
        let lateStop = lock.withLock { () -> Bool in
            if !stopped { tasks = [receiver, watcher] }
            return stopped
        }
        if lateStop { receiver.cancel(); watcher.cancel() }  // stopped while starting
    }

    /// Idempotent: the first call ends the session, later ones do nothing.
    public func stop(_ reason: LiveTalkStop = .user) {
        let pending = lock.withLock { () -> [Task<Void, Never>]? in
            guard !stopped else { return nil }
            stopped = true
            let t = tasks
            tasks = []
            return t
        }
        guard let pending else { return }
        for t in pending { t.cancel() }
        player?.flushVoice()
        mic.onChunk = nil
        mic.stop()  // removes the microphone tap
        let socket = self.socket
        // Say goodbye first, then close: cancelling at once can drop the message.
        socket.send(text: #"{"type":"bye"}"#) { socket.close(code: .goingAway) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { socket.close(code: .goingAway) }
        DispatchQueue.main.async { [weak self] in self?.onStopped?(reason) }
    }

    /// Tell the server how a task ended (one line). `card`: the task ended on a
    /// written answer (a question), not on something done on the Mac.
    public func sendResult(ok: Bool, text: String, card: Bool = false) {
        guard isRunning else { return }
        socket.send(text: Self.resultMessage(ok: ok, text: text, card: card), completion: nil)
    }

    public static func resultMessage(ok: Bool, text: String, card: Bool = false) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: Any] = ["type": "result", "ok": ok, "text": String(line.prefix(300))]
        if card { body["card"] = true }
        guard let d = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return #"{"type":"result","ok":false,"text":""}"# }
        return s
    }

    // MARK: Internals

    /// Microphone audio arrives on the audio thread.
    func heard(_ chunk: Data) {
        let send = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            ring.append(pcm: chunk)
            return ready
        }
        if send { socket.send(binary: chunk) }
    }

    func checkIdle() {
        let idle = lock.withLock { now() - lastActivity >= idleTimeout }
        if idle { stop(.idle) }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                switch try await socket.receive() {
                case .text(let s): if let e = LiveTalkEvent.parse(s) { handle(e) }
                case .data(let d): received(d)
                }
            } catch {
                if Task.isCancelled { return }
                let code = socket.closeCode
                let status = socket.httpStatus
                // Never connected (no close code, no HTTP answer): not reachable.
                stop(code <= 0 && status == nil ? .unreachable : LiveTalkStop.forClose(code: code, httpStatus: status))
                return
            }
        }
    }

    /// A binary frame: the server's voice once it said `voice`, else a JSON event
    /// (servers without a voice of their own send their events that way too).
    func received(_ data: Data) {
        let rate = lock.withLock { () -> Int? in
            guard !stopped, let r = voiceRate else { return nil }
            lastActivity = now()
            return r
        }
        if let rate {
            player?.playVoice(data, rate: rate)
        } else if let e = LiveTalkEvent.parse(data) {
            handle(e)
        }
    }

    func handle(_ event: LiveTalkEvent) {
        switch event {
        case .ready:
            lock.withLock { ready = true }
            DispatchQueue.main.async { [weak self] in self?.onReady?() }
        case .voice(let rate):
            // Without a player the frames would be dropped: keep the app's own voice then.
            guard player != nil else { return }
            let first = lock.withLock { () -> Bool in
                defer { voiceRate = rate }
                return voiceRate == nil
            }
            if first { DispatchQueue.main.async { [weak self] in self?.onVoice?() } }
        case .clear:
            player?.flushVoice()
        case .speak(let text, _):
            lock.withLock {
                lastActivity = now()
                said += (said.isEmpty ? "" : " ") + text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case .handoff(let job, _):
            let pcm = lock.withLock { () -> Data in
                lastActivity = now()
                let s = ring.samples(since: mark, maxCount: LiveTalkURL.sampleRate * Self.windowSeconds)
                mark = ring.total
                return PCMChunker.littleEndian(s)
            }
            let title = job.trimmingCharacters(in: .whitespacesAndNewlines)
            if onClip != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.onClip?(pcm, title)
                }
                return
            }
            let transcribe = self.transcribe
            Task {
                let heard = pcm.isEmpty ? nil : await transcribe(pcm)
                let text = (heard ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = job.trimmingCharacters(in: .whitespacesAndNewlines)
                let chosen = text.isEmpty ? title : text
                guard !chosen.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.onRequest?(chosen)
                }
            }
        case .turnEnd:
            let sentence = lock.withLock { () -> String in
                mark = ring.total
                defer { said = "" }
                return said
            }
            if !sentence.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.speak(sentence)
                }
            }
        case .lag:
            break
        }
    }
}
