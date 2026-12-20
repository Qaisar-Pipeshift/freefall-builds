import CoreGraphics
import Foundation
import Testing
@testable import FreefallClient

/// Live talk straight to a vLLM-Omni duplex model (Sage-Interaction): no network, no audio hardware.
@Suite struct DuplexTalkTests {
    static func pcm(level: Double, ms: Int = 40) -> Data {
        let n = LiveTalkURL.sampleRate * ms / 1000
        let amp = Int16(max(1, min(32767, pow(10, level / 20) * 32768 * 1.414)))
        return PCMChunker.littleEndian((0..<n).map { $0 % 2 == 0 ? amp : -amp })
    }

    static func image(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    static func events(_ socket: FakeLiveSocket) -> [[String: Any]] {
        socket.texts.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    @Test func realtimeAddressesAreDuplex() throws {
        let a = try #require(LiveTalkURL.validate("wss://host.example.com/v1/realtime"))
        #expect(LiveTalkURL.isDuplex(a))
        #expect(LiveTalkURL.duplexEndpoint(a)?.absoluteString == "wss://host.example.com/v1/realtime?duplex=1&autostart=0")
        #expect(LiveTalkURL.isDuplex(try #require(LiveTalkURL.validate("wss://h/v1/duplex/"))))
        #expect(!LiveTalkURL.isDuplex(try #require(LiveTalkURL.validate("wss://h/"))))
    }

    @Test func sessionKeepsTheModelsOwnPromptAndTool() throws {
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(DuplexTalk.sessionUpdate().utf8)) as? [String: Any])
        let s = try #require(obj["session"] as? [String: Any])
        #expect(obj["type"] as? String == "session.update")
        #expect(s["instructions"] == nil)  // instructions would replace the model's own listen/speak/delegate prompt
        #expect(s["sample_rate_hz"] as? Int == 24000 && s["input_audio_format"] as? String == "pcm16")
        #expect(s["turn_detection"] is NSNull)
        let extra = try #require(s["extra_body"] as? [String: Any])
        #expect(extra["auto_response"] as? Bool == true)
        #expect((extra["realtime_tools"] as? [[String: Any]])?.first?["name"] as? String == "delegate")
    }

    @Test func stackingMatchesTheOfficialGrid() {
        let wide = CGSize(width: 896, height: 560)
        #expect({ let g = FrameStack.grid([wide, wide, wide, wide], cellW: 896, cellH: 560); return g.rows == 2 && g.cols == 2 }())
        #expect({ let g = FrameStack.grid([wide], cellW: 896, cellH: 560); return g.rows == 1 && g.cols == 1 }())
        #expect({ let g = FrameStack.grid([wide, wide], cellW: 896, cellH: 560); return g.rows == 2 && g.cols == 1 }())  // landscape stacks vertically
        let tall = CGSize(width: 400, height: 900)
        #expect({ let g = FrameStack.grid([tall, tall], cellW: 400, cellH: 900); return g.rows == 1 && g.cols == 2 }())
        #expect({ let g = FrameStack.grid([wide, wide, wide, wide, wide], cellW: 896, cellH: 560); return g.rows == 1 && g.cols == 5 }())
        let comp = FrameStack.composite([Self.image(896, 560), Self.image(896, 560)])
        #expect(comp?.width == 896 && comp?.height == 560 * 2 + 6)
        #expect(FrameStack.composite([]) == nil)
    }

    @Test func decodedFramesAreScaledToTheModelSize() throws {
        let jpeg = try #require(FrameStack.jpeg(Self.image(1600, 1000), quality: 0.7))
        let img = try #require(FrameStack.decode(jpeg, maxEdge: DuplexTalk.frameEdge))
        #expect(max(img.width, img.height) == DuplexTalk.frameEdge)
    }

