import Foundation

/// Settings > Custom, besides the model server's own address, key and model
/// (`CustomEndpoint`): how the model is asked, who checks risky actions, and
/// the user's own speech servers. One value, saved as one JSON record. The
/// brain the app starts gets it as environment variables, never as arguments
/// or files. Pure, so the mapping is tested.
public struct CustomSettings: Codable, Equatable, Sendable {
    /// How the model writes X Y. Auto: by model name (src/freefall/commands.py model_space).
    public enum Coordinates: String, Codable, CaseIterable, Sendable {
        case auto, norm1000, pixels

        public var title: String {
            switch self {
            case .auto: return "Automatic"
            case .norm1000: return "0-1000 grid"
            case .pixels: return "Pixels"
            }
        }
    }

    /// A speech server: an OpenAI-compatible base URL, its model, and the
    /// server (origin) its saved key belongs to. The key goes only there.
    public struct Service: Codable, Equatable, Sendable {
        public var on = false
        public var baseURL = ""
        public var model = ""
        public var keyOrigin: String?
        /// The server the user allowed http:// to.
        public var cleartextOrigin: String?

        public init(on: Bool = false, baseURL: String = "", model: String = "") {
            self.on = on
            self.baseURL = baseURL
            self.model = model
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? false
            baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
            keyOrigin = try c.decodeIfPresent(String.self, forKey: .keyOrigin)
            cleartextOrigin = try c.decodeIfPresent(String.self, forKey: .cleartextOrigin)
        }

        public var url: String { CustomSettings.serviceBase(baseURL) }
        public var origin: String? { CustomEndpoint.origin(url) }
        public var allowCleartext: Bool { cleartextOrigin != nil && cleartextOrigin == origin }

        /// Why it cannot be used yet, in plain words; nil when it can.
        public var problem: String? {
            if let why = CustomEndpoint.problem(baseURL: url, allowCleartext: allowCleartext) { return why }
            return model.trimmingCharacters(in: .whitespaces).isEmpty ? "Enter the model's name as your server knows it." : nil
        }
        public var ready: Bool { on && problem == nil }
        /// The saved key may be sent: it was saved for this very server.
        public var keyApplies: Bool { origin != nil && origin == keyOrigin && problem == nil }
    }

    public static let listenKeyAccount = "REMOTE_STT_API_KEY"
    public static let speakKeyAccount = "CUSTOM_TTS_API_KEY"
    public static let efforts = ["", "minimal", "low", "medium", "high", "xhigh", "max"]

    // The model
    /// `reasoning_effort`; "" sends none.
    public var effort = ""
    public var coordinates: Coordinates = .auto
    public var temperature = 0.2
    /// Longest reply per step (the brain adds room when the model thinks).
    public var maxTokens = 600
    public var maxTurns = 20
    public var maxSeconds = 300
    /// More request fields, as a JSON object.
    public var extraBody = ""
    /// Risky actions are judged by the same model; off: by offline rules.
    public var checkWithModel = true

    // Speech to text
    public var listen = Service()
    /// Names and jargon the speech server should expect.
    public var words = ""

    // Text to speech (used when the voice engine is `.custom`)
    public var speak = Service()
    public var voice = ""

    public init() {}

