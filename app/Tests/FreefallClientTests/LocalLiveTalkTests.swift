import Foundation
import Testing
@testable import FreefallClient

/// Live talk with Freefall's own brain: turns from the app's speech detector, cut-in over Freefall's voice.
@Suite struct LocalLiveTalkTests {
    final class Voice: @unchecked Sendable {
        private let lock = NSLock()
        private var _speaking = false, _stops = 0
        var speaking: Bool { get { lock.withLock { _speaking } } set { lock.withLock { _speaking = newValue } } }
        var stops: Int { lock.withLock { _stops } }
        func stop() { lock.withLock { _stops += 1; _speaking = false } }
    }

    @Test func aFinishedSentenceGoesToThePlannerAsAudio() async throws {
        let mic = FakeLiveMic(), voice = Voice()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() })
        try live.start()
        let got: Int = await withCheckedContinuation { c in
            live.onClip = { pcm, _ in c.resume(returning: pcm.count) }
            for _ in 0..<25 { mic.onChunk?(DuplexTalkTests.pcm(level: -60)) }  // the room
            for _ in 0..<25 { mic.onChunk?(DuplexTalkTests.pcm(level: -20)) }  // "open Slack"
            for _ in 0..<20 { mic.onChunk?(DuplexTalkTests.pcm(level: -60)) }  // and they stop
        }
        // The clip holds the sentence (1 s) plus the short pre-roll, not the room before it.
        #expect(got >= 1920 * 25 && got < 1920 * 25 + 1920 * 30)
        #expect(voice.stops == 0)
        live.stop()
    }

    @Test func speakingOverTheVoiceStopsItAtOnce() throws {
        let mic = FakeLiveMic(), voice = Voice()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() })
        try live.start()
        for _ in 0..<25 { mic.onChunk?(DuplexTalkTests.pcm(level: -60)) }
        live.drain()
        voice.speaking = true
        for _ in 0..<12 { mic.onChunk?(DuplexTalkTests.pcm(level: -45)) }  // its echo: not the user
        live.drain()
        #expect(voice.stops == 0)
        for _ in 0..<5 { mic.onChunk?(DuplexTalkTests.pcm(level: -15)) }  // the user cuts in
        live.drain()
        #expect(voice.stops == 1)
        live.stop()
    }
}
