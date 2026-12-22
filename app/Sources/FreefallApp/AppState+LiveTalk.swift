import FreefallClient
import FreefallCore
import Foundation

/// Live talk (beta): start and stop, and what the app does with its events.
/// Nothing here runs unless the user turned it on in Settings > Voice and
/// pressed Start in the popover.
extension AppState {
    static let liveTalkTokenAccount = "LIVE_TALK_TOKEN"

    /// The typed address when it is a valid ws:// or wss:// one.
    var liveTalkAddress: URL? { LiveTalkURL.validate(liveTalkURL) }

    /// No address: live talk with Freefall's own brain. An address must be a valid ws:// or wss:// one.
    var liveTalkUsesOwnBrain: Bool { liveTalkURL.trimmingCharacters(in: .whitespaces).isEmpty }
    var canStartLiveTalk: Bool { liveTalkUsesOwnBrain || liveTalkAddress != nil }

    /// The popover's Start / Stop.
    func toggleLiveTalk() {
        if liveTalk != nil { stopLiveTalk(.user) } else { startLiveTalk() }
    }

    func startLiveTalk() {
        guard liveTalkOn, liveTalk == nil else { return }
        // A vLLM-Omni realtime address (…/v1/realtime) is a duplex model spoken to
        // directly; any other address is a Live talk relay (…/live).
        // No address: live talk with Freefall's own brain (it listens, talks and acts). An address is a voice
        // model server: vLLM-Omni realtime (…/v1/realtime) or a Live talk relay (…/live).
        let local = liveTalkUsesOwnBrain
        guard canStartLiveTalk else {
            notify(CompanionNotice(short: "Live talk: set a ws:// address",
                                   full: "Live talk needs a ws:// or wss:// address (Settings > Voice)."), state: .error)
            return
        }
        // A denied microphone records silence: say so instead of showing Live.
        if let problem = checkReadiness(for: .spoken) {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            return
        }
        let token = local ? nil : KeychainStore.read(account: Self.liveTalkTokenAccount)
        let mic = MicStreamer(voiceProcessing: true)  // echo cancelling: the voice plays while the mic is open
        mic.deviceID = chosenMicrophone
        var voice = speechSettings
        voice.enabled = true  // live talk is itself the opt-in: the model's replies are spoken
        liveTalkVoice = Speech.make(voice, openAIKey: speechKey)
        let live: LiveTalkSession
        if local {
            liveTalkLocal = true
            liveTalkSink = nil  // set once the microphone runs, and only if this Mac echo-cancels there (below)
            speechChanged()  // Freefall's voice on: the planner's say lines are the conversation
            // Whatever voice the session speaks with at that moment (a settings change or reconnect swaps it).
            let output = AudioOutput.Cached()  // headphones: the user can talk over the voice
            let saysHeadphones = liveTalkHeadphones  // the user's own word for it (Settings > Voice)
            // The user can talk over the voice when it cannot reach the microphone: headphones, or echo cancelling
            // that hears it (it plays on the microphone's engine and the Mac accepted voice processing there).
            let one = LocalLiveTalk(mic: mic, voiceSpeaking: { ActiveVoice.shared.isSpeaking },
                                    stopVoice: { ActiveVoice.shared.stop() },
                                    voiceStaysOutOfMic: { saysHeadphones || output() || (mic.echoCancelsVoice && ActiveVoice.shared.plays(through: mic)) })
            one.isBusy = { [weak self] in self?.session?.isPlanning ?? false }  // a silent long task keeps it open
            one.onLog = { m in LiveTalkLog.write(m) }  // a file the user can open (NSLog alone was out of reach)
            one.onStatus = { [weak self, weak one] line in
                guard let self, let one, self.liveTalk === one else { return }
                // Without echo cancelling the user must speak up over the speakers' voice: say so where they look.
                self.liveTalkDetail = (mic.echoCancelsVoice || saysHeadphones || output()) ? line : line + " · on speakers"
            }
            live = one
        } else if let base = liveTalkAddress, LiveTalkURL.isDuplex(base), let url = LiveTalkURL.duplexEndpoint(base) {
            let socket = URLSessionLiveSocket(url: url, token: token)
            // Straight to the model: microphone, live screen and its voice on one socket.
            let duplex = DuplexTalk(mic: mic, socket: socket, player: mic)
            duplex.onLog = { [weak self] m in DispatchQueue.main.async { self?.session?.events.log(m) } }
            duplex.onStatus = { [weak self, weak duplex] line in
                guard let self, let duplex, self.liveTalk === duplex else { return }
                self.liveTalkDetail = line  // the popover's live line: "speaking · screen ✓"
            }
            live = duplex
        } else if let base = liveTalkAddress, let url = LiveTalkURL.endpoint(base) {
            let socket = URLSessionLiveSocket(url: url, token: token)
            live = LiveTalk(mic: mic, socket: socket,
                            transcribe: { _ in nil },  // unused: onClip sends the audio to the brain
                            speak: { [weak self] text in self?.liveTalkVoice?.speak(text) },
                            player: mic)  // a server with its own voice plays through the echo-cancelled engine
        } else {
            return
        }
        // The live screen: the frames the capture already makes for the brain (hidden apps and Private mode apply).
        session?.onScreenFrame = { [weak live] jpeg in live?.queueFrame(jpeg) }
        live.onReady = { [weak self, weak live] in
            guard let self, let live, self.liveTalk === live else { return }
            self.liveTalkDetail = "Listening"
        }
        live.onVoice = { [weak self, weak live] in
            guard let self, let live, self.liveTalk === live else { return }
            self.liveTalkServerVoice = true
            self.speechChanged()  // Freefall's own voice goes quiet: the server answers aloud
        }
        live.onRequest = { [weak self, weak live] text in
            guard let self, let live, self.liveTalk === live else { return }
            self.liveTalkAwaiting = true
            self.ask(text)
        }
        live.onClip = { [weak self, weak live] pcm, title in
            guard let self, let live, self.liveTalk === live else { return }
            self.liveTalkAwaiting = true
            self.sendLiveTalkClip(pcm, title: title, converse: self.liveTalkLocal)
        }
        live.onStopped = { [weak self, weak live] reason in
            guard let self, let live, self.liveTalk === live else { return }
            self.endLiveTalk(reason)
        }
        liveTalk = live
        liveTalkActive = true
        liveTalkDetail = "Connecting"
        do { try live.start() } catch {
            liveTalk = nil
            session?.onScreenFrame = nil
            if liveTalkLocal {
                liveTalkLocal = false
                liveTalkSink = nil
                speechChanged()
            }
            liveTalkActive = false
            liveTalkDetail = nil
            liveTalkVoice = nil
            overlay.model.showError("Microphone unavailable")
            notify(CompanionNotice(short: "Microphone unavailable",
                                   full: "Live talk could not start the microphone: \(error.localizedDescription)"), state: .error)
            return
        }
        overlay.model.restingState = .listening  // back to Listening after each answer
        if liveTalkLocal && mic.echoCancelsVoice {
            // Its voice plays where echo cancelling hears it, so the user can talk over it on speakers. Without
            // echo cancelling it stays on its own player: on the microphone's fallback engine it could sit queued
            // and live talk, thinking it still spoke, heard no one (2026-12-21).
            liveTalkSink = mic
            speechChanged()
        }
        let out = AudioOutput.current()
        let canTalkOver = liveTalkHeadphones || out.isHeadphones || mic.echoCancelsVoice
        if liveTalkLocal {
            LiveTalkLog.write("live talk: output \(out.description); headphones setting \(liveTalkHeadphones ? "on" : "off"); "
                + "talk over the voice: \(canTalkOver ? "yes" : "by speaking up (no echo cancelling)")")
        }
        if liveTalkLocal && !canTalkOver {  // only where it matters: on headphones echo cancelling is not needed
            let why = mic.voiceProblem ?? "voice processing not available"
            notify(CompanionNotice(short: "Live talk: no echo cancelling",
                                   full: "This Mac did not turn on echo cancelling (\(why)). On speakers, speak up to cut in over Freefall's voice, or press Esc. Using headphones? Turn on Settings > Voice > I use headphones, and talk over it any time."),
                   state: .error)
        }
        if liveTalkLocal {
            // Which kind of conversation this Mac gives, and why: the first thing to read when it misbehaves.
            LiveTalkLog.write(mic.echoCancelsVoice
                ? "live talk: echo cancelling on (\(mic.echoVia ?? "")): you can talk over Freefall's voice"
                : "live talk: echo cancelling off (\(mic.voiceProblem ?? "voice processing not available")): "
                    + "on speakers speak up to cut in; with headphones you can talk over it")
        }
        overlay.model.set(state: .listening)
    }

