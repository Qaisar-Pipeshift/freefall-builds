import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

/// A microphone that records calls and feeds synthetic PCM: no audio hardware.
final class FakeLiveMic: MicrophoneStreaming, @unchecked Sendable {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    var starts = 0
    var stops = 0
    func start() throws { starts += 1 }
    func stop() { stops += 1 }
}

/// A socket that records what was sent: no network.
final class FakeLiveSocket: LiveTalkSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var _texts: [String] = []
    private var _closes: [URLSessionWebSocketTask.CloseCode] = []
    private var _binary = 0
    var texts: [String] { lock.withLock { _texts } }
    var closes: [URLSessionWebSocketTask.CloseCode] { lock.withLock { _closes } }
    var binary: Int { lock.withLock { _binary } }
    var closeCode: Int { 0 }
    var httpStatus: Int? { nil }
    func resume() {}
    func send(binary: Data) { lock.withLock { _binary += 1 } }
    func send(text: String, completion: (@Sendable () -> Void)?) {
        lock.withLock { _texts.append(text) }
        completion?()
    }
    func receive() async throws -> LiveTalkMessage {
        try await Task.sleep(nanoseconds: 60_000_000_000)  // nothing arrives; cancelled by stop()
        return .text("")
    }
    func close(code: URLSessionWebSocketTask.CloseCode) { lock.withLock { _closes.append(code) } }
}

@Suite struct LiveTalkTests {
    @Test func parsesEveryEventType() {
        #expect(LiveTalkEvent.parse(#"{"type":"ready"}"#) == .ready)
        #expect(LiveTalkEvent.parse(#"{"type":"speak","text":"Sure.","unit":3}"#) == .speak(text: "Sure.", unit: 3))
        #expect(LiveTalkEvent.parse(#"{"type":"handoff","job":"open mail","unit":4}"#) == .handoff(job: "open mail", unit: 4))
        #expect(LiveTalkEvent.parse(#"{"type":"turn_end","unit":5}"#) == .turnEnd(unit: 5))
        #expect(LiveTalkEvent.parse(#"{"type":"lag","dropped_s":1.5}"#) == .lag(droppedSeconds: 1.5))
        #expect(LiveTalkEvent.parse(Data(#"{"type":"ready"}"#.utf8)) == .ready)
    }

    @Test func garbageIsNil() {
        for bad in ["", "not json", "[]", "{}", #"{"type":"nope"}"#, #"{"type":"speak"}"#, #"{"type":"lag"}"#, #"{"type":5}"#] {
            #expect(LiveTalkEvent.parse(bad) == nil)
        }
        #expect(LiveTalkEvent.parse(Data([0xff, 0x00, 0x12])) == nil)
    }

    @Test func urlValidation() {
        #expect(LiveTalkURL.validate("wss://host.example.com/") != nil)
        #expect(LiveTalkURL.validate("  ws://127.0.0.1:8080  ") != nil)
        #expect(LiveTalkURL.validate("WSS://Host/") != nil)
        for bad in ["", "   ", "http://host/", "https://host/", "host.example.com", "wss://", "wss://u:p@host/", "wss://host/?x=1"] {
            #expect(LiveTalkURL.validate(bad) == nil)
        }
        let url = LiveTalkURL.validate("wss://host/base/").flatMap(LiveTalkURL.endpoint)
        #expect(url?.absoluteString == "wss://host/base/live?rate=24000")
    }

    @Test func ringKeepsOnlyTheNewestSamples() {
        var ring = PCMRing(capacity: 4)
        ring.append([1, 2, 3])
        #expect(ring.samples(since: 0) == [1, 2, 3])
        ring.append([4, 5])  // wraps: 1 is gone
        #expect(ring.total == 5)
        #expect(ring.samples(since: 0) == [2, 3, 4, 5])
        #expect(ring.samples(since: 3) == [4, 5])
        #expect(ring.samples(since: 5).isEmpty)
        #expect(ring.samples(since: 99).isEmpty)
        ring.append([6, 7, 8, 9, 10, 11])  // longer than the ring
        #expect(ring.samples(since: 0) == [8, 9, 10, 11])
        #expect(ring.samples(since: 0, maxCount: 2) == [10, 11])
        #expect(ring.samples(since: -5) == [8, 9, 10, 11])
    }

