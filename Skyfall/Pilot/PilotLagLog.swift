import AppKit
import Darwin
import Foundation

/// Times opening and closing Pilot and muting and unmuting the mic, to find where the lag is.
/// In developer mode, each one becomes a block in ~/Library/Logs/Skyfall/Lag.log:
///
/// - how long after the key or click it began (from the event's own time),
/// - every step, at its time since the start and how long it took,
/// - how long the main thread was held before the screen could change, and when it was next free,
/// - what loads in the background afterwards (speech engines, screen capture, first mic sound),
/// - every time the main thread froze for over 40 ms in the 4 s after, and how busy Skyfall was.
///
/// Debugging only: it changes nothing Pilot does. Writing happens once the 4 s are up, off the
/// main thread.
@MainActor
enum PilotLagLog {
    private final class Trace {
        let what: String
        let start: TimeInterval
        let cpuAtStart: Double
        var lines: [String] = []
        var last: TimeInterval
        var stalls: [(at: TimeInterval, ms: Double)] = []
        var written = false

        init(what: String, start: TimeInterval) {
            self.what = what
            self.start = start
            self.last = start
            self.cpuAtStart = PilotLagLog.cpuSeconds()
        }
    }

    private static var current: Trace?
    private static let window: TimeInterval = 4
    /// The shortcut's last press or release, by the system's clock (seconds since start-up).
    private static var shortcutAt: (time: TimeInterval, down: Bool)?

    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Skyfall/Lag.log")

    /// The shortcut's event, as it came in, before it waits for the main thread.
    static func shortcut(at time: TimeInterval, down: Bool) {
        shortcutAt = (time, down)
    }

    /// Starts timing something. Anything still being timed is written out first, cut short.
    static func begin(_ what: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let current {
            current.lines.append("  (cut short: \(what) came next)")
            finish(current)
        }
        // Only timed in developer mode: otherwise nothing is written down.
        guard SkyfallDeveloper.isOn else { return }
        let trace = Trace(what: what, start: now)
        current = trace
        trace.lines.append(trigger(now: now))
        watchStalls(trace)
    }

    /// A step done off the main thread: timed now, written down once the main thread is free.
    nonisolated static func note(_ name: String) {
        let at = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { MainActor.assumeIsolated { step(name, at: at) } }
    }

    /// A step done. Its time is since the start, and how long since the step before.
    static func step(_ name: String, at time: TimeInterval? = nil) {
        guard let trace = current else { return }
        let now = time ?? ProcessInfo.processInfo.systemUptime
        trace.lines.append(String(format: "%7.0f ms  %@  (+%.0f ms)", (now - trace.start) * 1000, name, (now - trace.last) * 1000))
        trace.last = now
    }

    /// The function the user's action called has returned: the screen can change from here. Also
    /// notes when the main thread is next free, which is when the change can be drawn.
    static func returned() {
        guard let trace = current else { return }
        step("returned (main thread held \(Int((ProcessInfo.processInfo.systemUptime - trace.start) * 1000)) ms)")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard current === trace else { return }
                step("main thread free again")
            }
        }
    }

    // MARK: Internals

    private static func trigger(now: TimeInterval) -> String {
        // The newer of the shortcut and the app's last key or click is what started it.
        let event = NSApp.currentEvent.flatMap { $0.type != .appKitDefined && $0.type != .systemDefined ? $0 : nil }
        let shortcutIsNewer = shortcutAt.map { short in event.map { short.time > $0.timestamp } ?? true } ?? false
        if !shortcutIsNewer, let event, now - event.timestamp < 3 {
            return String(format: "%7.0f ms  %@ (the %@ was %.0f ms before this started)", 0.0, "start", name(of: event.type), (now - event.timestamp) * 1000)
        }
        if let shortcutAt, now - shortcutAt.time < 3 {
            return String(format: "%7.0f ms  %@ (the shortcut went %@ %.0f ms before this started)", 0.0, "start", shortcutAt.down ? "down" : "up", (now - shortcutAt.time) * 1000)
        }
        return String(format: "%7.0f ms  start (no key or click found that started it)", 0.0)
    }

    private static func name(of type: NSEvent.EventType) -> String {
        switch type {
        case .leftMouseDown: "mouse press"
        case .leftMouseUp: "click (mouse up)"
        case .keyDown: "key press"
        case .keyUp: "key release"
        case .rightMouseUp, .rightMouseDown: "right click"
        default: "event \(type.rawValue)"
        }
    }

    /// Checks every 8 ms whether the main thread came back late, for 4 s, then writes the block.
    private static func watchStalls(_ trace: Trace) {
        Task { @MainActor in
            var last = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - trace.start < window {
                try? await Task.sleep(for: .milliseconds(8))
                let now = ProcessInfo.processInfo.systemUptime
                let gap = (now - last) * 1000
                if gap > 40 { trace.stalls.append((last - trace.start, gap)) }
                last = now
            }
            finish(trace)
        }
    }

    private static func finish(_ trace: Trace) {
        if current === trace { current = nil }
        guard !trace.written else { return }
        trace.written = true
        let elapsed = ProcessInfo.processInfo.systemUptime - trace.start
        let cpu = (cpuSeconds() - trace.cpuAtStart) / max(elapsed, 0.001) * 100
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.colon))
        let build = Bundle.main.infoDictionary?["SkyfallBuild"] as? String ?? ""
        var text = "\n== \(trace.what) · \(stamp)\(build.isEmpty ? "" : " · \(build)")\n"
        text += trace.lines.joined(separator: "\n") + "\n"
        if trace.stalls.isEmpty {
            text += "  Main thread: never froze over 40 ms in the \(Int(window)) s after.\n"
        } else {
            text += "  Main thread froze (over 40 ms) in the \(Int(window)) s after:\n"
            for stall in trace.stalls {
                text += String(format: "    at %.0f ms for %.0f ms\n", stall.at * 1000, stall.ms)
            }
        }
        text += String(format: "  Skyfall used %.0f%% of a core over those %.1f s.\n", cpu, elapsed)
        let file = file
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? Data(text.utf8).write(to: file)
            }
        }
    }

    /// CPU time this process has used, all threads, in seconds.
    nonisolated static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }
}