    /// The words of a job reach the brain exactly as a push to talk does: the
    /// clip goes through the speech-to-text chosen in Settings (the brain
    /// transcribes it and starts the task). Without a brain or audio, the
    /// server's short title is asked instead.
    func sendLiveTalkClip(_ pcm: Data, title: String, converse: Bool = false) {
        // As push to talk starts: a borrowed dry run ends, and a Stop or Escape
        // pressed for an earlier task no longer blocks input. Without this every
        // command of a live talk task came back mode_unavailable after any Stop
        // (user report 2026-12-18: open failed on step 1).
        leaveDryRun()
        guard let s = session, !pcm.isEmpty else {
            if !title.isEmpty { ask(title) }
            return
        }
        s.resumeInput()
        s.beginTalk()
        let piece = LiveTalkURL.sampleRate / 10 * 2  // 100 ms of 16-bit samples, like the microphone sends
        var i = pcm.startIndex
        while i < pcm.endIndex {
            let end = min(i + piece, pcm.endIndex)
            audioSeq &+= 1
            s.sendAudio(pcm.subdata(in: i..<end), seq: audioSeq)
            i = end
        }
        s.endAudio(liveTalk: true, converse: converse)  // live talk mode; one brain: it answers aloud too
    }

    /// The user (or the setting) ends it: the interface updates at once.
    func stopLiveTalk(_ reason: LiveTalkStop = .user) {
        guard let live = liveTalk else { return }
        live.stop(reason)
        endLiveTalk(reason)
    }