    public init(from decoder: Decoder) throws {
        // Every field optional: a setting added later must not reset the others.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        effort = try c.decodeIfPresent(String.self, forKey: .effort) ?? ""
        coordinates = (try? c.decodeIfPresent(Coordinates.self, forKey: .coordinates)) ?? .auto
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.2
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens) ?? 600
        maxTurns = try c.decodeIfPresent(Int.self, forKey: .maxTurns) ?? 20
        maxSeconds = try c.decodeIfPresent(Int.self, forKey: .maxSeconds) ?? 300
        extraBody = try c.decodeIfPresent(String.self, forKey: .extraBody) ?? ""
        checkWithModel = try c.decodeIfPresent(Bool.self, forKey: .checkWithModel) ?? true
        listen = try c.decodeIfPresent(Service.self, forKey: .listen) ?? Service()
        words = try c.decodeIfPresent(String.self, forKey: .words) ?? ""
        speak = try c.decodeIfPresent(Service.self, forKey: .speak) ?? Service()
        voice = try c.decodeIfPresent(String.self, forKey: .voice) ?? ""
    }

    // MARK: Saving

    static let defaultsKey = "customSettings"

    public static func load(from defaults: UserDefaults) -> CustomSettings {
        guard let data = defaults.data(forKey: defaultsKey) else { return CustomSettings() }
        return (try? JSONDecoder().decode(CustomSettings.self, from: data)) ?? CustomSettings()
    }

    /// An address is kept without a user name, password, query or fragment.
    public func save(to defaults: UserDefaults) {
        var s = self
        s.listen.baseURL = CustomEndpoint.storable(listen.baseURL)
        s.speak.baseURL = CustomEndpoint.storable(speak.baseURL)
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    // MARK: Addresses

    /// A speech server's base URL: like the model server's, with a pasted
    /// full route taken off.
    public static func serviceBase(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        for route in ["/audio/transcriptions", "/audio/speech"] where s.lowercased().hasSuffix(route) {
            s.removeLast(route.count)
        }
        return CustomEndpoint.normalize(s)
    }

    /// Where replies are sent to be spoken. The app makes this request
    /// itself, and macOS lets it use http:// only to this Mac.
    public var speakURL: URL? {
        guard speak.problem == nil, !CustomEndpoint.isCleartextRemote(speak.url) else { return nil }
        return URL(string: speak.url + "/audio/speech")
    }

    // MARK: The brain's environment

    /// nil when `extraBody` is fine: the brain refuses to start on a bad one.
    public var extraBodyProblem: String? {
        let raw = extraBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        guard raw.count <= 4096, let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            return "Not a JSON object. Example: {\"top_p\": 0.9}"
        }
        let taken = Set(obj.keys).intersection(["model", "messages", "stream", "stream_options", "tools", "functions", "n"])
        return taken.isEmpty ? nil : "Freefall sets \(taken.sorted().joined(separator: ", ")) itself."
    }

    /// How the Custom model is asked. `thinking`: the form's switch.
    public func modelEnvironment(model: String, thinking: CustomEndpoint.Thinking) -> [String: String] {
        let id = model.trimmingCharacters(in: .whitespaces)
        var env = [
            "FREEFALL_THINKING": thinking.brainValue,
            CustomEndpoint.effortEnv: effort,
            "FREEFALL_COORDINATE_SPACE": coordinates.rawValue,
            "FREEFALL_TEMPERATURE": String(min(2, max(0, temperature))),
            "FREEFALL_MAX_TOKENS": String(min(32_000, max(100, maxTokens))),
            "FREEFALL_MAX_TURNS": String(min(100, max(1, maxTurns))),
            "FREEFALL_MAX_SECONDS": String(min(3600, max(10, maxSeconds))),
            "FREEFALL_EXTRA_BODY": extraBodyProblem == nil ? extraBody.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            "FREEFALL_DECIDER": "local",
        ]
        if checkWithModel && !id.isEmpty {
            env["FREEFALL_DECIDER"] = "structured:\(CustomEndpoint.vendor):\(id)"
            // Too slow an answer falls back to word rules, which ask before
            // every click of a "send" or "delete" task. A server far away
            // gets the time; an answer usually takes half a second.
            env["FREEFALL_RISK_TIMEOUT_S"] = "8"
            // The model checks only what the word rules find risky (send,
            // delete, pay, credentials); plain clicks, opens and scrolls skip
            // its ~1 s round trip (owner decision, 2026-12-18). Names like Send or
            // Delete still ask, whatever the score.
            env["FREEFALL_RISK_MODEL_ONLY_RISKY"] = "1"
        }
        return env
    }

    /// Push to talk on the user's speech server; empty while it is off or not set up.
    public var listenEnvironment: [String: String] {
        guard listen.ready else { return [:] }
        return [
            "FREEFALL_STT": "remote-stt:\(listen.model.trimmingCharacters(in: .whitespaces))",
            "FREEFALL_REMOTE_STT_BASE_URL": listen.url,
            "FREEFALL_STT_WORDS": words.split(whereSeparator: \.isNewline).joined(separator: ", "),
            // The user's own server: starting in the pause before release costs nothing.
            "FREEFALL_STT_EARLY": "on",
        ]
    }
}
