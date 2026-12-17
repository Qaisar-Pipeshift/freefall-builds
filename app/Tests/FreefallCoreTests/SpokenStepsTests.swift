import Testing
@testable import FreefallCore

@Suite struct SpokenStepsTests {
    @Test func itSaysWhereItGoesAndNothingPrivate() {
        #expect(SpokenSteps.start("open \"Slack\"") == "Opening Slack.")
        #expect(SpokenSteps.start("open \"https://example.com/a?token=1\"") == "Opening it.")
        #expect(SpokenSteps.start("type \"my secret\"") == nil)
        #expect(SpokenSteps.start("click 10 10") == nil)
    }

    @Test func itAsksInPlainWords() {
        #expect(SpokenSteps.question("press return (the focused element is unknown)") == "Can I send this?")
        #expect(SpokenSteps.question("press #4 (button \"Delete\")") == "Can I delete this?")
        #expect(SpokenSteps.question("click 1 2") == "Is this step OK?")
    }

    @Test func itSaysHowItEnded() {
        #expect(SpokenSteps.end(state: "done", note: "Sent the message to Priya.") == "Sent the message to Priya.")
        #expect(SpokenSteps.end(state: "done", note: "verified complete by step_done (p=0.97)") == "Done.")
        #expect(SpokenSteps.end(state: "stopped", note: "Task stopped") == nil)
        #expect(SpokenSteps.end(state: "stopped", note: "Task stopped: the press step needed your OK and did not get it") == "I did not get your OK, so I stopped.")
        #expect(SpokenSteps.end(state: "stopped", note: "Not verified: Sent it") == "I am not sure that worked. Please check.")
    }
}
