import AppKit
import ApplicationServices

/// Types the words into the text box for real while you talk, so the app wraps and grows the box itself, and
/// rewrites them when Apple changes its mind. Keystrokes only: the clipboard is never touched.
final class LiveTyper {
    private(set) var typed = ""
    private var pid: pid_t = 0
    private var lead = ""
    private(set) var broken = false
    // Keystrokes go out in order, a touch apart: a burst of hundreds at once gets dropped by some apps.
    private let queue = DispatchQueue(label: "holler.live")

    func begin(at target: CaretTarget) {
        typed = ""; pid = target.pid; broken = false
        lead = Spacing.prefix(value: target.value, caretUTF16: target.location)
    }
    /// Returns false once the text can no longer be trusted to be where Holler left it (another app came forward).
    @discardableResult func update(_ text: String) -> Bool {
        guard !broken else { return false }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { broken = true; Log.event("live typing stopped: another app came forward"); return false }
        let wanted = text.isEmpty ? "" : lead + text
        let plan = LivePlan.edit(from: typed, to: wanted)
        typed = wanted
        guard plan.delete > 0 || !plan.insert.isEmpty else { return true }
        queue.async {
            for _ in 0..<plan.delete { Self.key(51); usleep(700) }
            for chunk in LivePlan.chunks(plan.insert) { Self.type(chunk); usleep(1200) }
        }
        return true
    }
    /// Esc: take back what was typed.
    func cancel() { update(""); typed = "" }
    /// Leave what is there (the recogniser failed; the words so far are still yours).
    func stop() { typed = ""; broken = true }

    private static let source = CGEventSource(stateID: .privateState)
    private static func post(_ event: CGEvent?) {
        guard let event else { return }
        // No modifiers, whatever is physically held (Fn is, during a hold), and marked as Holler's own so its
        // key listener lets it through.
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: Hotkeys.syntheticTag)
        event.post(tap: .cghidEventTap)
    }
    private static func key(_ code: CGKeyCode) {
        post(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true))
        post(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false))
    }
    private static func type(_ text: String) {
        let units = Array(text.utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(event)
        }
    }
}
