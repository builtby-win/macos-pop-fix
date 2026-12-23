import AppKit
import CoreAudio
import Darwin
import Sparkle
import UserNotifications

// MARK: - Process helpers

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// Counts coreaudiod "Audio IO Overload" events (the HAL log line emitted each time an I/O cycle
/// misses its deadline, i.e. an audible pop). Readable unprivileged via `log stream`.
final class OverloadWatcher {
    static let marker = "Audio IO Overload thread:"   // one per overload; the filter banner lacks "thread:"
    private let lock = NSLock()
    private var stamps: [Date] = []
    private var carry = ""
    private var stopped = false
    private var proc: Process?

    func start() {
        lock.lock(); defer { lock.unlock() }
        stopped = false
        launch()
    }

    private func launch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--predicate",
                       "process == \"coreaudiod\" AND eventMessage CONTAINS \"Audio IO Overload\""]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.ingest(String(decoding: d, as: UTF8.self))
        }
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                self.lock.lock(); defer { self.lock.unlock() }
                if !self.stopped { self.launch() }
            }
        }
        do { try p.run(); proc = p } catch { proc = nil }
    }

    private func ingest(_ chunk: String) {
        lock.lock(); defer { lock.unlock() }
        carry += chunk
        var lines = carry.split(separator: "\n", omittingEmptySubsequences: false)
        carry = String(lines.removeLast())
        let now = Date()
        for l in lines where l.contains(Self.marker) { stamps.append(now) }
    }

    /// Overloads seen in the last `window` seconds.
    func count(within window: TimeInterval) -> Int {
        lock.lock(); defer { lock.unlock() }
        let cutoff = Date().addingTimeInterval(-60)
        stamps.removeAll { $0 < cutoff }
        let c = Date().addingTimeInterval(-window)
        return stamps.reduce(0) { $0 + ($1 >= c ? 1 : 0) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        proc?.terminate()
    }
}

let sudoersPath = "/etc/sudoers.d/macos-pop-fix"

/// Auto path (`interactive: false`) only tries passwordless sudo; the admin prompt is manual-only.
func restartCoreaudiod(interactive: Bool) -> Bool {
    if run("/usr/bin/sudo", ["-n", "/usr/bin/killall", "coreaudiod"]).status == 0 { return true }
    guard interactive else { return false }
    let script = "do shell script \"/usr/bin/killall coreaudiod\" with administrator privileges"
    return run("/usr/bin/osascript", ["-e", script]).status == 0
}

/// Now Playing control through MediaRemote. macOS 15.4+ blocks third-party apps from the framework, but
/// Apple-signed /usr/bin/perl may use it, so (like FluidVoice) we run the mediaremote-adapter script under perl.
/// It sees any app that publishes Now Playing (Music, Spotify, browser tabs, VLC, …) and has explicit
/// pause/play, so there are no toggles and no Automation/Accessibility permissions.
enum NowPlaying {
    struct State {
        let isPlaying: Bool
        let bundleID: String?
        let pid: Int32?
    }

    struct PausedApp {
        let bundleID: String?
        let pid: Int32?
        private let chromiumCheck: () -> Bool

        init(bundleID: String?, pid: Int32?, chromiumCheck: @escaping () -> Bool) {
            self.bundleID = bundleID
            self.pid = pid
            self.chromiumCheck = chromiumCheck
        }

        var isChromium: Bool { chromiumCheck() }
    }

    private struct Info: Decodable {
        struct Payload: Decodable {
            let isPlaying: Bool?
            let bundleIdentifier: String?
            let pid: Int32?