    /// Idempotent: the session is over, whoever ended it.
    func endLiveTalk(_ reason: LiveTalkStop) {
        guard liveTalk != nil else { return }
        liveTalk = nil
        session?.onScreenFrame = nil
        liveTalkActive = false
        liveTalkDetail = nil
        liveTalkAwaiting = false
        overlay.model.restingState = .idle
        liveTalkVoice?.stop()
        liveTalkVoice = nil
        if liveTalkServerVoice || liveTalkLocal {
            liveTalkServerVoice = false
            liveTalkLocal = false
            liveTalkSink = nil
            speechChanged()  // Freefall's own voice back as Settings say
        }
        if overlay.model.state == .listening { overlay.model.set(state: taskIsRunning ? .working : .idle) }
        if let short = reason.shortMessage, let full = reason.message {
            notify(CompanionNotice(short: short, full: full), state: .error)
        }
    }

    /// A task ended: tell the server how, in one line (what the app shows).
    func liveTalkTaskEnded(_ t: TaskUpdated) {
        guard liveTalkAwaiting, let live = liveTalk else { return }
        liveTalkAwaiting = false
        let ok = t.state == "done" && !answerIsProblem
        let said = [t.notes?.last, answer, t.title].lazy.compactMap { $0 }.first { !$0.isEmpty } ?? ""
        live.sendResult(ok: ok, text: said, card: !(answer ?? "").isEmpty)
    }
}
