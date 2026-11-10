import Foundation

struct MediaSnapshot: Equatable {
    var playing: Bool
    var bundleID: String?
    var pid: Int32?
}

struct AudioProcess {
    var pid: Int32
    var bundleID: String?
    var runningOutput: Bool
    var runningInput: Bool
    /// The executable's file name, for helpers that have no bundle id.
    var name: String? = nil
}

struct MediaPlan {
    static func shouldPause(_ current: MediaSnapshot?, enabled: Bool = true) -> Bool {
        enabled && current?.playing == true
    }

    static func shouldMute(processes: [AudioProcess], ownPID: Int32,
                           paused: MediaSnapshot?, alreadyMuted: Bool,
                           enabled: Bool = true, listeners: Set<String> = []) -> Bool {
        guard enabled && !alreadyMuted else { return false }
        // An always-on listener (a wake-word helper, another assistant's ears) keeps its audio open all day, so it
        // would look like both a call and something playing. The user names those in `micListeners`, by bundle id
        // or executable name, and they are left out of both checks.
        func listens(_ process: AudioProcess) -> Bool {
            [process.bundleID, process.name].contains { $0.map { !$0.isEmpty && listeners.contains($0) } ?? false }
        }
        let other = processes.filter { $0.pid != ownPID && !listens($0) }
        // Input is intentionally checked across all remaining processes: never mute a call.
        guard !other.contains(where: { $0.runningInput }) else { return false }
        return other.contains { process in
            guard process.runningOutput else { return false }
            if let pausedPID = paused?.pid, process.pid == pausedPID { return false }
            if let bundle = paused?.bundleID, !bundle.isEmpty, process.bundleID == bundle { return false }
            return true
        }
    }

    static func shouldResume(paused: MediaSnapshot?, current: MediaSnapshot?) -> Bool {
        guard let paused, paused.playing,
              let bundle = paused.bundleID, !bundle.isEmpty,
              let current, !current.playing, current.bundleID == bundle else { return false }
        // Do not restart a new instance of the same app when both PIDs are known.
        if let old = paused.pid, let now = current.pid, old != now { return false }
        return true
    }
}