            enum CodingKeys: String, CodingKey {
                case isPlaying, bundleIdentifier
                case pid = "PID"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying)
                bundleIdentifier = try c.decodeIfPresent(String.self, forKey: .bundleIdentifier)
                if let s = try? c.decodeIfPresent(String.self, forKey: .pid) {
                    pid = Int32(s)
                } else {
                    pid = try? c.decodeIfPresent(Int32.self, forKey: .pid)
                }
            }
        }
        let payload: Payload
    }

    /// Single-shot Perl helper that loads `libMediaRemoteAdapter.dylib` once and can query + send
    /// pause/play in the same process (halving fork/dyld latency on the restart critical path).
    /// Captures C stdout via an anonymous unlinked temp file so large album artwork never blocks.
    private static let wrapper = """
    use strict; use warnings; use DynaLoader; use POSIX qw(dup dup2);
    $| = 1;
    my ($dylib, $mode, $match_bid) = @ARGV;
    my $lib = DynaLoader::dl_load_file($dylib) or die DynaLoader::dl_error();
    for my $n (qw(bootstrap get play pause_command)) {
        my $s = DynaLoader::dl_find_symbol($lib, "_$n") || DynaLoader::dl_find_symbol($lib, $n) or die $n;
        DynaLoader::dl_install_xsub("main::$n", $s);
    }
    bootstrap();
    sub capture_get {
        open my $fh, "+>", undef or die $!;
        my $saved = dup(1);
        dup2(fileno($fh), 1);
        main::get();
        dup2($saved, 1);
        POSIX::close($saved);
        seek($fh, 0, 0);
        local $/;
        my $out = <$fh>;
        close($fh);
        return $out // "";
    }
    if ($mode eq 'get') {
        print capture_get();
    } elsif ($mode eq 'pause') {
        main::pause_command();
        capture_get();
    } elsif ($mode eq 'play') {
        main::play();
        capture_get();
    } elsif ($mode eq 'pause-if-playing') {
        my $json = capture_get();
        print $json;
        if ($json =~ /"isPlaying"\\s*:\\s*true/) {
            main::pause_command();
            capture_get();
        }
    } elsif ($mode eq 'play-if-matching') {
        my $json = capture_get();
        print $json;
        my ($bid) = $json =~ /"bundleIdentifier"\\s*:\\s*"([^"]*)"/;
        if (!defined $match_bid || $match_bid eq "" || !defined $bid || $bid eq $match_bid) {
            main::play();
            capture_get();
        }
    }
    """

    private static func perl(_ mode: String, _ extraArgs: [String] = []) -> (status: Int32, out: Data)? {
        guard let lib = Bundle.main.privateFrameworksPath.map({ $0 + "/libMediaRemoteAdapter.dylib" }) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", wrapper, lib, mode] + extraArgs
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let kill = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: kill)   // a wedged helper must not stall the restart
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        return (p.terminationStatus, data)
    }

    private static func decodeState(_ data: Data) -> State? {
        guard let info = try? JSONDecoder().decode(Info.self, from: data) else { return nil }
        return State(
            isPlaying: info.payload.isPlaying == true,
            bundleID: info.payload.bundleIdentifier,
            pid: info.payload.pid
        )
    }

    static func current() -> State? {
        guard let r = perl("get"), r.status == 0 else { return nil }
        return decodeState(r.out)
    }

    static func isPlaying() -> Bool { current()?.isPlaying == true }

    static func send(_ command: String) { _ = perl(command) }

    /// Queries and pauses the current Now Playing app in a single Perl invocation.
    /// Runs the Chromium AudioService check asynchronously so it overlaps with `coreaudiod` restart.
    static func pauseIfPlaying() -> PausedApp? {
        guard let r = perl("pause-if-playing"), r.status == 0,
              let state = decodeState(r.out), state.isPlaying else { return nil }
        let group = DispatchGroup()
        var isChromium = false
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            isChromium = hasChromiumAudioService(pid: state.pid)
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.15)   // let the player stop IO before coreaudiod is killed
        return PausedApp(bundleID: state.bundleID, pid: state.pid) {
            _ = group.wait(timeout: .now() + 1)
            return isChromium
        }
    }

    /// Resumes playback in a single Perl invocation if MediaRemote is still targeting `expectedBundleID`
    /// (avoiding starting an unrelated background player if the paused app dropped out). Returns true if sent.
    static func resumeIfMatching(bundleID expected: String?) -> Bool {
        guard let r = perl("play-if-matching", [expected ?? ""]), r.status == 0 else { return false }
        let activeBundle = decodeState(r.out)?.bundleID
        return expected == nil || activeBundle == nil || activeBundle == expected
    }

    /// True if `pid` owns a Chromium/Electron AudioService utility helper (`audio.mojom.AudioService`).
    private static func hasChromiumAudioService(pid: Int32?) -> Bool {
        guard let pid, pid > 0 else { return false }
        return run("/usr/bin/pgrep", ["-P", "\(pid)", "-f", "audio.mojom.AudioService"]).status == 0
    }
}

/// Tracks CoreAudio HAL reconnection across `coreaudiod` restarts so playback isn't resumed while
/// client apps still hold stale `AudioDeviceID`s (which fails with `!dev` / `-66681` under load).
final class AudioHAL {
    struct Epoch {
        let restartCount: Int
        let deviceID: AudioDeviceID
        let deviceUID: String?
        let deviceName: String?
        let systemOutputUID: String?
        let inputUID: String?
        let isBuiltInOutput: Bool
        let coreaudiodPID: Int32?
    }

    enum RestoreResult {
        case alreadyMatched
        case restored(name: String)
        case fellBackToBuiltIn(expectedName: String)
        case changed
    }

    private static let resetAggregateUIDPrefix = "win.builtby.popfix.reset."

    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let queue = DispatchQueue(label: "popfix.hal")
    private let cond = NSCondition()
    private var restartCount = 0
    private var defaultOutChangedSinceRestart = false

    enum NudgeResult: String {
        case sampleRate = "rate nudge"
        case aggregate = "device bounce"
        case skipped = "no nudge"
    }

