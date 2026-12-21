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

    final class PlayingSink: PCMSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _playing = false
        var playing: Bool { get { lock.withLock { _playing } } set { lock.withLock { _playing = newValue } } }
        func play(_ pcm: Data) {}
        func flush() { playing = false }
        var isPlaying: Bool { playing }
    }

    @Test func theCloudVoiceSpeaksAsLongAsItsAudioIsStillPlaying() {
        // A line is handed to the player faster than it plays: what is still queued is what the user hears.
        let sink = PlayingSink()
        let tts = OpenAISpeech(key: "k", sink: sink)
        #expect(!tts.isSpeaking)
        sink.playing = true
        #expect(tts.isSpeaking)
        tts.stop()
        #expect(!tts.isSpeaking)
    }

    final class Engine: SpeechEngine, @unchecked Sendable {
        let name = "fake"
        var speaking = false
        var stops = 0
        func speak(_ text: String) { speaking = true }
        func stop() { stops += 1; speaking = false }
        var isSpeaking: Bool { speaking }
    }

    @Test func liveTalkHearsWhicheverVoiceTheSessionUsesNow() async {
        // A settings change or a reconnect swaps the engine: cut-in follows the new one.
        // (A local instance: tests run in parallel and sessions set the shared one.)
        let voice = ActiveVoice(), first = Engine(), second = Engine()
        voice.set(first)
        first.speaking = true
        #expect(voice.isSpeaking)
        voice.set(second)
        #expect(!voice.isSpeaking)
        second.speaking = true
        await MainActor.run { voice.stop() }  // on the main thread: at once
        #expect(second.stops == 1 && first.stops == 0)
    }

    @Test func aLongSilentTaskKeepsLiveTalkOpen() throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var _t = 0.0, _busy = false
            var t: Double { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
            var busy: Bool { get { lock.withLock { _busy } } set { lock.withLock { _busy = newValue } } }
        }
        let clock = Clock()
        let live = LocalLiveTalk(mic: FakeLiveMic(), voiceSpeaking: { false }, stopVoice: {}, idleTimeout: 60,
                                 now: { clock.t })
        live.isBusy = { clock.busy }  // its own watcher sees the same task state as these ticks
        try live.start()
        clock.busy = true
        clock.t = 600
        live.tick(busy: true)  // ten minutes into a task that says nothing
        #expect(live.isRunning)
        clock.busy = false
        clock.t = 659
        live.tick()
        #expect(live.isRunning)
        clock.t = 661  // a minute after the task, no one talking
        live.tick()
        #expect(!live.isRunning)
    }
}
