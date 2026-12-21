import AVFoundation
import Foundation

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. The optional cloud voice uses the OpenAI key the app already
/// keeps for the brain, streams PCM and starts playing on the first chunk.
/// It is off by default and falls back to the on-device voice without a key.
/// The custom voice is the same engine on the user's own OpenAI-compatible
/// speech server (Settings > Custom), with that server's key and no other.
/// `stop()` silences either engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
    /// Its voice is playing now (live talk: a user speaking over it stops it).
    var isSpeaking: Bool { get }
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case openai  // cloud, optional
        case custom  // the user's own server (Settings > Custom)
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: an OpenAI voice name. Custom:
    /// any voice the server knows.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5
    /// Custom: the server's speech route and its model.
    public var endpoint: URL?
    public var model: String?

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, rate: Double = 0.5,
                endpoint: URL? = nil, model: String? = nil) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
        self.endpoint = endpoint
        self.model = model
    }

    /// The rate slider as a factor: 0 = half speed, 0.5 = normal, 1 = double.
    public static func factor(rate: Double) -> Double { pow(2, (min(1, max(0, rate)) - 0.5) * 2) }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. The cloud
    /// voice needs an OpenAI key; without one the on-device voice speaks.
    /// `openAIKey` gives the key of the picked engine: the caller never hands
    /// the OpenAI key to a custom server (AppState.speechKey).
    /// `sink`: where a streamed voice plays (live talk: the microphone's echo-cancelled engine); nil: its own player.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?, sink: PCMSink? = nil) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        if s.engine == .openai, let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
            if let sink { return OpenAISpeech(key: key, voice: voice, rate: s.rate, sink: sink, fallback: local) }
            return OpenAISpeech(key: key, voice: voice, rate: s.rate, fallback: local)
        }
        if s.engine == .custom, let url = s.endpoint, let model = s.model, !model.isEmpty {
            // The speed is applied here, while playing: some servers refuse
            // `speed` on a streamed reply, and the voice would fall silent.
            return OpenAISpeech(key: openAIKey(), voice: s.voice ?? "alloy", rate: s.rate, endpoint: url, model: model,
                                sendsSpeed: false, sink: sink ?? VoicePlayer(rate: SpeechSettings.factor(rate: s.rate)),
                                fallback: local)
        }
        return local
    }
}

// MARK: - On-device

public extension SpeechEngine {
    var isSpeaking: Bool { false }
}

/// The voice the running session speaks with, readable from any thread: live talk checks it for every
/// microphone chunk and stops it when the user talks over it. Set by ClientSession whenever its speaker
/// changes (a settings change or a new session swaps the engine).
public final class ActiveVoice: @unchecked Sendable {
    public static let shared = ActiveVoice()
    private let lock = NSLock()
    private weak var engine: SpeechEngine?
    public func set(_ e: SpeechEngine?) { lock.withLock { engine = e } }
    public var isSpeaking: Bool { lock.withLock { engine }?.isSpeaking ?? false }
    /// The voice streams into `sink` (live talk: the echo-cancelled microphone engine hears it there).
    public func plays(through sink: PCMSink) -> Bool {
        guard let streamed = lock.withLock({ engine }) as? OpenAISpeech else { return false }
        return streamed.sink === sink
    }
    /// Silence it now; the engine is stopped on the main thread, where it is used.
    public func stop() {
        guard let e = lock.withLock({ engine }) else { return }
        if Thread.isMainThread { e.stop() } else { DispatchQueue.main.async { e.stop() } }
    }
}

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth = AVSpeechSynthesizer()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() { synth.stopSpeaking(at: .immediate) }
    public var isSpeaking: Bool { synth.isSpeaking }

    /// Installed voices for the Settings picker: (identifier, "Name (language)").
    public static var voices: [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
    /// Audio still to be heard (any thread).
    var isPlaying: Bool { get }
}

public extension PCMSink {
    var isPlaying: Bool { false }
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name: String
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String?
    let url: URL
    let modelName: String
    let sendsSpeed: Bool
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var lastPlay = -10.0
    /// Speaking: lines still being fetched, audio still queued in the player, the on-device fallback talking,
    /// or audio handed over a moment ago and not scheduled yet.
    public var isSpeaking: Bool {
        let fetching = lock.withLock { worker != nil || ProcessInfo.processInfo.systemUptime - lastPlay < 0.3 }
        return fetching || sink.isPlaying || (fallback?.isSpeaking ?? false)
    }

    public init(key: String?, voice: String = "alloy", rate: Double = 0.5, endpoint: URL = OpenAISpeech.endpoint,
                model: String = OpenAISpeech.model, sendsSpeed: Bool = true, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        let k = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.key = k.isEmpty ? nil : k
        self.url = endpoint
        self.modelName = model
        self.sendsSpeed = sendsSpeed
        self.name = endpoint == OpenAISpeech.endpoint ? "openai" : "custom"
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = SpeechSettings.factor(rate: rate)
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": modelName, "input": text, "voice": voice, "response_format": "pcm"]
        if sendsSpeed { body["speed"] = (speed * 100).rounded() / 100 }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lastPlay = -10  // silenced: not speaking, even within the moment after the last chunk
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    /// Plays one chunk unless stop() came first. Under the lock stop() takes,
    /// so no chunk can land in the player after its flush.
    func play(_ pcm: Data, _ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation else { return false }
        sink.play(pcm)
        lastPlay = ProcessInfo.processInfo.systemUptime
        return true
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        guard play(Data(pending.prefix(Self.chunkBytes)), gen) else { return }
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 {
                    guard play(Data(pending.prefix(even)), gen) else { return }
                    played = true
                }
            } catch {
                guard current(gen) else { return }
                onError?("\(name == "custom" ? "custom" : "cloud") voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: NoRedirects.shared)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