    func start() {
        // Dispatch HAL notifications on CoreAudio's own thread rather than requiring a CFRunLoop.
        var nullRunLoop: UnsafeRawPointer? = nil
        var rlAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyRunLoop,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(system, &rlAddr, 0, nil, UInt32(MemoryLayout<UnsafeRawPointer?>.size), &nullRunLoop)

        // Establish our HAL client connection up front so we receive the same reconnect/dOut wave as other apps.
        _ = defaultOutputDeviceID()
        cleanupStaleResetAggregates()

        var restartAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(system, &restartAddr, queue) { [weak self] _, _ in
            guard let self else { return }
            self.cond.lock()
            self.restartCount += 1
            self.defaultOutChangedSinceRestart = false
            self.cond.broadcast()
            self.cond.unlock()
        }

        var dOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(system, &dOutAddr, queue) { [weak self] _, _ in
            guard let self else { return }
            self.cond.lock()
            self.defaultOutChangedSinceRestart = true
            self.cond.broadcast()
            self.cond.unlock()
        }
    }

    func beginRestart() -> Epoch {
        cond.lock()
        let rc = restartCount
        cond.unlock()
        let outDev = defaultOutputDeviceID()
        let sysOutDev = defaultDeviceID(kAudioHardwarePropertyDefaultSystemOutputDevice)
        let inDev = defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice)
        return Epoch(
            restartCount: rc,
            deviceID: outDev,
            deviceUID: outDev != kAudioObjectUnknown ? deviceUID(outDev) : nil,
            deviceName: outDev != kAudioObjectUnknown ? deviceName(outDev) : nil,
            systemOutputUID: sysOutDev != kAudioObjectUnknown ? deviceUID(sysOutDev) : nil,
            inputUID: inDev != kAudioObjectUnknown ? deviceUID(inDev) : nil,
            isBuiltInOutput: outDev != kAudioObjectUnknown && transportType(outDev) == kAudioDeviceTransportTypeBuiltIn,
            coreaudiodPID: Self.coreaudiodPID()
        )
    }

    /// Waits until `coreaudiod` has respawned AND our HAL client has received the post-restart
    /// default-output update (the same broadcast wave other apps use to run `AUHAL::SelectDevice`),
    /// plus a brief settle margin for busy clients to finish re-binding.
    func waitForReady(since epoch: Epoch, timeout: TimeInterval = 12, settle: TimeInterval = 0.35) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var pidChangedAt: Date?
        var restartedAt: Date?
        var liveDeviceAt: Date?

        while Date() < deadline {
            cond.lock()
            let serviceRestarted = restartCount > epoch.restartCount
            let dOutChanged = serviceRestarted && defaultOutChangedSinceRestart
            cond.unlock()

            if !serviceRestarted && pidChangedAt == nil,
               let old = epoch.coreaudiodPID, let cur = Self.coreaudiodPID(), cur != old {
                pidChangedAt = Date()
            }

            let reconnected = serviceRestarted
                || (pidChangedAt.map { Date().timeIntervalSince($0) >= 1.5 } ?? false)

            if reconnected {
                if restartedAt == nil { restartedAt = Date() }
                let dev = defaultOutputDeviceID()
                let alive = dev != kAudioObjectUnknown && isAlive(dev)

                if alive && dOutChanged {
                    Thread.sleep(forTimeInterval: settle)
                    return true
                }
                if alive && dev != epoch.deviceID {
                    if liveDeviceAt == nil { liveDeviceAt = Date() }
                    // Fallback if `dOut` fired before `ServiceRestarted` or only PID-change was observed.
                    if let t = liveDeviceAt, Date().timeIntervalSince(t) >= 1.0 {
                        return true
                    }
                } else {
                    liveDeviceAt = nil
                }

                // Headless / no-output-device Mac: don't stall for the full timeout once coreaudiod is back.
                if epoch.deviceID == kAudioObjectUnknown && dev == kAudioObjectUnknown,
                   let t = restartedAt, Date().timeIntervalSince(t) >= 2.0 {
                    return true
                }
            }

            cond.lock()
            cond.wait(until: min(deadline, Date().addingTimeInterval(0.025)))
            cond.unlock()
        }
        return false
    }

    func defaultOutputDeviceID() -> AudioDeviceID {
        defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)
    }

    private func defaultDeviceID(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &dev) == noErr else {
            return AudioDeviceID(kAudioObjectUnknown)
        }
        return dev
    }

    /// Restores the pre-restart default output device (e.g. AirPods / Bluetooth / USB DAC) if
    /// `coreaudiod` booted into built-in speakers first and didn't switch back once the external
    /// device re-activated. Never resumes out loud on speakers if headphones failed to return.
    func restoreOutputDevice(from epoch: Epoch, timeout: TimeInterval = 6.0) -> RestoreResult {
        guard let wantUID = epoch.deviceUID else { return .alreadyMatched }

        func restoreAuxiliaryDevices() {
            if let sysUID = epoch.systemOutputUID,
               deviceUID(defaultDeviceID(kAudioHardwarePropertyDefaultSystemOutputDevice)) != sysUID,
               let sysDev = findLiveDevice(uid: sysUID) {
                _ = setDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice, sysDev)
            }
            if let inUID = epoch.inputUID,
               deviceUID(defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice)) != inUID,
               let inDev = findLiveDevice(uid: inUID) {
                _ = setDefaultDevice(kAudioHardwarePropertyDefaultInputDevice, inDev)
            }
        }

        let cur = defaultOutputDeviceID()
        if cur != kAudioObjectUnknown && deviceUID(cur) == wantUID {
            restoreAuxiliaryDevices()
            return .alreadyMatched
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let nowDef = defaultOutputDeviceID()
            if nowDef != kAudioObjectUnknown && deviceUID(nowDef) == wantUID {
                restoreAuxiliaryDevices()
                return .alreadyMatched
            }
            if let target = findLiveDevice(uid: wantUID) {
                let isBT = transportType(target).map {
                    $0 == kAudioDeviceTransportTypeBluetooth || $0 == kAudioDeviceTransportTypeBluetoothLE
                } ?? false
                let requiredStable: TimeInterval = isBT ? 0.7 : 0.25
                let holdDeadline = Date().addingTimeInterval(3.0)
                var stableSince: Date?

                // Apply and hold: macOS's mediaremoted can clear the transient default output back
                // to speakers ~150ms after coreaudiod reconnects; re-assert until the route holds
                // continuously for `requiredStable` (which also covers Bluetooth config/volume sync).
                _ = setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, target)
                restoreAuxiliaryDevices()

                while Date() < holdDeadline {
                    let curDef = defaultOutputDeviceID()
                    if curDef != kAudioObjectUnknown && deviceUID(curDef) == wantUID {
                        if stableSince == nil { stableSince = Date() }
                        if let s = stableSince, Date().timeIntervalSince(s) >= requiredStable {
                            restoreAuxiliaryDevices()
                            return .restored(name: epoch.deviceName ?? "previous output")
                        }
                    } else {
                        stableSince = nil
                        if let liveTarget = findLiveDevice(uid: wantUID) {
                            _ = setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, liveTarget)
                            restoreAuxiliaryDevices()
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }

                let settled = defaultOutputDeviceID()
                if settled != kAudioObjectUnknown && deviceUID(settled) == wantUID {
                    return .restored(name: epoch.deviceName ?? "previous output")
                }
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let finalDef = defaultOutputDeviceID()
        if !epoch.isBuiltInOutput && finalDef != kAudioObjectUnknown
            && transportType(finalDef) == kAudioDeviceTransportTypeBuiltIn {
            return .fellBackToBuiltIn(expectedName: epoch.deviceName ?? "previous output")
        }
        return .changed
    }

    private func findLiveDevice(uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { deviceUID($0) == uid && isAlive($0) }
    }

    func isAlive(_ dev: AudioDeviceID) -> Bool {
        guard dev != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &alive) == noErr && alive != 0
    }

    /// Forces audio clients like Chromium (`AudioManagerMac::HandleDeviceChanges`) that ignore
    /// `kAudioHardwarePropertyServiceRestarted`—or early-return when the default device comes back
    /// with the same ID/rate—to flush cached `AUHALStream`s and rebind to the new `coreaudiod`.
    /// Prefers an invisible nominal sample-rate nudge; falls back to a brief aggregate-device swap
    /// wrapping the same physical device (for single-rate outputs like AirPods/Bluetooth).
    func nudgeClients() -> NudgeResult {
        cleanupStaleResetAggregates()
        // Never mutate device sample rate or default routing while an output stream is already
        // active: native AudioQueue/AQMEIO_HAL clients recover on their own and can hit a 30s
        // "Abandoning I/O cycle because reconfig pending" stall if reconfigured mid-IO.
        guard !isAnyOutputRunning() else { return .skipped }
        let dev = defaultOutputDeviceID()
        guard dev != kAudioObjectUnknown && isAlive(dev) else { return .skipped }
        if bounceSampleRate(dev) { return .sampleRate }
        if bounceAggregateDevice(dev) { return .aggregate }
        return .skipped
    }

    private func bounceSampleRate(_ dev: AudioDeviceID) -> Bool {
        // Never change sample rate on Bluetooth devices (e.g. AirPods 48 kHz ↔ 24 kHz triggers a
        // slow, audible A2DP ↔ HFP headset profile switch); fall back to aggregate bounce instead.
        if let trans = transportType(dev),
           trans == kAudioDeviceTransportTypeBluetooth || trans == kAudioDeviceTransportTypeBluetoothLE {
            return false
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr, settable.boolValue else {
            return false
        }
        guard let orig = nominalSampleRate(dev),
              let alt = alternateSampleRate(dev, excluding: orig) else {
            return false
        }
        guard setNominalSampleRate(dev, alt) == noErr else { return false }
        let changed = waitForSampleRate(dev, target: alt, timeout: 0.5)
        if changed {
            Thread.sleep(forTimeInterval: 0.15)
        }
        _ = setNominalSampleRate(dev, orig)
        _ = waitForSampleRate(dev, target: orig, timeout: 0.5)
        if changed {
            Thread.sleep(forTimeInterval: 0.1)
        }
        return changed
    }

    private func bounceAggregateDevice(_ dev: AudioDeviceID) -> Bool {
        guard let uid = deviceUID(dev), !uid.hasPrefix(Self.resetAggregateUIDPrefix) else { return false }
        let aggUID = Self.resetAggregateUIDPrefix + UUID().uuidString
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "PopFix Audio Reset",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceMasterSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: false,
        ]
        var aggID = AudioDeviceID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID) == noErr,
              aggID != kAudioObjectUnknown else {
            return false
        }
        defer {
            _ = setDefaultOutputDevice(dev)
            let restoreEnd = Date().addingTimeInterval(0.5)
            while Date() < restoreEnd && defaultOutputDeviceID() != dev {
                Thread.sleep(forTimeInterval: 0.02)
            }
            Thread.sleep(forTimeInterval: 0.1)
            _ = AudioHardwareDestroyAggregateDevice(aggID)
        }

        let aliveEnd = Date().addingTimeInterval(1.0)
        while Date() < aliveEnd && !isAlive(aggID) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard setDefaultOutputDevice(aggID) == noErr else { return false }
        let switchEnd = Date().addingTimeInterval(0.5)
        while Date() < switchEnd && defaultOutputDeviceID() != aggID {
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.2)
        return true
    }

    private func cleanupStaleResetAggregates() {
        for dev in allDeviceIDs() {
            if let uid = deviceUID(dev), uid.hasPrefix(Self.resetAggregateUIDPrefix) {
                _ = AudioHardwareDestroyAggregateDevice(dev)
            }
        }
    }

    private func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &devs) == noErr else { return [] }
        return devs
    }

    private func deviceUID(_ dev: AudioDeviceID) -> String? {
        stringProperty(dev, kAudioDevicePropertyDeviceUID)
    }

    private func deviceName(_ dev: AudioDeviceID) -> String? {
        stringProperty(dev, kAudioObjectPropertyName)
    }

    private func stringProperty(_ dev: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        guard dev != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &unmanaged) == noErr,
              let cf = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cf as String
    }

    private func transportType(_ dev: AudioDeviceID) -> UInt32? {
        guard dev != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private func setDefaultOutputDevice(_ dev: AudioDeviceID) -> OSStatus {
        setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, dev)
    }

    private func setDefaultDevice(_ selector: AudioObjectPropertySelector, _ dev: AudioDeviceID) -> OSStatus {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = dev
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    private func nominalSampleRate(_ dev: AudioDeviceID) -> Float64? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &rate) == noErr else { return nil }
        return rate
    }

    private func setNominalSampleRate(_ dev: AudioDeviceID, _ rate: Float64) -> OSStatus {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = rate
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &val)
    }

    private func alternateSampleRate(_ dev: AudioDeviceID, excluding current: Float64) -> Float64? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ranges) == noErr else { return nil }

        let supports: (Float64) -> Bool = { target in
            ranges.contains { $0.mMinimum <= target && target <= $0.mMaximum }
        }
        for preferred in [48_000.0, 44_100.0] where abs(preferred - current) > 1.0 && supports(preferred) {
            return preferred
        }
        for r in ranges {
            if r.mMinimum >= 44_100.0 && abs(r.mMinimum - current) > 1.0 { return r.mMinimum }
            if r.mMaximum >= 44_100.0 && abs(r.mMaximum - current) > 1.0 { return r.mMaximum }
        }
        return nil
    }

    private func waitForSampleRate(_ dev: AudioDeviceID, target: Float64, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let cur = nominalSampleRate(dev), abs(cur - target) < 1.0 { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if let cur = nominalSampleRate(dev), abs(cur - target) < 1.0 { return true }
        return false
    }

    /// True if any audio output device is currently running IO.
    func isAnyOutputRunning() -> Bool {
        for dev in allDeviceIDs() {
            var streamsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &streamsAddr, 0, nil, &streamsSize) == noErr,
                  streamsSize > 0 else { continue }

            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &runAddr, 0, nil, &runSize, &running) == noErr && running != 0 {
                return true
            }
        }
        return false
    }

    func waitForOutputRunning(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isAnyOutputRunning() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isAnyOutputRunning()
    }

    /// In-process `coreaudiod` PID lookup via `KERN_PROC_ALL` (<1ms, zero subprocess spawns).
    private static func coreaudiodPID() -> Int32? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
        let n = size / MemoryLayout<kinfo_proc>.stride
        for i in 0..<n {
            let match = withUnsafeBytes(of: procs[i].kp_proc.p_comm) { raw -> Bool in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return false }
                return strncmp(ptr, "coreaudiod", 16) == 0
            }
            if match { return procs[i].kp_proc.p_pid }
        }
        return nil
    }
}

