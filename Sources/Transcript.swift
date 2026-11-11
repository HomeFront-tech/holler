import Foundation

struct Transcript {
    private(set) var finalized: [String] = []
    private(set) var volatile = ""
    var text: String { Transcript.join(finalized + [volatile]) }

    mutating func receive(_ text: String, isFinal: Bool) {
        let segment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !segment.isEmpty { finalized.append(segment) }
            volatile = ""
        } else {
            volatile = segment
        }
    }

    /// Puts Apple's pieces back together. With punctuation on, the mark that closes one piece arrives at the start
    /// of the next ("better" / ". I am"), sometimes as a piece of its own and sometimes twice ("." / ". You know"),
    /// and a piece that was cut before its sentence ended starts in lower case. Joining with plain spaces gave
    /// "better . I am" and ". . you know".
    static func join(_ pieces: [String]) -> String {
        let marks = ".,!?;:"
        var out = ""
        for piece in pieces {
            var rest = Substring(piece.trimmingCharacters(in: .whitespacesAndNewlines))
            while let first = rest.first, marks.contains(first) {
                // One closing mark per join: keep the first on offer, and none at the very start.
                if let last = out.last, !marks.contains(last) { out.append(first) }
                rest = rest.dropFirst().drop(while: { $0 == " " })
            }
            guard let first = rest.first else { continue }
            if let last = out.last, ".!?".contains(last), first.isLowercase { rest = first.uppercased() + rest.dropFirst() }
            out += (out.isEmpty ? "" : " ") + rest
        }
        return out
    }
}
