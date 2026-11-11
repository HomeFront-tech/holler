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
        lock.lock(); frontmost = bundle; excludedApps = excluded; lock.unlock()
    }
    /// While Holler types into the box itself, its own keystrokes (posted with no modifiers) overwrite what the
    /// system reports as held, so the lost-release check below would see "Fn up" and end the hold. It stands down.
    func setTyping(_ value: Bool) { lock.lock(); typing = value; lock.unlock() }
    func setLastExists(_ value: Bool) { lock.lock(); lastExists = value; lock.unlock() }
    func completed() { _ = handle(.completed) }
    private func handle(_ event: HotkeyMachine.Event) -> Bool {
        lock.lock()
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
    /// A hold normally ends with Fn's release event. If that event is lost (secure keyboard entry switched on
    /// mid-hold, the tap disabled), the microphone would stay open until the next Fn press. So while a hold runs,
    /// look at the real keyboard twice a second, and only if the keyboard was seen reporting Fn down to begin with:
    /// a keyboard that never reports it must not end holds early.
    private func watchRelease() {
        guard fnPhysicallyDown() else { return }
        var misses = 0
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0) { timer in
            self.lock.lock(); let holding = self.machine.state == .holding, typing = self.typing; self.lock.unlock()
            guard holding else { CFRunLoopTimerInvalidate(timer); return }
            misses = typing || self.fnPhysicallyDown() ? 0 : misses + 1
            guard misses >= 2 else { return }
            CFRunLoopTimerInvalidate(timer)
            Log.event("Fn release was missed; finishing")
            _ = self.handle(.fn(down: false))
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
            let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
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
                let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let swallow: Bool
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
