import CoreVideo
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Background mode, the app worked in behind the user's windows: frames show that app alone, at its place on
/// the display, and say so. (2026-12-20 Herdr run: shown only the user's front window, the planner pressed
/// cmd+grave and cmd+m to look behind it and minimised the user's window.) Synthetic frames and a fake filter
/// switch: no real capture, window or permission is used.
@Suite struct BackgroundViewTests {
    let me: pid_t = 1, editor: pid_t = 10, herdr: pid_t = 20, safari: pid_t = 30

    @Test func theAppWorkedInIsShownAloneOnlyWhileAnotherAppCoversIt() {
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 2, planning: false, front: editor, frontAtAction: editor, me: me) == herdr)
        // In front itself: the whole display shows it anyway.
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 2, planning: false, front: herdr, frontAtAction: herdr, me: me) == nil)
        // Freefall's own window in front covers nothing the brain sees.
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 2, planning: false, front: me, frontAtAction: editor, me: me) == herdr)
        #expect(ClientSession.shownApp(lastPID: nil, actedAgo: 2, planning: true, front: editor, frontAtAction: editor, me: me) == nil)
    }

    @Test func followsTheUserAndOutlastsLongWaitsOnlyWhileATaskRuns() {
        // The user brought Safari forward since: their screen again.
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 2, planning: true, front: safari, frontAtAction: editor, me: me) == nil)
        // A long wait inside a running task keeps the view; after the task, 30 s without an action ends it.
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 45, planning: true, front: editor, frontAtAction: editor, me: me) == herdr)
        #expect(ClientSession.shownApp(lastPID: herdr, actedAgo: 45, planning: false, front: editor, frontAtAction: editor, me: me) == nil)
    }

    @Test func frameMetaNamesTheAppShown() throws {
        let alone = FrameMeta(seq: 1, width: 2, height: 2, display: 1, scale: 2, changedRect: nil, app: "Herdr")
        #expect(String(decoding: try JSONEncoder().encode(alone), as: UTF8.self).contains("\"app\":\"Herdr\""))
        let whole = FrameMeta(seq: 1, width: 2, height: 2, display: 1, scale: 2, changedRect: nil)
        #expect(!String(decoding: try JSONEncoder().encode(whole), as: UTF8.self).contains("\"app\""))
    }

    final class Box: @unchecked Sendable {
        var frames: [CapturedFrame] = []
        var requests: [ScreenCapturer.ShownApp?] = []
        var pending: ((Bool) -> Void)?
    }

    func capturer() -> (ScreenCapturer, Box) {
        let box = Box()
        var options = CaptureOptions()
        options.mode = .screen
        let c = ScreenCapturer(options: options, clock: SessionClock()) { box.frames.append($0) }
        c.display = SecureFieldMaskTests.area
        c.fullDisplay = SecureFieldMaskTests.area
        c.secureFields = { _ in .mask([]) }
        c.snapshot = { _, _ in }
        c.canShowOne = true
        c.applyShown = { app, done in
            box.requests.append(app)
            box.pending = { ok in done(ok, nil) }
        }
        return (c, box)
    }

    func frame(_ c: ScreenCapturer, displayTime: UInt64? = nil) throws {
        c.lastSent = -10  // the heartbeat is due, so an unchanged picture still goes out
        c.process(try SecureFieldMaskTests.white(), status: nil, displayTime: displayTime, captured: nil)
    }

    func drain(_ c: ScreenCapturer) { c.queue.sync {} }

    @Test func framesTakenAfterTheSwitchShowTheAppAloneAndSaySo() throws {
        let (c, box) = capturer()
        let herdr = ScreenCapturer.ShownApp(pid: 20, name: "Herdr")
        c.queue.sync { try? frame(c) }
        #expect(box.frames.count == 1 && box.frames[0].app == nil && box.frames[0].meta.app == nil)

        c.showOnly(herdr)
        drain(c)
        #expect(box.requests == [herdr])
        c.queue.sync { try? frame(c) }  // the switch is not live yet: dropped
        #expect(box.frames.count == 1)
        c.showOnly(herdr)  // asked again meanwhile: one switch only
        drain(c)
        #expect(box.requests == [herdr])

        let before = mach_absolute_time()
        let answer = try #require(box.pending)
        answer(true)
        drain(c)
        c.queue.sync { try? frame(c, displayTime: before) }  // captured before the switch was live: dropped
        #expect(box.frames.count == 1)
        c.queue.sync { try? frame(c, displayTime: mach_absolute_time()) }
        #expect(box.frames.count == 2 && box.frames[1].app == "Herdr" && box.frames[1].appPID == 20)
        #expect(box.frames[1].meta.app == "Herdr" && box.frames[1].display == SecureFieldMaskTests.area)  // same place

        c.showOnly(nil)
        drain(c)
        #expect(box.requests == [herdr, nil])
        let answerBack = try #require(box.pending)
        answerBack(true)
        drain(c)
        c.queue.sync { try? frame(c, displayTime: mach_absolute_time()) }
        #expect(box.frames.count == 3 && box.frames[2].app == nil)
    }

    @Test func aFailedSwitchKeepsTheViewAndIsTriedAgainLater() throws {
        let (c, box) = capturer()
        let herdr = ScreenCapturer.ShownApp(pid: 20, name: "Herdr")
        c.showOnly(herdr)
        drain(c)
        let answer = try #require(box.pending)
        answer(false)
        drain(c)
        c.queue.sync { try? frame(c) }
        #expect(box.frames.count == 1 && box.frames[0].app == nil)  // still the whole display, and labelled so
        c.queue.sync { c.quietTick() }  // under 2 s later: not yet
        #expect(box.requests.count == 1)
        c.queue.sync {
            c.shownFailedAt = -10
            c.quietTick()
        }
        #expect(box.requests == [herdr, herdr])
    }

    @Test func aTargetAppCaptureNeverSwitches() {
        let (c, box) = capturer()
        c.canShowOne = false  // Private mode or a target app: only that app, always
        c.showOnly(ScreenCapturer.ShownApp(pid: 20, name: "Herdr"))
        drain(c)
        #expect(box.requests.isEmpty)
    }

    @Test func aDrawingLayerChangeRebuildsTheWholeDisplayFilterInTurn() {
        let (c, box) = capturer()
        let herdr = ScreenCapturer.ShownApp(pid: 20, name: "Herdr")
        c.queue.sync {
            c.wholeDirty = true
            c.switchShownIfDue()
        }
        #expect(box.requests.count == 1 && box.requests[0] == nil)  // the whole display, built again
        let rebuilt = box.pending
        rebuilt?(true)
        drain(c)
        c.showOnly(herdr)
        drain(c)
        let toHerdr = box.pending
        c.queue.sync {
            c.wholeDirty = true  // the drawing layer changed while switching to Herdr
            c.switchShownIfDue()
        }
        #expect(box.requests == [nil, herdr])  // never a whole-display filter over the single app
        toHerdr?(true)
        drain(c)
        #expect(box.requests == [nil, herdr])  // still Herdr: the rebuild waits for the whole display
        c.showOnly(nil)
        drain(c)
        #expect(box.requests == [nil, herdr, nil])
        let back = box.pending
        back?(true)
        drain(c)
        c.queue.sync { c.switchShownIfDue() }
        #expect(box.requests.count == 3)  // built with the current layer: nothing left to do
    }
}
