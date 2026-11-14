import Foundation

// No timers or platform calls here: the tap supplies monotonic timestamps and ticks.
struct HotkeyMachine {
    enum State: Equatable { case idle, pending, holding, handsFree, finishing }
    enum Action: Equatable { case prepare, start, abort, finish, cancel, pasteLast }
    enum Event {
        case fn(down: Bool)
        /// The mouse button chosen to stand in for Fn (off unless the owner picks one).
        case mouse(down: Bool)
        case keyDown(code: UInt16, command: Bool, control: Bool)
        case keyUp(code: UInt16)
        case tick
        case completed
        case reset(fnDown: Bool)
    }
    struct Decision {
        var actions: [Action] = []
        var swallow = false
    }

    private(set) var state: State = .idle
    /// Fn or the talk button is held: either one is "the trigger", and the rest of the machine cannot tell them apart.
    private(set) var fnDown = false
    private var keyHeld = false
    private var mouseHeld = false
    // The talk button went down in an app that keeps Fn for itself: that click, down and up, belongs to the app.
    private var mousePassing = false
    private var pendingSince: TimeInterval = 0
    private var ignoredFn = false
    private var finishingFnChord = false
    // Fn pressed again while the previous dictation is still being typed in: when Fn went down, if it is still a
    // candidate hold. Without this the press was dropped and the whole next sentence went nowhere.
    private var queuedSince: TimeInterval?
    private var swallowed: Set<UInt16> = []
    static let holdThreshold: TimeInterval = 0.25
    /// When a pending press turns into a hold (meaningful only while `state == .pending`).
    var holdDue: TimeInterval { pendingSince + Self.holdThreshold }

    mutating func handle(_ event: Event, now: TimeInterval,
                         frontmostBundleID: String? = nil,
                         hasLastText: Bool = false,
                         excludedApps: Set<String> = []) -> Decision {
        var result = Decision()
        switch event {
        case .fn(let held), .mouse(let held):
            // Only keyCode 63 flagsChanged and the chosen mouse button are translated to these events by the adapter.
            if case .mouse = event {
                if held {
                    mousePassing = frontmostBundleID.map { excludedApps.contains($0) } ?? false
                    if !mousePassing { mouseHeld = true }
                } else if !mousePassing { mouseHeld = false }
                if mousePassing { if !held { mousePassing = false }; return result }
                // Unlike Fn, the button's own clicks are kept from the app in front (no Back in a browser).
                result.swallow = true
            } else { keyHeld = held }
            let down = keyHeld || mouseHeld
            // Repeated modifier notifications must not restart pending or finish twice.
            guard down != fnDown else { return result }
            fnDown = down
            if down {
                ignoredFn = frontmostBundleID.map { excludedApps.contains($0) } ?? false
                if ignoredFn { return result }
                switch state {
                case .idle:
                    state = .pending; pendingSince = now
                    result.actions = [.prepare]
                case .handsFree:
                    state = .finishing; finishingFnChord = true
                    result.actions = [.finish]
                case .finishing: queuedSince = now
                default: break
                }
            } else {
                finishingFnChord = false; queuedSince = nil
                if ignoredFn { ignoredFn = false; return result }
                switch state {
                case .pending: state = .idle; result.actions = [.abort]
                case .holding: state = .finishing; result.actions = [.finish]
                default: break
                }
            }
            // flagsChanged always passes (the adapter never swallows it), including Fn releases after a swallowed chord.
        case .keyDown(let code, let command, let control):
            if swallowed.contains(code) { result.swallow = true; return result }
            queuedSince = nil // Fn+key, not a hold
            if code == 9 && command && control && hasLastText {
                if state == .pending { state = .idle; result.actions.append(.abort) }
                result.actions.append(.pasteLast)
                result.swallow = true
            } else if state == .pending {
                if code == 49 {
                    state = .handsFree; result.actions = [.start]; result.swallow = true
                } else {
                    state = .idle; result.actions = [.abort]
                }
            } else if (state == .holding || state == .handsFree) && code == 53 {
                state = .idle; result.actions = [.cancel]; result.swallow = true
            } else if state == .holding && fnDown && code == 49 {
                state = .handsFree; result.swallow = true
            } else if state == .finishing && finishingFnChord && code == 49 {
                // Finishing happens on Fn down; still consume the Space of Fn+Space.
                result.swallow = true
            }
            if result.swallow { swallowed.insert(code) }
        case .keyUp(let code):
            result.swallow = swallowed.remove(code) != nil
        case .tick:
            if state == .pending && now - pendingSince >= Self.holdThreshold {
                state = .holding; result.actions = [.start]
            }
        case .completed:
            state = .idle
            finishingFnChord = false
            if let since = queuedSince, fnDown {
                // The queued press becomes this dictation; a hold that is already long enough starts at once.
                pendingSince = since
                if now - since >= Self.holdThreshold { state = .holding; result.actions = [.prepare, .start] }
                else { state = .pending; result.actions = [.prepare] }
            }
            queuedSince = nil
        case .reset(let down):
            state = .idle; fnDown = down; keyHeld = down; mouseHeld = false; mousePassing = false
            ignoredFn = false; finishingFnChord = false; swallowed.removeAll()
            queuedSince = nil
        }
        return result
    }
}
