import Foundation
import Testing
@testable import FreefallCore

/// Settings > Custom as the brain reads it, and as it is saved.
struct CustomSettingsTests {
    @Test func theDefaultsAskTheModelPlainly() {
        let env = CustomSettings().modelEnvironment(model: "m", thinking: .off)
        #expect(env["FREEFALL_THINKING"] == "off")
        #expect(env["FREEFALL_REASONING_EFFORT"] == "")
        #expect(env["FREEFALL_COORDINATE_SPACE"] == "auto")
        #expect(env["FREEFALL_TEMPERATURE"] == "0.2")
        #expect(env["FREEFALL_DECIDER"] == "structured:openai-compatible:m")
        #expect(env["FREEFALL_RISK_MODEL_ONLY_RISKY"] == "1")
        #expect(env["FREEFALL_EXTRA_BODY"] == "")
    }

    @Test func everySettingReachesTheBrain() {
        var s = CustomSettings()
        s.effort = "high"
        s.coordinates = .norm1000
        s.temperature = 0.7
        s.maxTokens = 1200
        s.maxTurns = 30
        s.maxSeconds = 600
        s.extraBody = " {\"top_p\": 0.9} "
        s.checkWithModel = false
        let env = s.modelEnvironment(model: "m", thinking: .on)
        #expect(env["FREEFALL_THINKING"] == "on" && env["FREEFALL_REASONING_EFFORT"] == "high")
        #expect(env["FREEFALL_COORDINATE_SPACE"] == "norm1000" && env["FREEFALL_TEMPERATURE"] == "0.7")
        #expect(env["FREEFALL_MAX_TOKENS"] == "1200" && env["FREEFALL_MAX_TURNS"] == "30" && env["FREEFALL_MAX_SECONDS"] == "600")
        #expect(env["FREEFALL_EXTRA_BODY"] == "{\"top_p\": 0.9}")
        #expect(env["FREEFALL_DECIDER"] == "local")
        #expect(env["FREEFALL_RISK_MODEL_ONLY_RISKY"] == nil)  // word rules only: nothing to skip
    }

    /// The brain refuses to start on these, so the app never sends them.
    @Test func valuesTheBrainWouldRefuseAreHeldBack() {
        var s = CustomSettings()
        for bad in ["[1]", "{", "{\"messages\": []}", "{\"stream\": false}"] {
            s.extraBody = bad
            #expect(s.extraBodyProblem != nil, "\(bad)")
            #expect(s.modelEnvironment(model: "m", thinking: .off)["FREEFALL_EXTRA_BODY"] == "")
        }
        s.temperature = 9
        s.maxTurns = 0
        s.maxTokens = -5
        let env = s.modelEnvironment(model: "m", thinking: .off)
        #expect(env["FREEFALL_TEMPERATURE"] == "2.0" && env["FREEFALL_MAX_TURNS"] == "1" && env["FREEFALL_MAX_TOKENS"] == "100")
    }

    @Test func speechToTextNeedsAnAddressAndAModel() {
        var s = CustomSettings()
        s.listen = .init(on: true, baseURL: "https://x.dev/v1/audio/transcriptions", model: "")
        #expect(s.listenEnvironment.isEmpty)
        s.listen.model = " asr "
        s.words = "Freefall, Qdrant\nKubernetes"
        #expect(s.listenEnvironment["FREEFALL_STT"] == "remote-stt:asr")
        #expect(s.listenEnvironment["FREEFALL_REMOTE_STT_BASE_URL"] == "https://x.dev/v1")  // the pasted route is taken off
        #expect(s.listenEnvironment["FREEFALL_STT_WORDS"] == "Freefall, Qdrant, Kubernetes")
        s.listen.on = false
        #expect(s.listenEnvironment.isEmpty)
    }

    @Test func aKeyBelongsToOneServer() {
        var s = CustomSettings.Service(on: true, baseURL: "https://a.dev/v1", model: "m")
        #expect(!s.keyApplies)
        s.keyOrigin = s.origin
        #expect(s.keyApplies)
        s.baseURL = "https://b.dev/v1"
        #expect(!s.keyApplies)
    }

    @Test func savingKeepsEverythingButCredentialsInAddresses() throws {
        let d = try #require(UserDefaults(suiteName: "ai.freefall.custom-settings-tests"))
        d.removePersistentDomain(forName: "ai.freefall.custom-settings-tests")
        #expect(CustomSettings.load(from: d) == CustomSettings())
        var s = CustomSettings()
        s.effort = "low"
        s.voice = "aiden"
        s.speak = .init(on: true, baseURL: "https://user:s3cret@x.dev/v1", model: "tts")
        s.save(to: d)
        let back = CustomSettings.load(from: d)
        #expect(back.effort == "low" && back.voice == "aiden" && back.speak.baseURL == "https://x.dev/v1")
    }

    /// A record from an older version lacks the newer fields: they get their defaults and the rest stays.
    @Test func anOlderRecordStillLoads() throws {
        let d = try #require(UserDefaults(suiteName: "ai.freefall.custom-settings-old"))
        d.set(Data("{\"effort\": \"max\", \"listen\": {\"on\": true}, \"coordinates\": \"later\"}".utf8), forKey: "customSettings")
        let s = CustomSettings.load(from: d)
        #expect(s.effort == "max" && s.listen.on && s.maxTurns == 20 && s.coordinates == .auto)
    }
}