/// `sudo -n -l <cmd>` exits 0 for any allowed command, password-protected or not, so inspect the full
/// listing for a NOPASSWD entry that covers it.
func passwordlessRestartEnabled() -> Bool {
    run("/usr/bin/sudo", ["-n", "-l"]).out.split(separator: "\n").contains {
        $0.contains("NOPASSWD:") && ($0.contains("/usr/bin/killall coreaudiod") || $0.contains("NOPASSWD: ALL"))
    }
}

func installSudoersRule() -> Bool {
    // The privileged shell writes the rule itself into a root-owned staging file (sudo ignores names containing
    // a dot), so no user-writable file sits between validation and install.
    let user = NSUserName()
    guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
    let tmp = "/etc/sudoers.d/.macos-pop-fix.tmp"
    let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/killall coreaudiod"
    let sh = "set -e; umask 077; /usr/bin/printf '%s\\\\n' '\(rule)' > \(tmp); /usr/sbin/chown root:wheel \(tmp); /bin/chmod 0440 \(tmp); "
        + "if /usr/sbin/visudo -cf \(tmp); then /bin/mv -f \(tmp) \(sudoersPath); else /bin/rm -f \(tmp); exit 1; fi"
    let script = "do shell script \"\(sh)\" with administrator privileges"
    return run("/usr/bin/osascript", ["-e", script]).status == 0
}

