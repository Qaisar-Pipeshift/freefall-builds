import Foundation
import Testing
@testable import FreefallCore

/// "Copy a report" carries live talk's own lines: which devices, levels and echo cancelling it had (2026-12-22: the
/// report showed only that echo cancelling failed, not with which microphone and output).
@Suite struct LiveTalkReportTests {
    static let facts = DiagnosticReport.Facts(
        appVersion: "0.3.0", macOS: "26", macModel: "Mac", mode: "background", captureMode: "screen",
        provider: "Custom", model: "m", modelKey: "saved", brain: "connected",
        permissions: InputReadiness.Permissions(screenRecording: true, accessibility: true, microphone: .allowed))

    @Test func theReportCarriesLiveTalksOwnLines() {
        let log = """
        2026-12-22T18:00:00+05:30 live talk: output MacBook Pro Speakers (built-in): speakers; headphones setting off
        2026-12-22T18:00:01+05:30 live talk: echo cancelling off (chosen mic first: com.apple.coreaudio.avfaudio -10875; mic USB Mic 48000 Hz 1 ch, output MacBook Pro Speakers 48000 Hz 2 ch)
        something else entirely
        """
        let kept = DiagnosticReport.safeLines(log, secrets: [], home: "/Users/x")
        #expect(kept.lines.count == 2 && kept.left == 1)
        #expect(kept.lines[1].contains("-10875") && kept.lines[1].contains("USB Mic"))
        // The brain's own live talk lines too; a sound it heard is blanked.
        let brain = DiagnosticReport.safeLines("live talk: only a sound ('嗯。'); nothing started", secrets: [])
        #expect(brain.lines == ["live talk: only a sound ('…'); nothing started"])
    }

    @Test func theReportKeepsOnlyTheNewestLiveTalkLines() {
        let log = (0..<100).map { "2026-12-22T18:00:00+05:30 live talk: \($0) s: room -60 dB" }.joined(separator: "\n")
        let text = DiagnosticReport.text(Self.facts, logs: [(DiagnosticReport.liveTalkLog, log)], secrets: [])
        #expect(text.contains("--- live-talk.log: 60 lines kept, 40 left out ---"))
        #expect(text.contains("live talk: 99 s") && !text.contains("live talk: 39 s"))
    }
}
