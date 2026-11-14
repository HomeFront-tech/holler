import AppKit
import ApplicationServices

final class Hotkeys {
    static let syntheticTag: Int64 = 0x484F4C4C // "HOLL": marks keystrokes Holler posts itself
    var onAction: (HotkeyMachine.Action) -> Void = { _ in }
    private var machine = HotkeyMachine()
    private let lock = NSLock()
    private var frontmost: String?
    private var excludedApps: Set<String> = []
    private var lastExists = false
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var starting = false
    private var observer: NSObjectProtocol?
    private var generation = 0
    private var releaseWatch: CFRunLoopTimer?
    private var typing = false
    // The mouse button that stands in for Fn, as macOS numbers it (0 left, 1 right, 2 wheel click, 3, 4, ...); -1 = none.
    private var talkButton: Int64 = -1
    private var heldButton: Int64?
    /// `talkMouseButton` counts buttons from 1 the way mouse makers do (3 = wheel click, 4 and 5 = the usual thumb
    /// buttons). Left and right click (1 and 2) can never be taken.
    static func talkButtonSetting() -> Int {
        let number = UserDefaults.standard.integer(forKey: "talkMouseButton")
        return (3...32).contains(number) ? number : 0
    }
    init() {
        refreshFrontmost()
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshFrontmost()
        }
    }
    private func refreshFrontmost() {
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let excluded = Set(UserDefaults.standard.stringArray(forKey: "fnExcludedApps") ?? [])
        let button = Int64(Self.talkButtonSetting()) - 1
        lock.lock(); frontmost = bundle; excludedApps = excluded; talkButton = button; lock.unlock()
    }
    /// Whether this click belongs to the talk button. A release counts only if its press did, so changing the
    /// setting mid-hold cannot leave the button "held" for good.
    private func isTalkButton(_ number: Int64, down: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if down {
            guard number == talkButton else { return false }
            heldButton = number; return true
        }
        guard heldButton == number else { return false }
        heldButton = nil; return true
    }
    /// While Holler types into the box itself, its own keystrokes (posted with no modifiers) overwrite what the
    /// system reports as held, so the lost-release check below would see "Fn up" and end the hold. It stands down.
    func setTyping(_ value: Bool) { lock.lock(); typing = value; lock.unlock() }
    func setLastExists(_ value: Bool) { lock.lock(); lastExists = value; lock.unlock() }
    func completed() { _ = handle(.completed) }
    private func handle(_ event: HotkeyMachine.Event) -> Bool {
        lock.lock()
        if case .reset = event { heldButton = nil }
        let now = ProcessInfo.processInfo.systemUptime
        let result = machine.handle(event, now: now, frontmostBundleID: frontmost, hasLastText: lastExists, excludedApps: excludedApps)
        let due = machine.state == .pending ? machine.holdDue : nil
        let holding = machine.state == .holding
        // Hand the actions over before letting go of the lock: events arrive on the tap thread and on the main
        // thread (completed), and the app must see their actions in the order the machine decided them.
        for action in result.actions { DispatchQueue.main.async { self.onAction(action) } }
        lock.unlock()
        var ticked = false
        if case .tick = event { ticked = true }
        // Only a pending hold needs a timer; idle costs no polling wakeups. A tick that arrives a hair early (or a
        // stale one from an earlier press) re-arms, so a hold can never be left waiting for a tick that won't come.
        if let due, ticked || result.actions.contains(.prepare) {
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + max(0.002, due - now), 0, 0, 0) { _ in _ = self.handle(.tick) }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
        }
        if holding, result.actions.contains(.start) { watchRelease() }
        return result.swallow
    }
    private func fnPhysicallyDown() -> Bool { CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn) }
    /// The talk button as the mouse itself reports it; Holler swallowing its clicks does not change this.
    private func talkButtonPhysicallyDown() -> Bool {
        lock.lock(); let held = heldButton; lock.unlock()
        guard let held, let button = CGMouseButton(rawValue: UInt32(held)) else { return false }
        return CGEventSource.buttonState(.hidSystemState, button: button)
    }
    private func triggerPhysicallyDown() -> Bool { fnPhysicallyDown() || talkButtonPhysicallyDown() }
    /// A hold normally ends with the release event of Fn (or the talk button). If that event is lost (secure
    /// keyboard entry switched on mid-hold, the tap disabled), the microphone would stay open until the next press.
    /// So while a hold runs, look at the real keyboard and mouse twice a second, and only if they were seen reporting
    /// the trigger down to begin with: a keyboard that never reports it must not end holds early.
    private func watchRelease() {
        guard triggerPhysicallyDown() else { return }
        var misses = 0
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0) { timer in
            self.lock.lock(); let holding = self.machine.state == .holding, typing = self.typing; self.lock.unlock()
            guard holding else { CFRunLoopTimerInvalidate(timer); return }
            misses = typing || self.triggerPhysicallyDown() ? 0 : misses + 1
            guard misses >= 2 else { return }
            CFRunLoopTimerInvalidate(timer)
            Log.event("Fn release was missed; finishing")
            self.lock.lock(); self.heldButton = nil; self.lock.unlock()
            _ = self.handle(.fn(down: false)); _ = self.handle(.mouse(down: false))
        }
        lock.lock(); let previous = releaseWatch; releaseWatch = timer; lock.unlock()
        if let previous { CFRunLoopTimerInvalidate(previous) }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
    }
    /// Called by the app every couple of seconds.
    func checkHealth() {
        lock.lock(); let port = tap; lock.unlock()
        guard let port else { return }
        if !AXIsProcessTrusted() {
            // An active tap left behind after Accessibility is taken away can stall the keyboard for every app.
            Log.event("Accessibility switched off; event tap removed")
            stop(); _ = handle(.reset(fnDown: false)); onAction(.cancel)
        } else if !CGEvent.tapIsEnabled(tap: port) {
            // The disabled notice normally arrives in the callback; this catches one that never did.
            _ = handle(.reset(fnDown: fnPhysicallyDown())); onAction(.cancel)
            CGEvent.tapEnable(tap: port, enable: true)
            Log.event("event tap found disabled; re-enabled")
        }
    }
    @discardableResult func start() -> Bool {
        lock.lock()
        if tap != nil || starting { let ready = tap != nil; lock.unlock(); return ready }
        lock.unlock()
        // An active (filtering) session tap and posting Cmd+V both come with Accessibility; Input Monitoring is only
        // needed for listen-only taps, so don't block on it.
        guard AXIsProcessTrusted() else { return false }
        lock.lock(); starting = true; generation += 1; let gen = generation; lock.unlock()
        Thread.detachNewThread { [self] in
            // An active tap must have its own run loop; UI or speech work cannot stall key delivery.
            // Only extra-button clicks are asked for from the mouse: moves, drags, left and right click never come here.
            let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    // A release may have been lost while disabled; cancel before accepting another hold.
                    // Events were lost while disabled: resync Fn with the real keyboard and forget swallow pairs.
                    _ = owner.handle(.reset(fnDown: CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)))
                    DispatchQueue.main.async { owner.onAction(.cancel) }
                    if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    Log.event("event tap re-enabled")
                    return Unmanaged.passUnretained(event)
                }
                if event.getIntegerValueField(.eventSourceUserData) == Hotkeys.syntheticTag { return Unmanaged.passUnretained(event) }
                let swallow: Bool
                if type == .otherMouseDown || type == .otherMouseUp {
                    let down = type == .otherMouseDown
                    guard owner.isTalkButton(event.getIntegerValueField(.mouseEventButtonNumber), down: down) else { return Unmanaged.passUnretained(event) }
                    return owner.handle(.mouse(down: down)) ? nil : Unmanaged.passUnretained(event)
                }
                let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                switch type {
                case .flagsChanged where code == 63:
                    swallow = owner.handle(.fn(down: event.flags.contains(.maskSecondaryFn)))
                case .keyDown:
                    swallow = owner.handle(.keyDown(code: code, command: event.flags.contains(.maskCommand), control: event.flags.contains(.maskControl)))
                case .keyUp: swallow = owner.handle(.keyUp(code: code))
                default: swallow = false
                }
                return swallow && type != .flagsChanged ? nil : Unmanaged.passUnretained(event)
            }
            guard let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
                // Listen-only diagnoses permission differences, but cannot implement swallowed shortcuts.
                if let probe = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                    eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) {
                    CFMachPortInvalidate(probe); Log.event("only listen-only event tap available")
                }
                lock.lock(); starting = false; lock.unlock(); return
            }
            let loop = CFRunLoopGetCurrent()
            lock.lock()
            guard generation == gen else { starting = false; lock.unlock(); CFMachPortInvalidate(created); return }
            tap = created; runLoop = loop; starting = false; lock.unlock()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: created, enable: true)
            Log.event("event tap ready")
            CFRunLoopRun()
            CFMachPortInvalidate(created)
            lock.lock(); tap = nil; runLoop = nil; lock.unlock()
        }
        return false
    }
    func stop() {
        lock.lock(); generation += 1; let loop = runLoop; lock.unlock()
        if let loop { CFRunLoopStop(loop) }
    }
}
