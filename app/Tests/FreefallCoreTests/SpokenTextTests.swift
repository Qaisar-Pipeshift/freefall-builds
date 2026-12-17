import Testing
@testable import FreefallCore

struct SpokenTextTests {
    @Test func marksForTheEyeAreNotRead() {
        #expect(SpokenText.plain("## Steps\n1. Open **Settings**\n2. Click `Network`\n\n---\n- Done!") ==
            "Steps. 1. Open Settings. 2. Click Network. Done!")
        #expect(SpokenText.plain("  \n***\n") == "")
        #expect(SpokenText.plain("Yes.") == "Yes.")
    }

    @Test func aLongAnswerStopsAtAWholeSentence() {
        let long = Array(repeating: "This is one sentence.", count: 60).joined(separator: " ")
        let spoken = SpokenText.plain(long)
        #expect(spoken.count <= SpokenText.maxCharacters && spoken.hasSuffix("sentence."))
        let endless = Array(repeating: "word", count: 400).joined(separator: " ")
        #expect(SpokenText.plain(endless).hasSuffix("word.") && SpokenText.plain(endless).count <= SpokenText.maxCharacters + 1)
    }
}