    @Test func speechFollowsTheRoomNotAFixedLevel() {
        var g = SpeechGate()
        for _ in 0..<50 { #expect(g.feed(level: -50, seconds: 0.04, voicePlaying: false) == nil) }  // a noisy room
        #expect(g.floor > -52 && g.floor < -48)
        #expect(g.feed(level: -30, seconds: 0.04, voicePlaying: false) == nil)
        #expect(g.feed(level: -30, seconds: 0.04, voicePlaying: false) == nil)
        #expect(g.feed(level: -30, seconds: 0.04, voicePlaying: false) == .started)
        var ended: SpeechGate.Event?
        for _ in 0..<20 { if let e = g.feed(level: -50, seconds: 0.04, voicePlaying: false) { ended = e } }
        #expect(ended == .stopped)
        // While the voice plays the bar is higher: an echo 15 dB over the floor is not the user.
        var echo = SpeechGate()
        for _ in 0..<50 { _ = echo.feed(level: -50, seconds: 0.04, voicePlaying: false) }
        var started = false
        for _ in 0..<10 { if echo.feed(level: -35, seconds: 0.04, voicePlaying: true) == .started { started = true } }
        #expect(!started)
        #expect(SpeechGate.level(Data(count: 1920)) == -120)
    }

    @Test func echoOfTheVoiceNeverCountsAsTheUser() {
        var g = SpeechGate()
        for _ in 0..<25 { _ = g.feed(level: -60, seconds: 0.04, voicePlaying: false) }  // a quiet room
        // No echo cancelling: the voice comes back loud (-30 dB), steadily. It never starts "speech".
        var started = false
        for _ in 0..<50 { if g.feed(level: -30, seconds: 0.04, voicePlaying: true) == .started { started = true } }
        #expect(!started && (g.echo ?? -120) > -33)
        // The user, 15 dB over that echo, does.
        var cut = false
        for _ in 0..<5 { if g.feed(level: -15, seconds: 0.04, voicePlaying: true) == .started { cut = true } }
        #expect(cut)
    }

    @Test func whileTheVoicePlaysTheModelHearsSilence() throws {
        let mic = FakeLiveMic(), socket = FakeLiveSocket()
        let live = DuplexTalk(mic: mic, socket: socket, player: FakeVoicePlayer())
        try live.start()
        live.handle(Data(#"{"type":"session.created","session":{}}"#.utf8))
        for _ in 0..<25 { mic.onChunk?(Self.pcm(level: -60)) }
        live.drain()
        let voice = Data(count: 96000).base64EncodedString()  // 2 s of voice
        live.handle(Data(#"{"type":"response.output_audio.delta","delta":"\#(voice)"}"#.utf8))
        let before = Self.events(socket).count
        for _ in 0..<10 { mic.onChunk?(Self.pcm(level: -35)) }  // its echo
        live.drain()
        let sent = Self.events(socket).dropFirst(before).compactMap { $0["audio"] as? String }
        #expect(sent.count == 10)
        #expect(sent.allSatisfy { Data(base64Encoded: $0) == Data(count: 1920) })  // silence, not the echo
        live.stop()
    }

    @Test func micAndScreenFlowOnlyAfterTheSessionStarts() throws {
        let mic = FakeLiveMic(), socket = FakeLiveSocket(), player = FakeVoicePlayer()
        let live = DuplexTalk(mic: mic, socket: socket, player: player)
        try live.start()
        #expect(Self.events(socket).first?["type"] as? String == "session.update")
        mic.onChunk?(Self.pcm(level: -60))
        live.drain()
        #expect(Self.events(socket).count == 1)  // nothing before session.created
        live.handle(Data(#"{"type":"session.created","session":{"audio":{"output":{"format":{"rate":24000}}}}}"#.utf8))
        live.queueFrame(try #require(FrameStack.jpeg(Self.image(1440, 900), quality: 0.7)))
        live.drain()  // one frame in work at a time: a frame that would wait behind it is skipped
        live.queueFrame(try #require(FrameStack.jpeg(Self.image(1440, 900), quality: 0.7)))
        live.drain()
        for _ in 0..<25 { mic.onChunk?(Self.pcm(level: -60)) }  // one second
        live.drain()
        let appends = Self.events(socket).filter { $0["type"] as? String == "input_audio_buffer.append" }
        #expect(appends.count == 25)
        #expect(appends.dropLast().allSatisfy { $0["video_frames"] == nil })
        let frames = try #require(appends.last?["video_frames"] as? [String])
        #expect(frames.count == 2)  // the base frame and the composite of the earlier frame of that second
        live.stop()
    }

    @Test func aFrameArrivingWhileOneIsInWorkIsSkipped() throws {
        let live = DuplexTalk(mic: FakeLiveMic(), socket: FakeLiveSocket(), player: FakeVoicePlayer())
        try live.start()
        live.handle(Data(#"{"type":"session.created","session":{}}"#.utf8))
        let jpeg = try #require(FrameStack.jpeg(Self.image(1440, 900), quality: 0.7))
        for _ in 0..<20 { live.queueFrame(jpeg) }  // a burst: audio must not wait behind 20 decodes
        live.drain()
        live.queueFrame(jpeg)  // once the work is done, frames are taken again
        live.drain()
        live.stop()
    }

    @Test func voicePlaysAndTheUserCutsIn() throws {
        let mic = FakeLiveMic(), socket = FakeLiveSocket(), player = FakeVoicePlayer()
        let live = DuplexTalk(mic: mic, socket: socket, player: player)
        try live.start()
        live.handle(Data(#"{"type":"session.created","session":{}}"#.utf8))
        for _ in 0..<50 { mic.onChunk?(Self.pcm(level: -60)) }  // the room
        live.drain()
        let voice = Data(count: 48000).base64EncodedString()  // 1 s of 24 kHz voice
        live.handle(Data(#"{"type":"response.output_audio.delta","delta":"\#(voice)"}"#.utf8))
        #expect(player.played == [48000] && player.rates == [24000])
        for _ in 0..<10 { mic.onChunk?(Self.pcm(level: -60)) }  // the first moments of the reply: its echo is measured
        for _ in 0..<5 { mic.onChunk?(Self.pcm(level: -15)) }  // the user speaks over it
        live.drain()
        #expect(Self.events(socket).contains { $0["type"] as? String == "barge_in" })
        #expect(player.flushes >= 1)
        live.stop()
    }

    @Test func audioOfACutAnswerIsDroppedWhenItArrives() throws {
        let mic = FakeLiveMic(), socket = FakeLiveSocket(), player = FakeVoicePlayer()
        let live = DuplexTalk(mic: mic, socket: socket, player: player)
        try live.start()
        live.handle(Data(#"{"type":"session.created","session":{}}"#.utf8))
        live.handle(Data(#"{"type":"response.created","response":{"id":"r1"}}"#.utf8))
        let voice = Data(count: 4800).base64EncodedString()
        live.handle(Data(#"{"type":"response.output_audio.delta","response_id":"r1","delta":"\#(voice)"}"#.utf8))
        live.handle(Data(#"{"type":"response.done","response":{"id":"r1","status":"cancelled"}}"#.utf8))
        live.handle(Data(#"{"type":"response.output_audio.delta","response_id":"r1","delta":"\#(voice)"}"#.utf8))  // late
        #expect(player.played == [4800])
        live.handle(Data(#"{"type":"response.created","response":{"id":"r2"}}"#.utf8))
        live.handle(Data(#"{"type":"response.output_audio.delta","response_id":"r2","delta":"\#(voice)"}"#.utf8))
        #expect(player.played == [4800, 4800])
        live.stop()
    }

    @Test func eachTurnGoesToThePlannerAndDelegatesGetTheResult() async throws {
        let mic = FakeLiveMic(), socket = FakeLiveSocket()
        let live = DuplexTalk(mic: mic, socket: socket, player: FakeVoicePlayer())
        try live.start()
        live.handle(Data(#"{"type":"session.created","session":{}}"#.utf8))
        for _ in 0..<30 { mic.onChunk?(Self.pcm(level: -60)) }
        for _ in 0..<20 { mic.onChunk?(Self.pcm(level: -20)) }  // "open notes"
        for _ in 0..<20 { mic.onChunk?(Self.pcm(level: -60)) }  // and they stop
        live.drain()
        let got: (Int, String) = await withCheckedContinuation { c in
            live.onClip = { pcm, title in c.resume(returning: (pcm.count, title)) }
            live.handle(Data(#"{"type":"response.function_call_arguments.done","call_id":"call_1","arguments":"{\"query\":\"Open Notes\"}"}"#.utf8))
        }
        #expect(got.0 > 0 && got.1 == "Open Notes")
        live.sendResult(ok: true, text: "Opened Notes.", card: false)
        let out = Self.events(socket).last { $0["type"] as? String == "conversation.item.create" }
        let item = try #require(out?["item"] as? [String: Any])
        #expect(item["call_id"] as? String == "call_1" && item["output"] as? String == "Opened Notes.")
        live.sendResult(ok: true, text: "again", card: false)  // no call waiting: nothing more is sent
        #expect(Self.events(socket).filter { $0["type"] as? String == "conversation.item.create" }.count == 1)
        live.stop()
    }
}