func removeSudoersRule() -> Bool {
    let script = "do shell script \"/bin/rm -f \(sudoersPath)\" with administrator privileges"
    return run("/usr/bin/osascript", ["-e", script]).status == 0
}

// MARK: - CLI probe

let window: TimeInterval = 10

if CommandLine.arguments.contains("--probe") {
    let w = OverloadWatcher()
    w.start()
    for _ in 0..<20 {
        Thread.sleep(forTimeInterval: 1)
        print("overloads in last \(Int(window))s: \(w.count(within: window))")
    }
    w.stop()
    exit(0)
}

// Writes a diagnostic report without restarting anything (for testing / manual bug reports).
if CommandLine.arguments.contains("--report") {
    let url = Report.newURL()
    Report.write(to: url, reason: "Manual report (--report)", count: 0, action: "none (report only)", snapshot: Report.snapshot())
    print(url.path)
    exit(0)
}

// One-time admin approval for passwordless auto-restart, without needing the menu bar item.
if CommandLine.arguments.contains("--enable-passwordless") {
    let ok = passwordlessRestartEnabled() || installSudoersRule()
    print(ok ? "passwordless restart enabled" : "failed")
    exit(ok ? 0 : 1)
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, SPUStandardUserDriverDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let defaults = UserDefaults.standard
    let queue = DispatchQueue(label: "popfix.restart", qos: .userInitiated)
    let reportQueue = DispatchQueue(label: "popfix.report", qos: .utility)
    let watcher = OverloadWatcher()
    let hal = AudioHAL()
    // Created in applicationDidFinishLaunching (needs `self` as the user-driver delegate).
    var updater: SPUStandardUpdaterController!
    var updateAvailable = false

    let thresholds = [3, 10, 30, 100]   // overloads per 10s window
    let cooldown: TimeInterval = 30     // after a restart

    var threshold: Int {
        get { defaults.object(forKey: "overloadThreshold") as? Int ?? 10 }
        set { defaults.set(newValue, forKey: "overloadThreshold") }
    }
    var autoRestart: Bool {
        get { defaults.object(forKey: "autoRestart") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoRestart") }
    }

    var count = 0
    var spiking = false
    var restarting = false
    var cooldownUntil = Date.distantPast
    var lastRestart: Date?
    var passwordless = false
    var failureNotified = false
    var spikeLogged = false   // one detection report per spike episode

    func applicationDidFinishLaunching(_ note: Notification) {
        UNUserNotificationCenter.current().delegate = self
        updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
        Notifier.authorize { [self] in warnNotificationsBlocked() }
        watcher.start()
        hal.start()
        queue.async {
            let v = passwordlessRestartEnabled()
            DispatchQueue.main.async { self.passwordless = v; if !v { self.promptPasswordlessSetup() } }
        }
        // .common so detection keeps ticking while the first-launch alert's modal loop is open.
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { [self] _ in tick() }, forMode: .common)
        render()
    }

    // MARK: Sparkle gentle reminders (menu-bar apps never come forward for scheduled alerts)

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !state.userInitiated else { return }
        updateAvailable = true
        Notifier.post("PopFix update available", "Version \(update.displayVersionString) is ready. Click to review.",
                      id: "popfix.update", kind: "update")
        render()
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        updateAvailable = false
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["popfix.update"])
        render()
    }

    func applicationWillTerminate(_ note: Notification) { watcher.stop() }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = r.notification.request.content.userInfo
        if r.actionIdentifier == Notifier.restartAction
            || (r.actionIdentifier == UNNotificationDefaultActionIdentifier && info["kind"] as? String == "detect") {
            DispatchQueue.main.async { [self] in
                if !restarting { restart(interactive: true, reason: "Restart from notification") }
            }
        } else if r.actionIdentifier == UNNotificationDefaultActionIdentifier && info["kind"] as? String == "update" {
            DispatchQueue.main.async { [self] in updater.checkForUpdates(nil) }
        } else if let path = info["report"] as? String {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        done()
    }

    func tick() {
        count = watcher.count(within: window)
        spiking = count >= threshold
        if !spiking { failureNotified = false; spikeLogged = false }
        if spiking && !restarting {
            if autoRestart && passwordless {
                if Date() >= cooldownUntil {
                    restart(interactive: false, reason: "Auto-restart (\(count) overloads/\(Int(window))s)")
                }
            } else if !spikeLogged {
                spikeLogged = true
                logDetection(why: autoRestart ? "passwordless restart isn't set up" : "auto-restart is off")
            }
        }
        render()
    }

    /// Spike seen but no restart happened: tell the user right away (with a restart button) and save a report.
    func logDetection(why: String) {
        let n = count
        let url = Report.newURL()
        Notifier.post("Audio popping detected",
                      "\(n) overloads/\(Int(window))s; not restarted automatically (\(why)). Click \"Restart audio now\" to fix it.",
                      reveal: url, offerRestart: true)
        let finishSnapshot = Report.beginSnapshot()
        reportQueue.async {
            Report.write(to: url, reason: "Pop detected, not restarted: \(why) (\(n) overloads/\(Int(window))s)", count: n, action: "none (detected only)", snapshot: finishSnapshot())
        }
    }

    /// macOS blocks PopFix banners (denied, or alerts set to None): nothing would be visible, so say so at launch.
    func warnNotificationsBlocked() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "PopFix notifications are turned off"
        a.informativeText = "You won't see a banner when audio pops are detected or coreaudiod is restarted. Turn on Allow Notifications and set the alert style to Banners or Alerts for PopFix."
        a.addButton(withTitle: "Open Notification Settings")
        a.addButton(withTitle: "Later")
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Explains and installs the passwordless restart rule, then turns auto-restart on. Shown once at launch
    /// when the rule is missing, and whenever the user re-enrolls from the menu (`force`).
    func promptPasswordlessSetup(force: Bool = false) {
        guard force || (autoRestart && !defaults.bool(forKey: "passwordlessPrompted")) else { return }
        defaults.set(true, forKey: "passwordlessPrompted")
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Enable automatic restart?"
        a.informativeText = "PopFix restarts coreaudiod when audio pops, but that needs a one-time admin approval. It installs a rule allowing only `killall coreaudiod` without a password. Until then PopFix only logs pops."
        a.addButton(withTitle: "Enable…")
        a.addButton(withTitle: "Not now")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        autoRestart = true
        queue.async { [self] in
            _ = installSudoersRule()
            let v = passwordlessRestartEnabled()
            DispatchQueue.main.async { self.passwordless = v; self.render() }
        }
    }

    func restart(interactive: Bool, reason: String) {
        guard !restarting else { return }
        restarting = true
        cooldownUntil = Date().addingTimeInterval(cooldown)
        let startedAt = Date()
        let n = count
        let url = Report.newURL()
        let restartID = "restart-\(url.lastPathComponent)"
        render()
        if interactive {
            Notifier.post("Restarting audio…", "Resetting coreaudiod — audio will resume in a moment.",
                          silent: true, id: restartID)
        } else {
            Notifier.post("Audio popping detected", "\(n) overloads/\(Int(window))s. Restarting audio automatically…",
                          silent: true, id: restartID)
        }
        let finishSnapshot = Report.beginSnapshot()
        queue.async { [self] in
            let paused = NowPlaying.pauseIfPlaying()
            let epoch = hal.beginRestart()
            let ok = restartCoreaudiod(interactive: interactive)
            var action = "restarted coreaudiod"
            var resumeStatus = ""
            if ok {
                let t0 = Date()
                let ready = hal.waitForReady(since: epoch)
                let halElapsed = String(format: "%.1fs", Date().timeIntervalSince(t0))
                action = ready ? "restarted coreaudiod (HAL ready in \(halElapsed))"
                               : "restarted coreaudiod (HAL wait timed out after \(halElapsed))"
                let restored = hal.restoreOutputDevice(from: epoch)
                var nudged = false
                var skipResumeForSpeakers = false
                switch restored {
                case .alreadyMatched:
                    break
                case .restored(let name):
                    action += "; restored output (\(name))"
                case .fellBackToBuiltIn(let expectedName):
                    action += "; \(expectedName) did not reconnect (kept paused to avoid speakers)"
                    resumeStatus = " — \(expectedName) didn't reconnect; kept paused"
                    skipResumeForSpeakers = true
                case .changed:
                    action += "; default output changed"
                }
                if let paused, !skipResumeForSpeakers {
                    // Chromium/Electron AudioServices ignore kAudioHardwarePropertyServiceRestarted
                    // and error out if Play arrives before their AUHALStream is flushed, so nudge
                    // them first while output IO is idle. Native players reconnect on their own.
                    if paused.isChromium && !nudged {
                        let nudge = hal.nudgeClients()
                        if nudge != .skipped {
                            nudged = true
                            action += "; \(nudge.rawValue)"
                        }
                    }
                    if NowPlaying.resumeIfMatching(bundleID: paused.bundleID) {
                        // Confirm audio output actually started. If the player still thinks it's
                        // playing while no output device is running, pause, nudge (if not done),
                        // and retry play once.
                        if hal.waitForOutputRunning(timeout: 2.0) {
                            resumeStatus = " — playback resumed"
                        } else if NowPlaying.isPlaying() {
                            NowPlaying.send("pause")
                            if !nudged {
                                let nudge = hal.nudgeClients()
                                if nudge != .skipped { action += "; \(nudge.rawValue)" }
                            }
                            Thread.sleep(forTimeInterval: 0.35)
                            NowPlaying.send("play")
                            let recovered = hal.waitForOutputRunning(timeout: 2.0)
                            action += recovered ? "; retried resume (recovered)" : "; retried resume (no output IO)"
                            resumeStatus = recovered ? " — playback resumed" : " — playback may need manual resume"
                        }
                    } else {
                        action += "; skipped resume (Now Playing changed)"
                        resumeStatus = " — Now Playing changed"
                    }
                }
            } else if paused != nil {
                NowPlaying.send("play")
            }
            let totalElapsed = String(format: "%.1fs", Date().timeIntervalSince(startedAt))
            DispatchQueue.main.async {
                self.restarting = false
                if ok {
                    self.lastRestart = Date()
                    self.cooldownUntil = Date().addingTimeInterval(self.cooldown)
                }
                self.render()
                if !ok && !interactive && !self.failureNotified {
                    self.failureNotified = true
                    self.logDetection(why: "restart failed")
                }
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [restartID])
            guard ok else {
                if interactive {
                    Notifier.post("Audio restart cancelled", "coreaudiod was not restarted.", silent: true)
                }
                return
            }
            // Notify immediately when audio is back (chime confirms sound works); write diagnostics off-queue.
            Notifier.post("Audio restored", "Ready in \(totalElapsed)\(resumeStatus).", reveal: url)
            reportQueue.async {
                Report.write(to: url, reason: reason, count: n, action: action, snapshot: finishSnapshot())
            }
        }
    }

    func refreshPasswordless() {
        queue.async { let v = passwordlessRestartEnabled(); DispatchQueue.main.async { self.passwordless = v } }
    }

    // MARK: UI

    func render() {
        let b = item.button
        let title = restarting ? " ↻" : (spiking ? " ⚠︎ \(count)" : "")
        b?.title = title
        b?.image = Icons.menuBar
        b?.imagePosition = title.isEmpty ? .imageOnly : .imageLeading

        let m = NSMenu()
        m.addItem(withTitle: "Audio overloads (last \(Int(window))s): \(count)", action: nil, keyEquivalent: "").isEnabled = false
        if let t = lastRestart {
            let f = DateFormatter(); f.timeStyle = .medium
            m.addItem(withTitle: "Last restart: \(f.string(from: t))", action: nil, keyEquivalent: "").isEnabled = false
        }
        m.addItem(.separator())
        let restartItem = m.addItem(
            withTitle: restarting ? "Restarting coreaudiod…" : "Restart coreaudiod now",
            action: restarting ? nil : #selector(restartNow),
            keyEquivalent: "r"
        )
        restartItem.target = self
        restartItem.isEnabled = !restarting

        let auto = m.addItem(withTitle: "Auto-restart on pops", action: #selector(toggleAuto), keyEquivalent: "")
        auto.target = self; auto.state = autoRestart ? .on : .off

        let sub = NSMenu()
        for t in thresholds {
            let i = sub.addItem(withTitle: "≥ \(t) overloads / \(Int(window))s", action: #selector(setThreshold(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = t; i.state = t == threshold ? .on : .off
        }
        m.addItem(withTitle: "Pop threshold", action: nil, keyEquivalent: "").submenu = sub

        let pw = m.addItem(withTitle: passwordless ? "Remove automatic restart" : "Set up automatic restart…",
                           action: #selector(togglePasswordless), keyEquivalent: "")
        pw.target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Show diagnostic reports", action: #selector(openLogs), keyEquivalent: "").target = self
        m.addItem(withTitle: "Report to Apple…", action: #selector(reportToApple), keyEquivalent: "").target = self
        m.addItem(.separator())
        let upd = m.addItem(withTitle: updateAvailable ? "Update available…" : "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        upd.target = updater
        m.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = m
    }

    @objc func restartNow() { restart(interactive: true, reason: "Manual restart") }
    /// Turning it on without the sudoers rule would be a silent half-enrolled state, so go through setup instead.
    @objc func toggleAuto() {
        if !autoRestart && !passwordless { promptPasswordlessSetup(force: true); return }
        autoRestart.toggle()
        render()
    }
    @objc func setThreshold(_ s: NSMenuItem) {
        if let t = s.representedObject as? Int { threshold = t; render() }
    }
    /// Enrolled: remove the sudoers rule and stop auto-restarting. Not enrolled: show the setup dialog again.
    @objc func togglePasswordless() {
        guard passwordless else { promptPasswordlessSetup(force: true); return }
        queue.async { [self] in
            _ = removeSudoersRule()
            let v = passwordlessRestartEnabled()
            DispatchQueue.main.async {
                self.passwordless = v
                if !v { self.autoRestart = false }
                self.render()
            }
        }
    }

    @objc func openLogs() { Report.revealLatest() }
    @objc func reportToApple() { Report.reportToApple() }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
