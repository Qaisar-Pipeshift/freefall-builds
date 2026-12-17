import Foundation
import FreefallCore
import Testing
@testable import FreefallApp

/// The Custom provider's key and http:// opt-in belong to one server, and a
/// change reaches the running brain once.

@MainActor
func customState(_ url: String) -> AppState {
    let s = onboardingState()
    s.provider = CustomEndpoint.providerName
    s.model = "qwen2.5-vl-7b-instruct"
    s.customBaseURL = url
    return s
}

@MainActor
@Test func theCustomKeyGoesOnlyToTheServerItWasSavedFor() {
    let s = customState("https://gw-a.example/v1")
    s.customKeyOrigin = CustomEndpoint.origin("https://gw-a.example/v1")
    #expect(s.keyAccountsForBrain.contains(CustomEndpoint.keyAccount))
    s.customBaseURL = "https://gw-b.example/v1"
    #expect(!s.customKeyApplies)
    #expect(!s.keyAccountsForBrain.contains(CustomEndpoint.keyAccount))
    s.customBaseURL = ""  // no server: never handed to the brain
    #expect(!s.keyAccountsForBrain.contains(CustomEndpoint.keyAccount))
}

@MainActor
@Test func allowingHTTPCoversOneServerOnly() {
    let s = customState("http://box.lan:8000/v1")
    s.customAllowCleartext = true
    #expect(s.brainEnvironment[CustomEndpoint.cleartextEnv] == "http://box.lan:8000")
    s.customBaseURL = "http://other.lan:8000/v1"
    #expect(!s.customAllowCleartext)
    #expect(s.brainEnvironment[CustomEndpoint.cleartextEnv] == nil)
    s.customBaseURL = "http://box.lan:8000/v1"  // back to the allowed server
    #expect(s.customAllowCleartext)
}

@MainActor
@Test func aCustomChangeRestartsTheBrainOnce() {
    let s = customState("https://gw.example/v1")
    var applied = 0
    s.applyBrainSettings = { applied += 1 }
    s.noteCustomApplied()
    s.applyCustomSettings()
    #expect(applied == 0)  // nothing changed
    s.model = "other-model"
    s.applyCustomSettings()
    s.applyCustomSettings()
    #expect(applied == 1)
    s.customThinking = .on
    s.applyCustomSettings()
    #expect(applied == 2)
}

@MainActor
@Test func aCredentialInTheAddressIsNotKept() {
    let s = customState("https://user:s3cret@example.com/v1")
    let saved = UserDefaults(suiteName: "ai.freefall.app.onboarding-tests")?.string(forKey: "customBaseURL")
    #expect(saved == "https://example.com/v1")
    #expect(s.customBaseURL.contains("s3cret"))  // still in the field, flagged by problem()
    #expect(CustomEndpoint.problem(baseURL: s.customBaseURL, allowCleartext: false) != nil)
}

// MARK: Settings > Custom, the speech servers

@MainActor
func listening(_ s: AppState, _ url: String = "https://speech.example/v1") {
    s.custom.listen = CustomSettings.Service(on: true, baseURL: url, model: "asr")
    s.custom.listen.keyOrigin = CustomEndpoint.origin(url)
}

@MainActor
@Test func theSpeechServerHasItsOwnAddressAndKey() {
    let s = customState("https://plan.example/v1")
    s.customKeyOrigin = CustomEndpoint.origin("https://plan.example/v1")
    #expect(s.brainEnvironment["FREEFALL_STT"] == nil)  // off: the brain keeps its own speech setting
    listening(s)
    #expect(s.brainEnvironment["FREEFALL_STT"] == "remote-stt:asr")
    #expect(s.brainEnvironment["FREEFALL_REMOTE_STT_BASE_URL"] == "https://speech.example/v1")
    #expect(s.brainEnvironment[CustomEndpoint.baseURLEnv] == "https://plan.example/v1")
    #expect(s.keyAccountsForBrain.contains(CustomSettings.listenKeyAccount))
    s.custom.listen.baseURL = "https://other.example/v1"  // another server: the key stays here
    #expect(!s.keyAccountsForBrain.contains(CustomSettings.listenKeyAccount))
    #expect(s.keyAccountsForBrain.contains(CustomEndpoint.keyAccount))
}

@MainActor
@Test func aVoiceKeptOnThisMacWinsOverTheSpeechServer() {
    let s = customState("https://plan.example/v1")
    listening(s)
    s.voiceLocal = true
    #expect(s.brainEnvironment["FREEFALL_STT"] == nil)
    #expect(!s.keyAccountsForBrain.contains(CustomSettings.listenKeyAccount))
    #expect(!s.recipients(includeLive: false).contains("the server at speech.example"))
}

@MainActor
@Test func theSpeechServersAreNamedToTheUser() {
    let s = customState("https://plan.example/v1")
    listening(s)
    s.custom.speak = CustomSettings.Service(on: true, baseURL: "https://voice.example/v1", model: "tts")
    #expect(s.recipients(includeLive: false).contains("the server at speech.example"))
    #expect(!s.recipients(includeLive: false).contains("the server at voice.example"))  // not speaking with it
    s.voiceOn = true
    s.voiceEngine = .custom
    #expect(s.recipients(includeLive: false).contains("the server at voice.example"))
}

@MainActor
@Test func httpOptInsOfBothServersReachTheBrain() {
    let s = customState("http://box.lan:8000/v1")
    s.customAllowCleartext = true
    listening(s, "http://ears.lan:9000/v1")
    #expect(s.brainEnvironment[CustomEndpoint.cleartextEnv] == "http://box.lan:8000")
    s.custom.listen.cleartextOrigin = s.custom.listen.origin
    #expect(s.brainEnvironment[CustomEndpoint.cleartextEnv] == "http://box.lan:8000,http://ears.lan:9000")
}

@MainActor
@Test func theCustomVoiceNeverGetsTheOpenAIKey() {
    let s = customState("https://plan.example/v1")
    s.voiceEngine = .custom
    s.custom.speak = CustomSettings.Service(on: true, baseURL: "https://voice.example/v1", model: "tts")
    #expect(s.speechKey() == nil)  // no key saved for this server
    #expect(s.speechSettings.endpoint == URL(string: "https://voice.example/v1/audio/speech"))
    s.custom.speak.baseURL = "http://voice.lan:8000/v1"  // the app may not use http:// to another computer
    #expect(s.speechSettings.endpoint == nil)
}
