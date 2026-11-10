import Foundation
import CoreAudio

func audioValue<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = initial, size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}
private func setAudio<T>(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, value: T) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var value = value
    return withUnsafePointer(to: &value) { AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0) } == noErr
}
private func audioProcesses() -> [AudioProcess]? {
    // Public process objects include browser helper processes, unlike Now Playing alone.
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let system = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return nil }
    var processes: [AudioProcess] = []
    for id in ids {
        guard let pid = audioValue(id, kAudioProcessPropertyPID, initial: pid_t(0)),
              let input = audioValue(id, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)),
              let output = audioValue(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) else { return nil }
        let bundle: CFString? = audioValue(id, kAudioProcessPropertyBundleID, initial: Optional<CFString>.none) ?? nil
        var buffer = [CChar](repeating: 0, count: 4096)
        let name = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? (String(cString: buffer) as NSString).lastPathComponent : nil
        processes.append(AudioProcess(pid: pid, bundleID: bundle as String?, runningOutput: output != 0, runningInput: input != 0, name: name))
    }
    return processes
}
enum ToolResult: Equatable { case success(Data), failed, timedOut }
/// Runs a helper tool and returns what it printed. The output is drained while the tool runs: a tool that prints
/// more than a pipe holds (64 KB) would otherwise block on the full pipe and never exit.
func runTool(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> ToolResult {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments; process.standardOutput = pipe
    process.standardInput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return .failed }
    var output = Data()
    let drained = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        output = pipe.fileHandleForReading.readDataToEndOfFile(); drained.signal()
    }
    let deadline = Date().addingTimeInterval(timeout)
    let read = drained.wait(timeout: .now() + timeout) == .success
    // The deadline covers the tool itself too: one that closes its output and then hangs must not hold us up.
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    if !read || process.isRunning {
        process.terminate()
        let grace = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.005) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) } // ignored SIGTERM
        _ = drained.wait(timeout: .now() + 0.5)
        return .timedOut
    }
    return process.terminationStatus == 0 ? .success(output) : .failed
}
final class Media {
    private let queue = DispatchQueue(label: "holler.media")
    private var generation = 0
    private var paused: MediaSnapshot?
    private var mutedDevice: AudioObjectID?
    private var oldVolume: Float32?
    private var missingLogged = false
    private var plainGet = false
    private func command(_ arguments: String...) -> Data? {
        guard let executable = Media.tool() else {
            if !missingLogged { Log.event("media-control missing"); missingLogged = true }; return nil
        }
        switch runTool(executable, arguments, timeout: 1) {
        case .success(let data): return data
        case .timedOut: Log.event("media-control timeout"); return nil
        case .failed: return nil
        }
    }
    static func tool() -> String? {
        ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    private func nowPlaying() -> Data? {
        // Without artwork the answer is a few hundred bytes instead of several hundred KB of base64. And a plain
        // `get` pretends nothing is playing when the media has no title (a QuickTime file, some web video).
        if !plainGet, let data = command("get", "--no-artwork", "--allow-missing-title") { return data }
        // An older media-control doesn't know those options; remember that and ask the plain way.
        guard let data = command("get") else { return nil }
        if !plainGet { plainGet = true; Log.event("media-control is an older version; using plain get") }
        return data
    }
    private func snapshot() -> MediaSnapshot? {
        guard let data = nowPlaying(), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let playing = json["playing"] as? Bool else { return nil }
        return MediaSnapshot(playing: playing, bundleID: json["bundleIdentifier"] as? String,
                             pid: (json["processIdentifier"] as? NSNumber)?.int32Value)
    }
    func start(pause: Bool, mute: Bool) {
        let checkAt = DispatchTime.now() + 0.35
        queue.async {
            self.generation += 1; let gen = self.generation
            if pause, let current = self.snapshot(), MediaPlan.shouldPause(current, enabled: pause), self.command("pause") != nil {
                self.paused = current; Log.event("paused Now Playing")
            }
            self.queue.asyncAfter(deadline: checkAt) {
                guard self.generation == gen, mute, let processes = audioProcesses(),
                      let device = audioValue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0)), device != 0 else { return }
                let muted = audioValue(device, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, initial: UInt32(0))
                let volume = audioValue(device, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, initial: Float32(0))
                guard MediaPlan.shouldMute(processes: processes, ownPID: getpid(), paused: self.paused,
                    alreadyMuted: muted == 1 || volume == 0, enabled: mute,
                    listeners: Set(UserDefaults.standard.stringArray(forKey: "micListeners") ?? [])) else { return }
                if muted != nil, setAudio(device, kAudioDevicePropertyMute, value: UInt32(1)) {
                    self.mutedDevice = device; self.oldVolume = nil
                } else if let volume, setAudio(device, kAudioDevicePropertyVolumeScalar, value: Float32(0)) {
                    self.mutedDevice = device; self.oldVolume = volume
                }
                if let device = self.mutedDevice {
                    // Remember across a crash so the next launch can give the sound back (see restoreAfterCrash).
                    UserDefaults.standard.set(["device": Int(device), "volume": Double(self.oldVolume ?? -1)], forKey: "mutedByHoller")
                    Log.event("muted residual output")
                }
            }
        }
    }
    // If Holler died while it had the sound muted, lift that mute on the next launch.
    func restoreAfterCrash() {
        guard let saved = UserDefaults.standard.dictionary(forKey: "mutedByHoller"),
              let device = (saved["device"] as? NSNumber)?.uint32Value else { return }
        queue.async {
            self.mutedDevice = AudioObjectID(device)
            let volume = (saved["volume"] as? NSNumber)?.floatValue ?? -1
            self.oldVolume = volume >= 0 ? Float32(volume) : nil
            Log.event("restoring mute left by a previous run")
        }
        finish()
    }
    /// `viaRunLoop`: deliver the completion as a main run-loop block instead of a main-queue dispatch. Quitting needs
    /// this: AppKit's terminate waits in a nested event loop, and if terminate was itself called from a main-queue
    /// block, the serial main queue can't run our completion until terminate returns - a deadlock.
    func finish(viaRunLoop: Bool = false, _ completion: @escaping () -> Void = {}) {
        queue.async {
            self.generation += 1
            // Restore the original device, even if the default changed. Preserve later user volume changes.
            var restored = true
            if let device = self.mutedDevice {
                if let volume = self.oldVolume {
                    if audioValue(device, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, initial: Float32(-1)) == 0 {
                        if !setAudio(device, kAudioDevicePropertyVolumeScalar, value: volume) { Log.event("volume restore failed"); restored = false }
                    }
                } else if !setAudio(device, kAudioDevicePropertyMute, value: UInt32(0)) { Log.event("unmute failed"); restored = false }
            }
            self.mutedDevice = nil; self.oldVolume = nil
            // A failed restore keeps the note, so the next launch (or the next dictation's finish) tries again.
            if restored { UserDefaults.standard.removeObject(forKey: "mutedByHoller") }
            if let paused = self.paused, let current = self.snapshot(), MediaPlan.shouldResume(paused: paused, current: current) {
                _ = self.command("play"); Log.event("resumed Now Playing")
            }
            self.paused = nil
            if viaRunLoop {
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, completion)
                CFRunLoopWakeUp(CFRunLoopGetMain())
            } else {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }
}