    @Test func theTwentySecondWindowBoundsMemoryAndSlices() {
        let window = LiveTalkURL.sampleRate * LiveTalk.windowSeconds
        var ring = PCMRing(capacity: window)
        let second = [Int16](repeating: 7, count: LiveTalkURL.sampleRate)
        for _ in 0..<30 { ring.append(second) }  // 30 s in
        #expect(ring.total == 30 * LiveTalkURL.sampleRate)
        #expect(ring.samples(since: 0).count == window)  // capped at 20 s
        let mark = ring.total
        ring.append([Int16](repeating: 9, count: 100))
        #expect(ring.samples(since: mark) == [Int16](repeating: 9, count: 100))
    }

    @Test func pcmBytesBecomeSamples() {
        let samples: [Int16] = [0, 1, -1, 32767, -32768]
        #expect(PCMRing.samples(from: PCMChunker.littleEndian(samples)) == samples)
        #expect(PCMRing.samples(from: Data([1])).isEmpty)
    }

    @Test func resultMessageIsOneLineJSON() {
        let s = LiveTalk.resultMessage(ok: true, text: "Opened Mail.\nDone.")
        #expect(s == #"{"ok":true,"text":"Opened Mail. Done.","type":"result"}"#)
        #expect(LiveTalk.resultMessage(ok: false, text: String(repeating: "a", count: 999)).count < 400)
    }

    @Test func stopIsIdempotentAndClosesOnce() throws {
        let mic = FakeLiveMic()
        let socket = FakeLiveSocket()
        let live = LiveTalk(mic: mic, socket: socket, transcribe: { _ in nil }, speak: { _ in })
        try live.start()
        #expect(mic.starts == 1 && live.isRunning)
        live.stop()
        live.stop()
        live.stop(.idle)
        #expect(!live.isRunning)
        #expect(mic.stops == 1 && mic.onChunk == nil)
        #expect(socket.texts == [#"{"type":"bye"}"#])
        #expect(socket.closes.first == .goingAway)
        live.sendResult(ok: true, text: "late")  // after stop: nothing is sent
        #expect(socket.texts.count == 1)
    }

