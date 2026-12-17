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

    state.liveTalkOn = true
    state.liveTalkURL = "wss://gander.example.com/"
    #expect(store.bool(forKey: "liveTalkOn"))
    let again = AppState(store: store)
    #expect(again.liveTalkOn && again.liveTalkURL == "wss://gander.example.com/")
    #expect(again.liveTalkAddress != nil)
    again.stopLiveTalk(.user)  // nothing running: a no-op
    #expect(again.liveTalk == nil)
}
