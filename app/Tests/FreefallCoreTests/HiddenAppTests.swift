import Foundation
import Testing
@testable import FreefallCore

struct HiddenAppTests {
    @Test func passwordManagersAreHiddenUntilTheUserSaysOtherwise() throws {
        let d = try #require(UserDefaults(suiteName: "ai.freefall.hidden-apps-tests"))
        d.removePersistentDomain(forName: "ai.freefall.hidden-apps-tests")
        #expect(HiddenApp.load(from: d).map(\.id).contains("com.1password.1password"))
        HiddenApp.save([], to: d)  // the user removed them all: that stays
        #expect(HiddenApp.load(from: d).isEmpty)
        let bank = HiddenApp(id: "com.bank.app", name: "Bank")
        HiddenApp.save([bank], to: d)
        #expect(HiddenApp.load(from: d) == [bank])
    }

    @Test func matchingIgnoresCaseAndUnknownApps() {
        #expect(HiddenApp.hides("COM.Bank.App", in: ["com.bank.app"]))
        #expect(HiddenApp.hides("com.bank.app.helper", in: ["com.bank.app"]))
        #expect(!HiddenApp.hides("com.bank.apple", in: ["com.bank.app"]))
        #expect(!HiddenApp.hides(nil, in: ["com.bank.app"]))
        #expect(!HiddenApp.hides("com.bank.app", in: []))
    }
}
