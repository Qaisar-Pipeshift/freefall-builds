import Foundation

/// The few words Freefall says while it works: short, and never the text it
/// types or reads on screen.
public enum SpokenSteps {
    /// Only what takes the user somewhere else is worth a word.
    public static func start(_ line: String) -> String? {
        let l = line.trimmingCharacters(in: .whitespaces)
        guard l.hasPrefix("open \""), l.hasSuffix("\""), l.count > 7 else { return nil }
        let name = String(l.dropFirst(6).dropLast())
        guard name.count <= 40, !name.contains("/"), !name.contains("\\") else { return "Opening it." }
        return "Opening \(name)."
    }

    public static func question(_ summary: String) -> String {
        let s = summary.lowercased()
        if s.hasPrefix("press return") || s.contains("send") { return "Can I send this?" }
        if s.contains("delete") || s.contains("remove") || s.contains("trash") { return "Can I delete this?" }
        return "Is this step OK?"
    }

    /// nil: nothing worth saying (the user stopped it themselves).
    public static func end(state: String, note: String?) -> String? {
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if state == "done" {
            if note.isEmpty || note.hasPrefix("verified complete") { return "Done." }
            return SpokenText.plain(note)
        }
        if note.isEmpty || note == "Task stopped" || note.hasPrefix("Stopped by you") || note.hasPrefix("Stopped: you") { return nil }
        if note.contains("needed your OK") { return "I did not get your OK, so I stopped." }
        if note.hasPrefix("Dry run") { return "That was only the plan. Nothing was done." }
        if note.hasPrefix("Not verified") { return "I am not sure that worked. Please check." }
        return "I could not finish that."
    }
}
