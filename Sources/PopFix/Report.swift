import AppKit
import Darwin
import UserNotifications

/// Diagnostics saved at each restart, meant to be attached to an Apple Feedback Assistant report.
/// Nothing is uploaded; the user reviews and submits it.
enum Report {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/PopFix", isDirectory: true)
    static let feedbackAssistant = URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Feedback Assistant.app")

    private static let osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    private static let hwModel: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buf)
    }()

    static func newURL() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return dir.appendingPathComponent("report-\(f.string(from: Date())).txt")
    }

    private static func systemHeader() -> String {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let pressureLabel: String
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            pressureLabel = [1: "normal", 2: "warn", 4: "critical"][level] ?? "\(level)"
        } else {
            pressureLabel = "unknown"
        }
        var load = [Double](repeating: 0, count: 3)
        let loadStr = getloadavg(&load, 3) == 3
            ? String(format: "{ %.2f %.2f %.2f }", load[0], load[1], load[2])
            : "unknown"
        return [
            "macOS: \(osVersion)",
            "model: \(hwModel)",
            "loadavg: \(loadStr)",
            "memory pressure: \(pressureLabel)",
            "top processes by CPU:",
        ].joined(separator: "\n")
    }

    /// Cheap system state. Capture BEFORE restarting so it reflects what the user was hearing.
    static func snapshot() -> String {
        let header = systemHeader()
        let top = run("/bin/ps", ["-Aro", "pid,%cpu,%mem,comm"]).out.split(separator: "\n").prefix(16)
        return header + "\n" + top.joined(separator: "\n")
    }

    /// Captures in-process metrics immediately (<0.1ms) and runs `ps` in the background so the
    /// critical restart path never waits on subprocesses. Call the returned closure when writing.
    static func beginSnapshot() -> () -> String {
        let header = systemHeader()
        let group = DispatchGroup()
        var top = ""
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            top = run("/bin/ps", ["-Aro", "pid,%cpu,%mem,comm"]).out
                .split(separator: "\n").prefix(16).joined(separator: "\n")
            group.leave()
        }
        return {
            _ = group.wait(timeout: .now() + 5)
            return header + "\n" + top
        }
    }

    private static func tally(_ lines: [Substring], pattern: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return "" }
        var counts: [String: Int] = [:]
        for l in lines {
            let s = String(l)
            if let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
               let r = Range(m.range(at: 1), in: s) {
                counts[String(s[r]), default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(8).map { "  \($0.value)x \($0.key)" }.joined(separator: "\n")
    }

    /// Slow (seconds): reads the unified log, so run after the restart.
    static func write(to url: URL, reason: String, count: Int, action: String, snapshot: String) {
        let pred = "process == \"coreaudiod\" AND (eventMessage CONTAINS \"Audio IO Overload\" OR eventMessage CONTAINS \"HostApplicationDisplayID\")"
        let log = run("/usr/bin/log", ["show", "--last", "3m", "--style", "compact", "--predicate", pred]).out
            .split(separator: "\n", omittingEmptySubsequences: true)
        let overloads = log.filter { $0.contains(OverloadWatcher.marker) }
        let analytics = log.filter { $0.contains("HostApplicationDisplayID") }
        let f = ISO8601DateFormatter()

        var s = """
        PopFix report \(f.string(from: Date()))
        Trigger: \(reason); \(count) coreaudiod IO overloads in the last \(Int(window))s at capture time.
        Action: \(action)

        Review before sharing. PopFix never uploads this. To report: open Feedback Assistant
        (Menu > Report to Apple…), choose Sound/Audio, and attach this file.

        == System ==
        \(snapshot)

        == coreaudiod log, last 3 min (restart does not clear it) ==
        overload events: \(overloads.count)
        overloading clients (HostApplicationDisplayID):
        \(tally(analytics, pattern: "\"HostApplicationDisplayID\": ([^,\"]+)"))
        causes:
        \(tally(analytics, pattern: "\"cause\": ([A-Za-z,]+)"))

        """
        if let one = analytics.first { s += "\nsample analytics message:\n\(one)\n" }
        s += "\nfirst overload events:\n" + overloads.prefix(15).joined(separator: "\n")
        s += "\n\nlast overload events:\n" + overloads.suffix(15).joined(separator: "\n") + "\n"

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? s.write(to: url, atomically: true, encoding: .utf8)
    }

    static func latest() -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("report-") }.max { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Opens Feedback Assistant and reveals the newest report to drag in.
    static func reportToApple() {
        NSWorkspace.shared.open(feedbackAssistant)
        revealLatest()
    }

    static func revealLatest() {
        if let u = latest() { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        else { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); NSWorkspace.shared.open(dir) }
    }
}

enum Notifier {
    static let restartCategory = "popfix.restart"
    static let restartAction = "popfix.restart-now"

    /// `onBlocked` runs on the main queue when macOS won't show PopFix banners (permission denied or alerts off).
    static func authorize(onBlocked: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        let restart = UNNotificationAction(identifier: restartAction, title: "Restart audio now", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: restartCategory, actions: [restart], intentIdentifiers: [])
        ])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            center.getNotificationSettings { s in
                if !granted || s.alertStyle == .none { DispatchQueue.main.async(execute: onBlocked) }
            }
        }
    }

    /// `offerRestart` adds a "Restart audio now" button and makes a plain click restart too (handled in App's
    /// notification delegate). Posting with an existing `id` replaces that notification.
    static func post(_ title: String, _ body: String, reveal: URL? = nil, offerRestart: Bool = false,
                     silent: Bool = false, id: String = UUID().uuidString, kind: String? = nil) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = silent ? nil : .default
        if let reveal { c.userInfo["report"] = reveal.path }
        if let kind { c.userInfo["kind"] = kind }
        if offerRestart {
            c.categoryIdentifier = restartCategory
            c.userInfo["kind"] = "detect"
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }
}