    @Test func stopBeforeStartDoesNothingTwice() {
        let mic = FakeLiveMic()
        let live = LiveTalk(mic: mic, socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in })
        live.stop()
        live.stop()
        #expect(mic.starts == 0)
    }

    @Test func audioIsSentOnlyOnceTheServerIsReady() throws {
        let mic = FakeLiveMic()
        let socket = FakeLiveSocket()
        let live = LiveTalk(mic: mic, socket: socket, transcribe: { _ in nil }, speak: { _ in })
        try live.start()
        mic.onChunk?(Data(count: 960))
        #expect(socket.binary == 0)
        live.handle(.ready)
        mic.onChunk?(Data(count: 960))
        #expect(socket.binary == 1)
        live.stop()
        mic.onChunk?(Data(count: 960))
        #expect(socket.binary == 1)
    }

    @Test func idleStopsAfterTheTimeout() throws {
        var clock: TimeInterval = 0
        let live = LiveTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in },
                            idleTimeout: 600, now: { clock })
        try live.start()
        clock = 599
        live.checkIdle()
        #expect(live.isRunning)
        live.handle(.speak(text: "hi", unit: 1))  // activity restarts the wait
        clock = 1100
        live.checkIdle()
        #expect(live.isRunning)
        clock = 1200
        live.checkIdle()
        #expect(!live.isRunning)
    }

    @Test func closeCodesMapToReasons() {
        #expect(LiveTalkStop.forClose(code: 4409, httpStatus: nil) == .busy)
        #expect(LiveTalkStop.forClose(code: 4401, httpStatus: nil) == .badToken)
        #expect(LiveTalkStop.forClose(code: 0, httpStatus: 401) == .badToken)
        #expect(LiveTalkStop.forClose(code: 1000, httpStatus: nil) == .closed)
    }

    /// A job goes to the brain as the user's own audio: the same speech-to-text
    /// as push to talk writes the request, not the server's short title.
    @Test func handoffDeliversTheUsersAudioAndTitle() async throws {
        let mic = FakeLiveMic()
        let live = LiveTalk(mic: mic, socket: FakeLiveSocket(), transcribe: { _ in "never used" }, speak: { _ in })
        try live.start()
        live.handle(.ready)
        mic.onChunk?(PCMChunker.littleEndian([Int16](repeating: 100, count: 2400)))
        let got: (Int, String) = await withCheckedContinuation { c in
            live.onClip = { pcm, title in c.resume(returning: (pcm.count, title)) }
            live.handle(.handoff(job: " open mail ", unit: 4))
        }
        #expect(got.0 == 4800 && got.1 == "open mail")
        live.stop()
    }

    @Test func pushToTalkMicDoesNotUseVoiceProcessing() {
        #expect(!MicStreamer().voiceProcessing)
        #expect(MicStreamer(voiceProcessing: true).voiceProcessing)
    }

    // MARK: A server with its own voice (Sage-Interaction relay)

    @Test func parsesVoiceAndClear() {
        #expect(LiveTalkEvent.parse(#"{"type":"voice","rate":24000}"#) == .voice(rate: 24000))
        #expect(LiveTalkEvent.parse(#"{"type":"voice"}"#) == .voice(rate: 24000))
        #expect(LiveTalkEvent.parse(#"{"type":"clear"}"#) == .clear)
        #expect(LiveTalkEvent.parse(#"{"type":"voice","rate":5}"#) == nil)
        #expect(LiveTalkEvent.parse(#"{"type":"voice","rate":96000}"#) == nil)
    }

    @Test func binaryFramesAreTheVoiceOnlyAfterTheServerSaysSo() throws {
        let player = FakeVoicePlayer()
        let live = LiveTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in }, player: player)
        try live.start()
        live.received(Data(#"{"type":"ready"}"#.utf8))  // before `voice`: a binary frame is a JSON event
        live.received(Data([1, 0, 2, 0]))                // and garbage is ignored, never played
        #expect(player.played.isEmpty)
        live.handle(.voice(rate: 24000))
        live.received(Data([1, 0, 2, 0]))
        live.received(Data([3, 0]))
        #expect(player.played == [4, 2] && player.rates == [24000, 24000])
        live.stop()
        live.received(Data([1, 0]))  // after stop: nothing more plays
        #expect(player.played == [4, 2])
    }

    @Test func clearAndStopDropTheQueuedVoice() throws {
        let player = FakeVoicePlayer()
        let live = LiveTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in }, player: player)
        try live.start()
        live.handle(.voice(rate: 24000))
        live.handle(.clear)
        #expect(player.flushes == 1)
        live.stop()
        #expect(player.flushes == 2)
    }

    @Test func voiceIsAnnouncedOnceAndIgnoredWithoutAPlayer() async throws {
        let player = FakeVoicePlayer()
        let live = LiveTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in }, player: player)
        try live.start()
        let count = LiveEventCounter()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            live.onVoice = { count.add(); c.resume() }
            live.handle(.voice(rate: 24000))
        }
        live.handle(.voice(rate: 24000))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(count.value == 1)
        live.stop()

        // No player (an app build without one): the voice event changes nothing.
        let plain = LiveTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), transcribe: { _ in nil }, speak: { _ in })
        try plain.start()
        plain.onVoice = { Issue.record("onVoice without a player") }
        plain.handle(.voice(rate: 24000))
        plain.received(Data([1, 0]))
        try await Task.sleep(nanoseconds: 50_000_000)
        plain.stop()
    }

    @Test func resultSaysWhenTheTaskWasOnlyAnAnswer() {
        #expect(LiveTalk.resultMessage(ok: true, text: "Tokyo.", card: true) == #"{"card":true,"ok":true,"text":"Tokyo.","type":"result"}"#)
        #expect(LiveTalk.resultMessage(ok: true, text: "Done.", card: false) == #"{"ok":true,"text":"Done.","type":"result"}"#)
    }

    @Test func pcmBecomesOneFloatBuffer() throws {
        let f = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false))
        let buf = try #require(MicStreamer.floatBuffer(PCMChunker.littleEndian([0, 16384, -32768]), format: f))
        #expect(buf.frameLength == 3)
        let p = try #require(buf.floatChannelData?[0])
        #expect(p[0] == 0 && p[1] == 0.5 && p[2] == -1)
        #expect(MicStreamer.floatBuffer(Data([7]), format: f) == nil)
    }
}

/// Records what the voice player was asked to do: no audio hardware.
final class FakeVoicePlayer: LiveVoicePlaying, @unchecked Sendable {
    private let lock = NSLock()
    private var _played: [Int] = []
    private var _rates: [Int] = []
    private var _flushes = 0
    var played: [Int] { lock.withLock { _played } }
    var rates: [Int] { lock.withLock { _rates } }
    var flushes: Int { lock.withLock { _flushes } }
    func playVoice(_ pcm: Data, rate: Int) { lock.withLock { _played.append(pcm.count); _rates.append(rate) } }
    func flushVoice() { lock.withLock { _flushes += 1 } }
    var echoCancelsVoice: Bool { true }
}

final class LiveEventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
}
