import Foundation

/// A written answer card as it is read aloud: the same words without the
/// marks that only help the eye, and not for minutes on end. The whole answer
/// stays on screen.
public enum SpokenText {
    public static let maxCharacters = 600

    public static func plain(_ card: String, limit: Int = maxCharacters) -> String {
        let lines = card.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n").compactMap { raw -> String? in
            var line = raw.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("#") { line.removeFirst() }
            for mark in ["- ", "* ", "• "] where line.hasPrefix(mark) { line.removeFirst(mark.count) }
            for mark in ["**", "__", "`"] { line = line.replacingOccurrences(of: mark, with: "") }
            line = line.trimmingCharacters(in: .whitespaces)
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            // A heading or a list item has no full stop: without one the voice runs into the next line.
            return line.last.map { ".!?:;…。！？".contains($0) } == true ? line : line + "."
        }
        let text = lines.joined(separator: " ")
        guard text.count > limit else { return text }
        let cut = text.prefix(limit)
        // Up to the last whole sentence, else the last whole word.
        if let end = cut.lastIndex(where: { ".!?。！？".contains($0) }), cut.distance(from: cut.startIndex, to: end) > limit / 3 {
            return String(cut[...end])
        }
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "."
    }
}
