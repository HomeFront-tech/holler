import AppKit
import AVFoundation
import Speech
import ServiceManagement
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let hotkeys = Hotkeys(), dictation = Dictation(), ghost = Ghost(), inserter = Inserter(), media = Media()
    private let updater = Updater(), live = LiveTyper()
    private var typingLive = false
    private var status: NSStatusItem!
    private var permissionWindow: NSWindow?
    private var permissionLabel: NSTextField?
    private var retry: Timer?
    private var target = CaretTarget(pid: 0)
    private var generation = 0
    private enum Phase { case idle, prepared, recording, finishing }
    private var phase = Phase.idle
    private var recording = false
    // A failure that arrived before the hold was confirmed; shown only if the press turns out to be a real hold,
    // so Fn+arrow on a Mac with no microphone stays silent.
    private var earlyFailure: Dictation.Failure?
    private var terminating = false
    private var termSource: DispatchSourceSignal?
    private let defaults = UserDefaults.standard
    private let seed = """
    # One word or phrase per line for names or jargon Holler should spell correctly.
    # Lines starting with # are ignored.
    # Example: Acme Widgets

    """
    private var wordURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Holler/words.txt") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.enabled = true; Log.event("launch")
        // `kill`/`pkill` (build.sh, logout scripts) should quit politely: unmute, resume audio, restore clipboard.
        signal(SIGTERM, SIG_IGN)
        termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Ask from a run-loop block, not from inside this main-queue handler (see Media.finish(viaRunLoop:)).
        termSource?.setEventHandler { RunLoop.main.perform { NSApp.terminate(nil) } }
        termSource?.resume()
        defaults.register(defaults: ["pauseAudio": true, "muteAudio": true, "sounds": true, "autoUpdate": true, "punctuation": true, "liveTyping": false, "fnExcludedApps": [String](), "micListeners": [String](), "talkMouseButton": 0])
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updater.isIdle = { [weak self] in
            guard let self else { return false }
            return self.phase == .idle && !self.inserter.busy && !self.terminating
        }
        updater.onChange = { [weak self] in self?.menu() }
        icon("mic"); menu()
        updater.start()
        dictation.words = { [weak self] in self?.words() ?? [] }
        dictation.onText = { [weak self] text in
            guard let self else { return }
            if self.typingLive { self.live.update(text) } else { self.ghost.update(text) }
        }
        dictation.punctuation = { UserDefaults.standard.bool(forKey: "punctuation") }
        dictation.onError = { [weak self] in self?.failedSession($0) }
        hotkeys.onAction = { [weak self] in self?.act($0) }
        _ = words()
        media.restoreAfterCrash()
        // Register as a login item once; the menu toggle can undo it.
        if !defaults.bool(forKey: "loginItemSetUp") {
            do { try SMAppService.mainApp.register(); defaults.set(true, forKey: "loginItemSetUp"); Log.event("registered login item") }
            catch { Log.event("login item registration failed") }
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in } }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { permissions() }
        _ = hotkeys.start()
        retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.hotkeys.checkHealth(); _ = self.hotkeys.start(); self.updatePermissionStatus()
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
    }
    private func icon(_ name: String) {
        status.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Holler")
        status.button?.contentTintColor = name == "mic.fill" ? .systemRed : nil
    }
    private func sound(_ name: String) {
        guard defaults.bool(forKey: "sounds"), let sound = NSSound(named: name) else { return }
        sound.volume = 0.18; sound.play()
    }
    private func act(_ action: HotkeyMachine.Action) {
        guard !updater.installing, !terminating else { hotkeys.completed(); return }
        switch action {
        case .prepare:
            generation += 1; phase = .idle; earlyFailure = nil
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                  SFSpeechRecognizer.authorizationStatus() == .authorized else { hotkeys.completed(); permissions(); return }
            phase = .prepared
            dictation.prepare()
        case .start:
            guard phase == .prepared else {
                if let failure = earlyFailure { earlyFailure = nil; hotkeys.completed(); explain(failure, at: Caret.capture()) }
                return
            }
            phase = .recording
            recording = true; target = Caret.capture(); icon("mic.fill")
            typingLive = defaults.bool(forKey: "liveTyping")
            hotkeys.setTyping(typingLive)
            if typingLive { live.begin(at: target) } else { ghost.show(at: target) }
            sound("Tink"); media.start(pause: defaults.bool(forKey: "pauseAudio"), mute: defaults.bool(forKey: "muteAudio"))
            dictation.start(); Log.event("recording started")
        case .abort: phase = .idle; earlyFailure = nil; dictation.cancel()
        case .cancel:
            // The tap also sends cancel when macOS re-enables it; with nothing running that must stay silent.
            guard phase != .idle else { return }
            phase = .idle
            generation += 1; let gen = generation
            dictation.cancel(); inserter.cancel(); ghost.hide(fade: true); recording = false; icon("mic")
            if typingLive { live.cancel(); typingLive = false }
            media.finish { if self.generation == gen { self.sound("Pop") } }
            Log.event("recording cancelled")
        case .finish:
            guard phase == .recording else { return }
            phase = .finishing
            let gen = generation
            recording = false; icon("waveform")
            dictation.finish { [weak self] outcome in
                guard let self, self.generation == gen else { return }
                let text = outcome.text
                if self.typingLive {
                    // The words are already in the box; bring them in line with the final text.
                    self.typingLive = false
                    let landed = self.live.update(text)
                    if !text.isEmpty { self.inserter.remember(text); self.hotkeys.setLastExists(true) }
                    if !landed { self.ghost.notice(Self.pasteFailed, at: self.target) }
                    else if text.isEmpty, outcome.seconds >= 1.5 {
                        self.ghost.notice(outcome.silent ? "No sound is coming from the microphone." : "Didn't catch that.", at: self.target)
                    }
                    Log.event(landed ? "typed live" : "live typing did not finish")
                    self.finishUI(gen); return
                }
                if text.isEmpty {
                    // A long hold that produced nothing deserves a word; a short one was probably a slip.
                    if outcome.seconds >= 1.5 {
                        self.ghost.notice(outcome.silent ? "No sound is coming from the microphone." : "Didn't catch that.", at: self.target)
                    } else { self.ghost.hide() }
                    self.finishUI(gen); return
                }
                self.inserter.remember(text); self.hotkeys.setLastExists(true)
                self.inserter.paste(text, target: self.target) { success in
                    guard self.generation == gen else { return }
                    if success { self.ghost.hide() } else { self.ghost.notice(Self.pasteFailed, at: self.target) }
                    self.finishUI(gen)
                }
            }
        case .pasteLast:
            // A concurrent paste could overwrite an in-flight clipboard promise; keep one insertion at a time.
            guard !inserter.busy, !inserter.lastText.isEmpty else { return }
            let current = Caret.capture()
            inserter.paste(inserter.lastText, target: current) { success in if !success { self.ghost.notice(Self.pasteFailed, at: current) } }
        }
    }
    private func finishUI(_ gen: Int) {
        // Free Fn straight away; the media queue is serial, so a quick next dictation's pause still runs after
        // this resume. The stop click waits until any mute is lifted so it can be heard.
        phase = .idle; icon("mic"); hotkeys.completed()
        media.finish { if self.generation == gen { self.sound("Pop") } }
    }
    private static let pasteFailed = "Couldn't type here. Cmd+Ctrl+V pastes it."
    private func explain(_ failure: Dictation.Failure, at target: CaretTarget) {
        let microphone = failure == .noMicrophone || failure == .microphone
        ghost.notice(microphone ? "Holler can't reach a microphone." : "Dictation isn't available right now.", at: target)
        status.button?.toolTip = "Last problem: \(failure.rawValue). Check Permissions… and that a microphone is connected."
    }
    private func failedSession(_ failure: Dictation.Failure) {
        let early = phase == .prepared
        phase = .idle
        generation += 1
        recording = false; icon("mic")
        if typingLive { live.stop(); typingLive = false }
        if early { earlyFailure = failure; return } // Fn is still deciding between a tap and a hold
        hotkeys.completed(); explain(failure, at: target)
        media.finish()
    }
    @objc private func sleeping() {
        phase = .idle
        generation += 1; dictation.cancel(); inserter.cancel(); ghost.hide(); hotkeys.completed(); recording = false; icon("mic"); media.finish()
        if typingLive { live.stop(); typingLive = false }
    }
    private func menu() {
        let menu = NSMenu()
        if let title = updater.menuTitle {
            let update = NSMenuItem(title: title, action: #selector(installUpdate), keyEquivalent: "")
            update.target = self; menu.addItem(update); menu.addItem(.separator())
        }
        let button = Hotkeys.talkButtonSetting()
        let hold = button > 0 ? "Hold Fn or mouse button \(button) to talk." : "Hold Fn to talk."
        let info = NSMenuItem(title: "\(hold) Fn+Space hands-free. Esc cancels.", action: nil, keyEquivalent: "")
        info.isEnabled = false; menu.addItem(info); menu.addItem(.separator())
        for (title, key) in [("Type into the box as I talk (beta)", "liveTyping"), ("Punctuation and capitals", "punctuation"), ("Pause audio while I talk", "pauseAudio"), ("Mute anything else that's playing", "muteAudio"), ("Sounds", "sounds"), ("Install updates automatically", "autoUpdate")] {
            let item = NSMenuItem(title: title, action: #selector(toggle(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = key; item.state = defaults.bool(forKey: key) ? .on : .off; menu.addItem(item)
        }
        let login = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self; login.state = SMAppService.mainApp.status == .enabled ? .on : .off; menu.addItem(login)
        menu.addItem(.separator())
        for (title, action) in [("Copy last dictation", #selector(copyLast)), ("Check for Updates…", #selector(checkUpdates)), ("Edit word list…", #selector(editWords)), ("Permissions…", #selector(permissions)), ("Quit Holler", #selector(quit))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        status.menu = menu
    }
    @objc private func toggle(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        defaults.set(!defaults.bool(forKey: key), forKey: key); menu()
        if key == "autoUpdate" { updater.settingsChanged() }
    }
    // The menu enables items itself (autoenablesItems), so the two that can be unavailable are decided here.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copyLast) { return !inserter.lastText.isEmpty }
        if item.action == #selector(installUpdate) { return !updater.installing }
        return true
    }
    // For when the text couldn't be typed and Cmd+Ctrl+V isn't handy: an ordinary copy, at your request.
    @objc private func copyLast() {
        guard !inserter.busy, !inserter.lastText.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(inserter.lastText, forType: .string)
    }
    @objc private func checkUpdates() { updater.check() }
    @objc private func installUpdate() { updater.activate() }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { Log.event("login registration failed"); status.button?.toolTip = "Open at login failed. Install Holler in Applications first." }
        menu()
    }
    private func words() -> [String] {
        do {
            if !FileManager.default.fileExists(atPath: wordURL.path) {
                try FileManager.default.createDirectory(at: wordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try seed.write(to: wordURL, atomically: true, encoding: .utf8)
            }
            return try String(contentsOf: wordURL, encoding: .utf8).components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        } catch { Log.event("word list unavailable"); return [] }
    }
    @objc private func editWords() {
        _ = words()
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([wordURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: configuration)
    }
    @objc private func permissions() {
        if permissionWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 490, height: 265), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Holler Permissions"; window.isReleasedWhenClosed = false
            let label = NSTextField(wrappingLabelWithString: "")
            label.frame = NSRect(x: 20, y: 145, width: 450, height: 100); window.contentView?.addSubview(label); permissionLabel = label
            for (index, name) in ["Microphone", "Speech Recognition", "Accessibility", "Input Monitoring"].enumerated() {
                let button = NSButton(title: "Open \(name) Settings", target: self, action: #selector(openPrivacy(_:)))
                button.tag = index; button.frame = NSRect(x: 20, y: 110 - index * 30, width: 450, height: 26); window.contentView?.addSubview(button)
            }
            permissionWindow = window; window.center()
        }
        updatePermissionStatus(); permissionWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func updatePermissionStatus() {
        permissionLabel?.stringValue = "Microphone: \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? "allowed" : "needed")\nSpeech Recognition: \(SFSpeechRecognizer.authorizationStatus() == .authorized ? "allowed" : "needed")\nAccessibility: \(AXIsProcessTrusted() ? "allowed" : "needed")\nInput Monitoring: \(CGPreflightListenEventAccess() ? "allowed" : "needed"). Holler retries automatically."
    }
    @objc private func openPrivacy(_ button: NSButton) {
        let panes = ["Privacy_Microphone", "Privacy_SpeechRecognition", "Privacy_Accessibility", "Privacy_ListenEvent"]
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + panes[button.tag]) { NSWorkspace.shared.open(url) }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateNow }
        terminating = true; updater.stop(); retry?.invalidate(); hotkeys.stop(); generation += 1
        dictation.cancel(); inserter.cancel(); ghost.hide()
        var replied = false
        let reply = { if !replied { replied = true; NSApp.reply(toApplicationShouldTerminate: true) } }
        media.finish(viaRunLoop: true, reply)
        // Backstop: never hang on quit. Timers are run-loop sources, so this fires inside terminate's nested loop.
        let backstop = Timer(timeInterval: 3, repeats: false) { _ in reply() }
        RunLoop.main.add(backstop, forMode: .common)
        return .terminateLater
    }
}
