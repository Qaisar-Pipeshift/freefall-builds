import AppKit
import AVFoundation
import Foundation
import FreefallCore
import Testing
@testable import FreefallClient

/// Spoken replies on the user's own server, and the player behind every voice.
struct CustomVoiceTests {
    final class Sink: PCMSink {
        private let lock = NSLock()
        private var all: [Data] = []
        var chunks: [Data] { lock.withLock { all } }
        func play(_ pcm: Data) { lock.withLock { all.append(pcm) } }
        func flush() { lock.withLock { all.removeAll() } }
    }

    let url = URL(string: "https://voice.example/v1/audio/speech")!

    @Test func theRequestGoesToThatServerWithItsModelAndVoice() throws {
        let tts = OpenAISpeech(key: "own-key", voice: "aiden", rate: 0.9, endpoint: url, model: "qwen3-tts", sendsSpeed: false,
                               sink: Sink())
        let r = tts.request(for: "hi")
        let data = try #require(r.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(r.url == url && r.value(forHTTPHeaderField: "Authorization") == "Bearer own-key")
        #expect(body["model"] as? String == "qwen3-tts" && body["voice"] as? String == "aiden")
        #expect(body["response_format"] as? String == "pcm")
        #expect(body["speed"] == nil)  // applied while playing: some servers refuse it on a stream
        #expect(tts.name == "custom")
    }

    @Test func aServerWithoutAKeyGetsNoHeader() {
        let tts = OpenAISpeech(key: "  ", endpoint: url, model: "m", sendsSpeed: false, sink: Sink())
        #expect(tts.request(for: "hi").value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func withoutAServerThisMacSpeaks() {
        let s = SpeechSettings(enabled: true, engine: .custom, endpoint: nil, model: "m")
        #expect(Speech.make(s, openAIKey: { nil }) is SystemSpeech)
        let ok = SpeechSettings(enabled: true, engine: .custom, endpoint: url, model: "m")
        #expect((Speech.make(ok, openAIKey: { nil }) as? OpenAISpeech)?.name == "custom")
    }

    @Test func nothingPlaysAfterAStop() async {
        let sink = Sink()
        let gate = AsyncStream<Void>.makeStream()
        let tts = OpenAISpeech(key: nil, endpoint: url, model: "m", sendsSpeed: false, sink: sink, fetch: { _ in
            AsyncThrowingStream { c in
                Task {
                    c.yield(Data(repeating: 1, count: 4_800))
                    for await _ in gate.stream { break }
                    c.yield(Data(repeating: 1, count: 48_000))
                    c.finish()
                }
            }
        })
        tts.speak("one")
        for _ in 0..<200 where sink.chunks.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(sink.chunks.count == 1)
        tts.stop()
        gate.continuation.yield(())
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(sink.chunks.isEmpty)
    }

    @Test func theSpeedSliderIsHalfToDouble() {
        #expect(SpeechSettings.factor(rate: 0) == 0.5 && SpeechSettings.factor(rate: 0.5) == 1 && SpeechSettings.factor(rate: 1) == 2)
        #expect(VoicePlayer(rate: 1).pitch == nil)
        #expect(VoicePlayer(rate: 1.5).pitch?.rate == 1.5)
    }

    /// Flushing or stopping a player whose engine is not running used to
    /// start its node, which raises an exception AVFoundation does not let Swift catch.
    @Test func flushingASilentPlayerIsHarmless() {
        let p = VoicePlayer()
        p.flush()
        p.stop()
        p.flush()
    }

    @Test func everyEndedConnectionIsReleased() async {
        weak var gone: BrainConnection?
        do {
            let c = BrainConnection(url: URL(string: "ws://127.0.0.1:9/v1/session")!)  // nothing listens there
            gone = c
            c.connect()
            c.close()
        }
        for _ in 0..<200 where gone != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(gone == nil)
    }

    // MARK: Answers

