import Foundation

/// Typing as you talk: what has to change in the text box to turn what Holler typed so far into what Apple hears
/// now. Apple mostly adds words, but now and then it goes back (a full stop lands in an earlier sentence), and then
/// everything after that point is deleted and typed again.
struct LivePlan: Equatable {
    var delete: Int       // backspaces, in characters
    var insert: String

    static func edit(from typed: String, to wanted: String) -> LivePlan {
        var kept = 0
        var a = typed.makeIterator(), b = wanted.makeIterator()
        while let x = a.next(), let y = b.next(), x == y { kept += 1 }
        return LivePlan(delete: typed.count - kept, insert: String(wanted.dropFirst(kept)))
    }
    /// Keystroke events carry at most 20 UTF-16 units reliably; split on character boundaries under that.
    static func chunks(_ text: String, limit: Int = 16) -> [String] {
        var out: [String] = [], current = ""
        for character in text {
            if !current.isEmpty, current.utf16.count + String(character).utf16.count > limit { out.append(current); current = "" }
            current.append(character)
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
