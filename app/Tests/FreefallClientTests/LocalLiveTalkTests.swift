import CoreAudio
import Foundation
import Testing
@testable import FreefallClient

/// Live talk with Freefall's own brain: turns from the app's speech detector; its own voice is never a turn.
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

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _t = 0.0
        var t: Double { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
    }

    /// Feeds `n` chunks of 40 ms at `level`, the clock moving with them.
    func feed(_ live: LocalLiveTalk, _ mic: FakeLiveMic, _ clock: Clock, _ n: Int, _ level: Double) {
        for _ in 0..<n {
            clock.t += 0.04
            mic.onChunk?(DuplexTalkTests.pcm(level: level))
            live.drain()
        }
    }

    @Test func itsOwnVoiceIsNeverTakenForTheUser() async throws {
        // Through the speakers the mic hears Freefall's reply as loud as the user: it cut itself off and sent its
        // echo as "嗯。" (2026-12-21). While it talks, and a moment after, nothing heard is a turn.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() }, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 50, -20)  // two seconds of its own voice
        voice.speaking = false
        feed(live, mic, clock, 5, -25)  // its echo dies away
        feed(live, mic, clock, 20, -60)
        await MainActor.run {}  // the clips handed to the main queue have arrived
        #expect(clips.n == 0 && voice.stops == 0)
        feed(live, mic, clock, 25, -20)  // now the user speaks
        feed(live, mic, clock, 20, -60)
        await MainActor.run {}  // the clips handed to the main queue have arrived
        #expect(clips.n == 1)
        live.stop()
    }

    @Test func throughHeadphonesTheUserTalksOverTheVoice() async throws {
        // The voice never reaches the microphone (AudioOutput.keepsVoiceFromMic): speaking over it stops it at once
        // and the words become the next turn, as in a real conversation.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() },
                                 voiceStaysOutOfMic: { true }, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 25, -55)  // a little of it leaks in: not the user
        #expect(voice.stops == 0)
        feed(live, mic, clock, 25, -20)  // "no, wait, open Mail instead"
        #expect(voice.stops == 1 && !voice.speaking)
        feed(live, mic, clock, 25, -20)  // they go on talking through the moment after the voice stopped
        feed(live, mic, clock, 25, -60)
        await MainActor.run {}
        #expect(clips.n == 1)
        live.stop()
    }

    @Test func aLoudLeakIsNotTakenForTheUser() async throws {
        // A loud headset, or a Bluetooth speaker taken for one: the voice leaks in loud. The user has to beat it.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() },
                                 voiceStaysOutOfMic: { true }, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 75, -28)  // three seconds of its own voice, loud
        voice.speaking = false
        feed(live, mic, clock, 25, -60)
        await MainActor.run {}
        #expect(voice.stops == 0 && clips.n == 0)
        live.stop()
    }

    @Test func onSpeakersTheUserCutsInBySpeakingUp() async throws {
        // No echo cancelling and no headphones (2026-12-22: the user could not cut in on speakers at all). The voice
        // reaches the microphone; speech well above the loudest of it is the user: the voice stops, the words go.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() }, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 50, -38)  // two seconds of its own voice from the speakers
        #expect(voice.stops == 0)
        feed(live, mic, clock, 25, -20)  // "no, stop, open Mail instead", close to the microphone
        #expect(voice.stops == 1 && !voice.speaking)
        feed(live, mic, clock, 10, -20)
        feed(live, mic, clock, 25, -60)
        await MainActor.run {}
        #expect(clips.n == 1)
        // The next reply: what was heard of the voice still sets the bar, so its first words are never the user.
        voice.speaking = true
        feed(live, mic, clock, 10, -38)
        feed(live, mic, clock, 25, -60)
        #expect(voice.stops == 1)
        live.stop()
    }

    @Test func onSpeakersTheVoiceGrowingLouderIsNotTheUser() async throws {
        // The reply starts soft and gets louder: until enough of it was heard, nothing counts as the user.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() }, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 12, -48)  // "okay,"
        feed(live, mic, clock, 75, -30)  // "I'm opening Mail now", 18 dB louder
        voice.speaking = false
        feed(live, mic, clock, 5, -34)  // its echo dies away
        feed(live, mic, clock, 25, -60)
        await MainActor.run {}
        #expect(voice.stops == 0 && clips.n == 0)
        live.stop()
    }

    @Test func onSpeakersASilentStartOrAFailedTryNeverRaisesTheBar() async throws {
        // A cloud voice still loading reads as speaking but is silence: that teaches nothing. A try below the bar
        // is the user, not the voice: it never makes the next try harder.
        let mic = FakeLiveMic(), voice = Voice(), clock = Clock()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { voice.speaking }, stopVoice: { voice.stop() }, now: { clock.t })
        try live.start()
        feed(live, mic, clock, 25, -60)
        voice.speaking = true
        feed(live, mic, clock, 50, -60)  // two seconds of loading
        feed(live, mic, clock, 75, -30)  // then the voice, loud
        #expect(voice.stops == 0)
        feed(live, mic, clock, 25, -24)  // the user, not loud enough over it
        #expect(voice.stops == 0)
        feed(live, mic, clock, 25, -30)
        feed(live, mic, clock, 25, -15)  // louder: that cuts in
        #expect(voice.stops == 1)
        live.stop()
    }

    @Test func deviceNamesLeaveTheirOwnersOut() {
        #expect(AudioDevices.plain("Sam's AirPods Pro") == "AirPods Pro")
        #expect(AudioDevices.plain("Sam’s Beats Flex") == "Beats Flex")
        #expect(AudioDevices.plain("MacBook Pro Speakers") == "MacBook Pro Speakers")
    }

    @Test func echoCancellingIsTriedInSeveralWays() {
        // 2026-12-22: -10875 with a chosen microphone. Each way is tried until the Mac takes one; the default
        // devices only when the chosen mic is the default one (never another microphone than the one chosen).
        #expect(MicStreamer.echoAttempts(chosen: nil, defaultInput: 5) == [.asBefore, .processingFirst])
        #expect(MicStreamer.echoAttempts(chosen: 5, defaultInput: 5) == [.asBefore, .processingFirst, .defaults])
        #expect(MicStreamer.echoAttempts(chosen: 7, defaultInput: 5) == [.asBefore, .processingFirst])
    }

    @Test func liveTalkPlaysTheVoiceWhereEchoCancellingHearsIt() throws {
        // On the Mac's speakers the user can talk over Freefall only if echo cancelling knows the voice: in live
        // talk a streamed voice plays on the microphone's engine (the sink), not a player of its own.
        let url = try #require(URL(string: "https://voice.example/v1/audio/speech"))
        let settings = SpeechSettings(enabled: true, engine: .custom, endpoint: url, model: "m")
        let mic = PlayingSink(), voice = ActiveVoice()
        let routed = try #require(Speech.make(settings, openAIKey: { "k" }, sink: mic) as? OpenAISpeech)
        #expect(routed.sink === mic)
        voice.set(routed)
        #expect(voice.plays(through: mic))
        let own = try #require(Speech.make(settings, openAIKey: { "k" }) as? OpenAISpeech)  // outside live talk
        #expect(!(own.sink === mic))
        voice.set(own)
        #expect(!voice.plays(through: mic))
        // The on-device voice cannot stream there: live talk on speakers then stays half duplex.
        voice.set(Speech.make(SpeechSettings(enabled: true, engine: .system), openAIKey: { nil }, sink: mic))
        #expect(!voice.plays(through: mic))
    }

    @Test func aVoiceThatSeemsToPlayForeverDoesNotKeepLiveTalkDeaf() async throws {
        // A voice that reads as playing without end (a rounding crumb counted as queued audio, 2026-12-21): after
        // `stuckVoice` live talk listens again instead of ignoring the user for good.
        let mic = FakeLiveMic(), clock = Clock()
        final class Clips: @unchecked Sendable { var n = 0 }
        let clips = Clips()
        let live = LocalLiveTalk(mic: mic, voiceSpeaking: { true }, stopVoice: {}, now: { clock.t })
        live.onClip = { _, _ in clips.n += 1 }
        try live.start()
        feed(live, mic, clock, 25, -20)  // heard while it "speaks": ignored
        await MainActor.run {}
        #expect(clips.n == 0)
        feed(live, mic, clock, Int(LocalLiveTalk.stuckVoice / 0.04) + 20, -60)
        feed(live, mic, clock, 25, -20)  // now the user is heard
        feed(live, mic, clock, 20, -60)
        await MainActor.run {}
        #expect(clips.n == 1)
        live.stop()
    }

    @Test func earphonesAreRecognisedByTheirKindOrTheirName() {
        // Apple Silicon lists the headphone jack as its own built-in device ("External Headphones") with no data
        // source: by type alone it read as speakers and the user could not talk over the voice (2026-12-22).
        #expect(AudioOutput.isHeadphones(name: "External Headphones", transport: kAudioDeviceTransportTypeBuiltIn, jack: false))
        #expect(!AudioOutput.isHeadphones(name: "MacBook Pro Speakers", transport: kAudioDeviceTransportTypeBuiltIn, jack: false))
        #expect(AudioOutput.isHeadphones(name: "Built-in Output", transport: kAudioDeviceTransportTypeBuiltIn, jack: true))
        #expect(AudioOutput.isHeadphones(name: "My AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth, jack: false))
        #expect(AudioOutput.isHeadphones(name: "USB Audio", transport: kAudioDeviceTransportTypeUSB, jack: false))
        #expect(!AudioOutput.isHeadphones(name: "LG HDR 4K", transport: kAudioDeviceTransportTypeHDMI, jack: false))
        #expect(AudioOutput.isHeadphones(name: "Bose QC Headphones", transport: kAudioDeviceTransportTypeAggregate, jack: false))
    }

    @Test func clicksBreathsAndQuietSoundsAreNotTurns() {
        var d = TurnDetector()
        func run(_ n: Int, _ db: Double) -> [TurnDetector.Event] { (0..<n).compactMap { _ in d.feed(db: db, seconds: 0.04) } }
        #expect(run(50, -70).isEmpty)  // a quiet room
        #expect(run(3, -20).isEmpty && run(20, -70).isEmpty)  // a click: too short to start
        #expect(run(50, -52).isEmpty)  // 18 dB over the room but too quiet for speech (a fan, a rustle)
        let breath = run(6, -30) + run(20, -70)  // a short sound: starts, but too little to send
        #expect(breath == [.started, .ended(sendable: false)])
        let words = run(25, -28) + run(20, -70)
        #expect(words == [.started, .ended(sendable: true)])
        let rambling = run(600, -28)  // never stops: ended at 20 s anyway
        #expect(rambling.contains(.ended(sendable: true)))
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
