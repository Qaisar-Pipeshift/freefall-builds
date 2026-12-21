import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Live talk is off by default, nothing runs while it is off, and its two
/// settings persist.
@MainActor
@Test func liveTalkIsOffByDefaultAndPersists() {
    let suite = "ai.freefall.app.live-talk-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    #expect(!state.liveTalkOn && !state.liveTalkActive && state.liveTalk == nil)
    #expect(state.liveTalkURL.isEmpty && state.liveTalkAddress == nil)
    state.startLiveTalk()  // setting off: nothing starts
    #expect(state.liveTalk == nil && !state.liveTalkActive)

    // No address is Freefall's own brain: it can start (2026-12-21: the button stayed gray without one).
    #expect(state.canStartLiveTalk && state.liveTalkUsesOwnBrain)
    state.liveTalkURL = "not an address"
    #expect(!state.canStartLiveTalk)  // a typed address must be a valid one

    state.liveTalkOn = true
    state.liveTalkURL = "wss://gander.example.com/"
    #expect(state.canStartLiveTalk && !state.liveTalkUsesOwnBrain)
    #expect(store.bool(forKey: "liveTalkOn"))
    let again = AppState(store: store)
    #expect(again.liveTalkOn && again.liveTalkURL == "wss://gander.example.com/")
    #expect(again.liveTalkAddress != nil)
    again.stopLiveTalk(.user)  // nothing running: a no-op
    #expect(again.liveTalk == nil)
}

/// A live talk job after the user stopped an earlier task (Stop or Escape)
/// must still act: like push to talk, it clears the stop first. Before, every
/// command of such a task came back mode_unavailable (user report 2026-12-18).
@MainActor
@Test func liveTalkJobAfterAStopCanAct() {
    let suite = "ai.freefall.app.live-talk-stop-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    let session = ClientSession(config: SessionConfig())
    state.session = session
    session.userStop()
    #expect(session.stopped)
    state.sendLiveTalkClip(PCMChunker.littleEndian([Int16](repeating: 50, count: 4800)), title: "open Notes")
    #expect(!session.stopped)
}