    @MainActor @Test func aWrittenAnswerIsReadAloudOnce() {
        let s = ClientSession(config: SessionConfig())
        let voice = FakeSpeech()
        s.speaker = voice
        s.readAloud(answer: "## Lunch\n- Bob asks if you come at **1 pm**")
        #expect(voice.spoken == ["Lunch. Bob asks if you come at 1 pm."])
        s.readAloud(answer: "A second card of the same request")
        #expect(voice.spoken.count == 1)
        s.sendText("and tomorrow?")  // the next request speaks again
        s.say("Tomorrow is free.")
        s.readAloud(answer: "Tomorrow is free, and so is Friday.")
        #expect(voice.spoken == ["Lunch. Bob asks if you come at 1 pm.", "Tomorrow is free."])
        s.close()
        s.readAloud(answer: "after the session ended")
        #expect(voice.spoken.count == 2)
    }

    // MARK: Resting

    @MainActor @Test func theScreenRestsOnlyWhenNothingNeedsIt() {
        let s = ClientSession(config: SessionConfig())
        s.restIfIdle()
        #expect(s.resting)
        s.handle(Envelope(type: EventType.taskUpdated, ts: 0, data: ["task_id": "1", "title": "x", "state": "active"]))
        #expect(!s.resting)  // a task started
        s.restIfIdle()
        #expect(!s.resting)  // and still runs
        s.handle(Envelope(type: EventType.taskUpdated, ts: 0, data: ["task_id": "1", "title": "x", "state": "done"]))
        s.restIfIdle()
        #expect(s.resting)
        s.beginTalk()
        #expect(!s.resting)
        s.close()
    }

    // MARK: Talking while the app connects

    @Test func whatIsSaidWhileConnectingIsSentInOrderOnce() {
        let t = ClientSession.EarlyTalk()
        #expect(t.hold(Data([1, 1]), 1) && t.hold(Data([2, 2]), 2))
        #expect(t.end())  // released before the brain answered
        #expect(t.hold(Data([3, 3]), 3))  // after the release: not part of it
        var sent: [UInt32] = []
        #expect(t.release { sent.append($1) })
        #expect(sent == [1, 2])
        #expect(!t.hold(Data([4, 4]), 4))  // connected: straight out
        #expect(!t.end())
        #expect(!t.release { sent.append($1) } && sent == [1, 2])
    }

    @Test func whatWasSaidLongAgoIsNeverSent() {
        let t = ClientSession.EarlyTalk()
        t.hold(Data([1, 1]), 1)
        t.end()
        var sent = 0
        #expect(!t.release(now: Date().addingTimeInterval(60)) { _, _ in sent += 1 })
        #expect(sent == 0 && t.expired)
    }

    /// A hidden app is never read, clicked or typed in. This test's own process stands in for one.
    @Test func hiddenAppsAreLeftAlone() {
        let me = NSRunningApplication.current.bundleIdentifier
        #expect(!HiddenApps.owns(nil, in: ["com.bank.app"]) && !HiddenApps.owns(getpid(), in: []))
        if let me { #expect(HiddenApps.owns(getpid(), in: [me])) }
        let e = Executor(mode: .dryRun)
        e.hiddenApps = ["com.bank.app"]
        #expect(!e.touchesHidden(.say(text: "hi"), at: nil))
        #expect(!HiddenApps.uncovered([], covered: []))
    }

    /// A key saved for one server never travels to another.
    @Test func aRedirectIsNotFollowed() {
        let origin = URL(string: "https://voice.example/v1/audio/speech")!, other = URL(string: "https://elsewhere.example/")!
        var next: URLRequest? = URLRequest(url: origin)
        let response = HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: nil)!
        NoRedirects.shared.urlSession(.shared, task: URLSession.shared.dataTask(with: origin), willPerformHTTPRedirection: response,
                                      newRequest: URLRequest(url: other)) { next = $0 }
        #expect(next == nil)
    }

    @Test func aClosedSessionKeepsNothing() {
        let t = ClientSession.EarlyTalk()
        _ = t.hold(Data([1, 1]), 1)
        t.drop()
        var sent = 0
        #expect(!t.release { _, _ in sent += 1 } && sent == 0)
    }
}
