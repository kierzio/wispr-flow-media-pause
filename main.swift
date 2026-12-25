// wispr-media-pause — pauses now-playing media when Wispr Flow starts
// dictating, resumes it when dictation stops. Built because Wispr Flow's own
// "Mute music while dictating" feature works by setting the system mute flag
// on the default output device — and many USB audio interfaces (e.g. the
// Arturia MiniFuse 1) expose no CoreAudio mute control at all, so the mute
// call silently fails and music plays straight through dictation. This
// pauses instead of muting, so it works on any output device.
//
// Trigger: tails Wispr's own log for the two markers it emits around a
// dictation, rather than guessing from keystrokes — or, with `--trigger mic`,
// watches for Wispr capturing audio input (for Wispr builds that no longer
// write that log), or, with `--trigger key`, reacts to the shortcut itself
// and uses the mic state to confirm. Media control: AppleScript
// sent to specific players (Spotify, Music) via an /usr/bin/osascript
// subprocess, sending explicit pause/play (never a toggle — a toggle would
// start music that wasn't playing).
//
// Why not MediaRemote: this daemon originally used the private MediaRemote
// framework (dlopen/dlsym of MRMediaRemoteSendCommand /
// MRMediaRemoteGetNowPlayingApplicationIsPlaying). Confirmed dead on this
// machine on macOS 26.5.2 for unentitled processes — reads report no
// now-playing session even while Spotify is audibly playing, and sends
// return true but are silently dropped. AppleScript control of Spotify and
// Music was proven working from this machine instead: reads return accurate
// player state and pause/play round-trips work, so that's what drives media
// control now. (`--now-playing` does reach MediaRemote, through a helper in
// an Apple-signed process; see nowplaying.m.)

import AppKit
import CoreAudio

// MARK: - CLI flags

var logPath = NSHomeDirectory() + "/Library/Logs/Wispr Flow/main.log"
// "log" (default): tail Wispr's main.log for its start/stop markers.
// "mic": watch for Wispr Flow itself capturing audio input. Needed on newer
// Wispr builds (seen on 1.6.1948), whose release builds disable file logging
// and delete main.log, so the log trigger never fires.
// "key": lowest latency. Pauses the moment Wispr's dictation shortcut goes
// down (Fn unless changed in Wispr), then uses the mic state to confirm.
var triggerMode = "log"
var badTrigger: String? = nil
var resumeDelayMs = 700
var failsafeMin = 15
var probeMode = false
// Both for --trigger key only.
var useMute = true
var useNowPlaying = false
// Comma-separated substrings (matched case-insensitively) against the
// current default output device's name. Empty = feature off, behaviour
// unchanged from before this flag existed.
var skipOutputs: [String] = []

do {
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--log": if let v = it.next() { logPath = v }
        case "--trigger":
            // Never exit on a bad value: launchd would restart us forever.
            if let v = it.next() {
                if ["mic", "log", "key"].contains(v) { triggerMode = v } else { badTrigger = v }
            }
        case "--resume-delay-ms": if let v = it.next(), let n = Int(v) { resumeDelayMs = n }
        case "--failsafe-min": if let v = it.next(), let n = Int(v) { failsafeMin = n }
        case "--probe": probeMode = true
        case "--no-mute": useMute = false
        case "--now-playing": useNowPlaying = true
        case "--skip-output":
            if let v = it.next() {
                skipOutputs = v.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        default: break
        }
    }
}

// MARK: - logging

let logLock = NSLock()
let isoFormatter = ISO8601DateFormatter()

func log(_ msg: String) {
    logLock.lock(); defer { logLock.unlock() }
    print("[\(isoFormatter.string(from: Date()))] \(msg)")
    fflush(stdout)
}

func fail(_ msg: String) -> Never {
    log("FATAL: \(msg)")
    exit(1)
}

// MARK: - output device

// Public CoreAudio API only (no MediaRemote-style private framework games
// here) — synchronous and cheap enough to call fresh on every start marker.
func defaultOutputDeviceName() -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var dev = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr, dev != 0 else { return nil }
    var nameAddr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var cf: CFString? = nil
    var nameSize = UInt32(MemoryLayout<CFString?>.size)
    let st = withUnsafeMutablePointer(to: &cf) {
        AudioObjectGetPropertyData(dev, &nameAddr, 0, nil, &nameSize, $0)
    }
    return st == noErr ? (cf as String?) : nil
}

// MARK: - mic capture detection (macOS 14+ CoreAudio process objects)

// Bundle IDs of processes CoreAudio currently reports as capturing audio
// input. Public API; reads state only, never audio. This is per process, not
// per device, so music playing through a combined in+out USB interface does
// not count, and neither do other apps using the mic.
func processesCapturingInput() -> [String] {
    let sys = AudioObjectID(kAudioObjectSystemObject)
    var listAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sys, &listAddr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sys, &listAddr, 0, nil, &size, &ids) == noErr else { return [] }

    var result: [String] = []
    // The list can shrink between the two calls; only read what was returned.
    for obj in ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &runAddr, 0, nil, &runSize, &running) == noErr, running != 0 else { continue }
        var idAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cf: CFString? = nil
        var idSize = UInt32(MemoryLayout<CFString?>.size)
        let st = withUnsafeMutablePointer(to: &cf) {
            AudioObjectGetPropertyData(obj, &idAddr, 0, nil, &idSize, $0)
        }
        if st == noErr, let id = cf as String? { result.append(id) }
    }
    return result
}

// Prefix, because Wispr records from a helper process
// (com.electron.wispr-flow.helper), not the main app.
let wisprBundlePrefix = "com.electron.wispr-flow"

func wisprCapturing() -> String? {
    processesCapturingInput().first { $0.hasPrefix(wisprBundlePrefix) }
}

// MARK: - AppleScript media control

// Supported players. `tell application "X"` to a NON-RUNNING app LAUNCHES
// it, so every script below guards with `if application "X" is running`
// (that test does not launch) before ever sending a `tell`.
let players = ["Spotify", "Music"]

let osaQueue = DispatchQueue(label: "wispr-media-pause.osascript", attributes: .concurrent)

// Runs `osascript -e <source>` as a subprocess (not NSAppleScript, which has
// thread/blocking issues), enforcing a 5s timeout. Delivers trimmed stdout
// via completion, called on osaQueue — call sites hop back to stateQueue
// themselves, exactly like the old MediaRemote callback did.
func runOSAScript(_ source: String, completion: @escaping (String) -> Void) {
    osaQueue.async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let sema = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sema.signal() }

        do {
            try process.run()
        } catch {
            log("WARNING: failed to launch osascript: \(error)")
            completion("")
            return
        }

        let waitResult = sema.wait(timeout: .now() + 5)
        if waitResult == .timedOut {
            log("WARNING: osascript timed out after 5s, killing")
            process.terminate()
            _ = sema.wait(timeout: .now() + 1)
            completion("")
            return
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        completion(output)
    }
}

// One osascript invocation that checks every player, guarded so a
// non-running app is never launched, and builds a "Name:state;" result
// string. Returns a [player: state] dictionary; a player missing from the
// output (osascript failure/timeout) is simply absent — treated as not
// playing by callers.
func queryPlayerStates(_ completion: @escaping ([String: String]) -> Void) {
    let body = players.map { app in
        """
        if application "\(app)" is running then
            tell application "\(app)"
                set s to player state as string
            end tell
        else
            set s to "not running"
        end if
        set r to r & "\(app):" & s & ";"
        """
    }.joined(separator: "\n")
    let source = "set r to \"\"\n" + body + "\nreturn r"
    runOSAScript(source) { output in
        var states: [String: String] = [:]
        for entry in output.split(separator: ";") {
            let parts = entry.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            states[String(parts[0])] = String(parts[1])
        }
        completion(states)
    }
}

// Replaces queryIsPlaying(_:) — returns the players currently reporting
// state "playing". Unknown/empty output = not playing.
func queryPlayingApps(_ completion: @escaping ([String]) -> Void) {
    queryPlayerStates { states in
        completion(players.filter { states[$0] == "playing" })
    }
}

func controlApps(_ verb: String, _ apps: [String]) {
    guard !apps.isEmpty else { return }
    let source = apps.map { app in
        """
        if application "\(app)" is running then
            tell application "\(app)" to \(verb)
        end if
        """
    }.joined(separator: "\n")
    runOSAScript(source) { _ in }
}

func pauseApps(_ apps: [String]) {
    controlApps("pause", apps)
}

func playApps(_ apps: [String]) {
    controlApps("play", apps)
}

// MARK: - state (all mutated on stateQueue)

let stateQueue = DispatchQueue(label: "wispr-media-pause.state")
var pausedApps: [String] = []
var pendingResume: DispatchWorkItem?
var failsafe: DispatchWorkItem?
// Bumped on every marker; lets an in-flight async osascript query (or an
// already-running pendingResume item) detect it's been superseded by a
// newer marker and bail instead of acting on stale state.
var gen = 0

func armFailsafe() {
    failsafe?.cancel()
    // Polling the mic can't miss a stop, and a long dictation must not
    // resume music midway, so the failsafe is for the log trigger only.
    guard failsafeMin > 0, triggerMode == "log" else { failsafe = nil; return }
    let item = DispatchWorkItem {
        if !pausedApps.isEmpty {
            let apps = pausedApps
            playApps(apps)
            pausedApps = []
            log("failsafe: forced resume of \(apps.joined(separator: ", ")) after \(failsafeMin)min — missed stop marker?")
        }
    }
    failsafe = item
    stateQueue.asyncAfter(deadline: .now() + .seconds(failsafeMin * 60), execute: item)
}

func handleStartMarker() {
    stateQueue.async {
        gen += 1
        let g = gen
        pendingResume?.cancel()
        pendingResume = nil
        if !pausedApps.isEmpty {
            log("start: duplicate marker, already paused by us")
            armFailsafe()
            return
        }
        if !skipOutputs.isEmpty, let name = defaultOutputDeviceName() {
            let lower = name.lowercased()
            if skipOutputs.contains(where: { lower.contains($0.lowercased()) }) {
                log("start: output '\(name)' matches skip-output, not pausing")
                return
            }
        }
        // Name lookup failing just falls through to normal pausing below —
        // fail toward the pre-existing behaviour rather than skip blind.
        queryPlayingApps { result in
            stateQueue.async {
                guard g == gen else {
                    log("start: superseded, not pausing")
                    return
                }
                if !result.isEmpty {
                    pauseApps(result)
                    pausedApps = result
                    log("start: paused \(result.joined(separator: ", "))")
                } else {
                    log("start: nothing playing")
                }
                armFailsafe()
            }
        }
    }
}

func handleStopMarker() {
    // No skip-output check here, deliberately: if music was paused on a
    // previous dictation and the user switched output (e.g. unplugged
    // headphones) mid-flow, this path must still resume whatever pausedApps
    // says we paused — skip-output only ever suppresses new pausing.
    stateQueue.async {
        gen += 1
        let g = gen
        failsafe?.cancel()
        failsafe = nil
        pendingResume?.cancel()
        guard !pausedApps.isEmpty else {
            log("stop: nothing to resume")
            return
        }
        let item = DispatchWorkItem {
            queryPlayingApps { result in
                stateQueue.async {
                    guard g == gen else {
                        log("stop: superseded, not resuming")
                        return
                    }
                    let toResume = pausedApps.filter { !result.contains($0) }
                    let alreadyResumed = pausedApps.filter { result.contains($0) }
                    for app in alreadyResumed {
                        log("stop: user already resumed \(app)")
                    }
                    if !toResume.isEmpty {
                        playApps(toResume)
                        log("stop: resumed \(toResume.joined(separator: ", "))")
                    }
                    pausedApps = []
                }
            }
        }
        pendingResume = item
        stateQueue.asyncAfter(deadline: .now() + .milliseconds(resumeDelayMs), execute: item)
    }
}

// MARK: - probe mode (permission troubleshooting)

// Under launchd the daemon binary triggers its own macOS Automation
// permission prompt per player app on first control attempt. --probe lets
// that be exercised synchronously from a terminal, one line per player.
if probeMode {
    let sema = DispatchSemaphore(value: 0)
    queryPlayerStates { states in
        for app in players {
            let state = states[app] ?? "not running"
            if state == "not running" {
                print("\(app): not running")
            } else {
                print("\(app): running, \(state)")
            }
        }
        sema.signal()
    }
    sema.wait()
    if let name = defaultOutputDeviceName() {
        print("default output: \(name)")
    } else {
        print("default output: (unknown)")
    }
    let capturing = processesCapturingInput()
    print("capturing input: \(capturing.isEmpty ? "(none)" : capturing.joined(separator: ", "))")
    print("Wispr Flow capturing: \(wisprCapturing() != nil ? "yes" : "no")")
    exit(0)
}

if let v = badTrigger {
    log("WARNING: unknown --trigger '\(v)' (expected log, mic or key), using \(triggerMode)")
}

// MARK: - key trigger support

// Wispr's shortcuts that start a dictation, as macOS key codes: "ptt" is
// push-to-talk and "popo" is hands-free. Mouse buttons are not key codes, so
// those fall back to the mic state. Any problem reading them means Fn, Wispr's
// default.
func dictationKeys() -> [[CGKeyCode]] {
    let path = NSHomeDirectory() + "/Library/Application Support/Wispr Flow/config.json"
    guard let data = FileManager.default.contents(atPath: path),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let prefs = root["prefs"] as? [String: Any],
          let user = prefs["user"] as? [String: Any],
          let shortcuts = user["shortcuts"] as? [String: Any] else { return [[63]] }
    let combos = shortcuts.compactMap { combo, action -> [CGKeyCode]? in
        guard let action = action as? String, action == "ptt" || action == "popo" else { return nil }
        let parts = combo.split(separator: "+")
        let codes = parts.compactMap { CGKeyCode($0) }.filter { $0 < 128 }
        return codes.isEmpty || codes.count != parts.count ? nil : codes
    }
    return combos.isEmpty ? [[63]] : combos.sorted { $0.count < $1.count }
}

// Briefly mutes the default output while a player reacts to a pause. Thread
// safe, because a watchdog on another queue must be able to unmute even if
// the main thread is stuck in an Apple event.
final class Muter {
    private let lock = NSLock()
    private var device: AudioObjectID? = nil
    private var generation = 0
    // Names the device we muted, so a crash mid-mute is undone at next start.
    private let marker = NSHomeDirectory() + "/Library/Caches/wispr-media-pause.muted"

    private var muteAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    private func set(_ dev: AudioObjectID, _ on: Bool) -> Bool {
        var v: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(dev, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    // False if there is nothing for us to undo: no mute control (many USB
    // interfaces), or the user already muted it.
    func mute(dryRun: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard device == nil else { return true }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr, dev != 0,
              AudioObjectHasProperty(dev, &muteAddr) else { return false }
        var muted: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &size, &muted) == noErr, muted == 0,
              let uid = deviceUID(dev),
              (try? uid.write(toFile: marker, atomically: false, encoding: .utf8)) != nil else { return false }
        guard set(dev, !dryRun) else {
            try? FileManager.default.removeItem(atPath: marker)
            return false
        }
        device = dev
        generation += 1
        let g = generation
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5) { [self] in
            lock.lock(); defer { lock.unlock() }
            if g == generation, device != nil {
                log("WARNING: still muted after 1.5 s, unmuting")
                release()
            }
        }
        return true
    }

    func unmute() {
        lock.lock(); defer { lock.unlock() }
        release()
    }

    private func release() {
        guard let dev = device else { return }
        if !set(dev, false) { log("WARNING: could not unmute the output device") }
        device = nil
        try? FileManager.default.removeItem(atPath: marker)
    }

    // The first CoreAudio write takes ~60 ms, so do a harmless one early.
    func warmUp() {
        if mute(dryRun: true) { unmute() }
    }

    func recover() {
        guard let uid = try? String(contentsOfFile: marker, encoding: .utf8) else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cf) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
        }
        if st == noErr, dev != 0, set(dev, false) { log("unmuted an output left muted by a previous run") }
        try? FileManager.default.removeItem(atPath: marker)
    }

    private func deviceUID(_ dev: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cf: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let st = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0) }
        return st == noErr ? cf as String? : nil
    }
}

// Talks to the helper built from nowplaying.m; see there for why it runs
// inside /usr/bin/perl. Main thread only.
final class NowPlaying {
    private static let perlLoader = """
    use DynaLoader;
    my $l = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
    my $s = DynaLoader::dl_find_symbol($l, "nowplaying_main") or die "missing symbol";
    DynaLoader::dl_install_xsub("main::run", $s);
    &main::run();
    """
    private var process: Process?
    private var input: Int32 = -1
    private var output: Int32 = -1
    private var pipes: (Pipe, Pipe)?
    private var failures = 0

    init() { start() }

    private func start() {
        let dylib = (Bundle.main.executablePath ?? CommandLine.arguments[0]) + "-nowplaying.dylib"
        guard FileManager.default.fileExists(atPath: dylib) else {
            log("WARNING: \(dylib) is missing, browser audio will not be paused; re-run install.sh")
            failures = .max
            return
        }
        let p = Process(), inPipe = Pipe(), outPipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", Self.perlLoader, dylib]
        p.standardInput = inPipe
        p.standardOutput = outPipe
        do { try p.run() } catch {
            log("WARNING: could not start the now-playing helper: \(error)")
            failures = .max
            return
        }
        process = p
        pipes = (inPipe, outPipe)
        input = inPipe.fileHandleForWriting.fileDescriptor
        output = outPipe.fileHandleForReading.fileDescriptor
        // The first query takes about a second; get it out of the way now.
        if ask("playing", timeoutMs: 5000) == nil { log("WARNING: the now-playing helper does not answer") }
    }

    private func ask(_ command: String, timeoutMs: Int32 = 300) -> String? {
        if process == nil, failures < 3 { start() }
        guard process != nil else { return nil }
        let line = command + "\n"
        var reply = ""
        if write(input, line, line.utf8.count) == line.utf8.count {
            var fd = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            var buf = [UInt8](repeating: 0, count: 64)
            while !reply.hasSuffix("\n"), poll(&fd, 1, timeoutMs) > 0 {
                let n = read(output, &buf, buf.count)
                if n <= 0 { break }
                reply += String(decoding: buf[0..<n], as: UTF8.self)
            }
        }
        if reply.hasSuffix("\n") {
            failures = 0
            return String(reply.dropLast())
        }
        // A late reply would be mistaken for the next one, so start over.
        failures += 1
        log("WARNING: now-playing helper failed (\(failures) in a row)")
        process?.terminate()
        process = nil
        pipes = nil
        return nil
    }

    // Every app that is playing right now.
    func playing() -> [pid_t] { (ask("playing") ?? "").split(separator: " ").compactMap { pid_t($0) } }

    func pause(_ pid: pid_t) -> Bool { ask("pause \(pid)") == "ok" }
    func play(_ pid: pid_t) -> Bool { ask("play \(pid)") == "ok" }
}

// MARK: - key trigger

// Everything here runs on the main thread: NSAppleScript requires it, and it
// makes the state machine lock-free. Scripts are compiled once and run
// in-process, which avoids an osascript launch (~200 ms) per command.
if triggerMode == "key" {
    func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    signal(SIGPIPE, SIG_IGN)  // a dead now-playing helper must not kill us

    let muter = Muter()
    muter.recover()
    muter.warmUp()
    // launchd stops us with SIGTERM; never leave the output muted.
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    term.setEventHandler { muter.unmute(); exit(0) }
    term.resume()

    func compile(_ app: String, _ body: String) -> NSAppleScript? {
        // `is running` never launches the app; see `players`.
        let script = NSAppleScript(source: """
        if application "\(app)" is running then
            with timeout of 2 seconds
                tell application "\(app)"
                    \(body)
                end tell
            end timeout
        end if
        return ""
        """)
        var err: NSDictionary?
        if script?.compileAndReturnError(&err) != true {
            log("WARNING: could not compile script for \(app): \(err?[NSAppleScript.errorMessage] ?? "unknown")")
            return nil
        }
        return script
    }
    func run(_ script: NSAppleScript?, _ app: String) -> String {
        guard let script else { return "" }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err { log("WARNING: \(app): \(err[NSAppleScript.errorMessage] ?? err)") }
        return out.stringValue ?? ""
    }

    let bundleIDs = ["Spotify": "com.spotify.client", "Music": "com.apple.Music"]
    let stateNotes = ["Spotify": "com.spotify.client.PlaybackStateChanged", "Music": "com.apple.Music.playerInfo"]
    // Compiling a script for an app that isn't installed makes macOS ask the
    // user to locate it.
    let installed = players.filter {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIDs[$0]!) != nil
    }
    var pauseScripts: [String: NSAppleScript] = [:]
    var playScripts: [String: NSAppleScript] = [:]
    var stateScripts: [String: NSAppleScript] = [:]
    // Known without asking, so that the mute decision costs nothing. Only
    // decides whether to mute; the pause script always checks for itself.
    var believedPlaying: [String: Bool] = [:]
    for app in installed {
        pauseScripts[app] = compile(app, """
        if player state is playing then
            pause
            return "paused"
        end if
        """)
        playScripts[app] = compile(app, "play")
        stateScripts[app] = compile(app, "return player state as string")
        // Also a warm-up: the first Apple event is slow, and this makes any
        // Automation prompt appear at install, not mid-dictation.
        believedPlaying[app] = run(stateScripts[app], app) == "playing"
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(stateNotes[app]!), object: nil, queue: .main
        ) { note in
            if let s = note.userInfo?["Player State"] as? String { believedPlaying[app] = s == "Playing" }
        }
    }

    let nowPlaying = useNowPlaying ? NowPlaying() : nil

    let tickMs = 10
    // Longer than Wispr's half-second double-tap window, so music does not
    // blip back between the taps that start hands-free dictation.
    let tapGraceMs = 600.0
    let holdGraceMs = 1500.0     // key held, mic never opened: not a dictation
    let muteMaxMs = 700.0        // stop waiting for a player to go quiet
    var keys = dictationKeys()
    var inSession = false
    var sessionApps: [String] = []
    var sessionOthers: [pid_t] = []  // paused through the now-playing helper
    var micSeen = false
    var keyWas = false
    var micWas = false
    var pressStarts = false      // the last press started a dictation, not stopped one
    var keyDownAt = 0.0
    var keyUpAt = 0.0
    var mutedAt: Double? = nil
    var ticks = 0

    // Apps that are playing, other than those we script directly.
    var ignoredCache: [pid_t: Bool] = [:]
    func othersPlaying() -> [pid_t] {
        let playing = nowPlaying?.playing() ?? []
        // Pids get reused, so don't remember apps that stopped playing.
        ignoredCache = ignoredCache.filter { playing.contains($0.key) }
        return playing.filter { pid in
            if let ignored = ignoredCache[pid] { return !ignored }
            let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            let ignored = bundleIDs.values.contains(id) || id.hasPrefix(wisprBundlePrefix)
            ignoredCache[pid] = ignored
            return !ignored
        }
    }

    func begin(_ why: String) {
        inSession = true
        sessionApps = []
        sessionOthers = []
        if !skipOutputs.isEmpty, let name = defaultOutputDeviceName()?.lowercased(),
           skipOutputs.contains(where: { name.contains($0.lowercased()) }) {
            log("\(why): output matches skip-output, not pausing")
            return
        }
        let t = nowMs()
        // Players take 100-400 ms to go quiet after accepting a pause
        // (Spotify fades out), each at its own pace. Muting the output until
        // all of them are quiet makes them stop at once, and together.
        var note = ""
        func muteForPause() {
            guard useMute, mutedAt == nil, muter.mute() else { return }
            mutedAt = nowMs()
            note = ", muted after \(Int(nowMs() - t)) ms"
        }
        if believedPlaying.values.contains(true) { muteForPause() }
        let others = othersPlaying()
        if !others.isEmpty { muteForPause() }
        sessionOthers = others.filter { nowPlaying?.pause($0) == true }
        sessionApps = installed.filter { run(pauseScripts[$0], $0) == "paused" }
        for app in installed { believedPlaying[app] = false }
        let what = sessionNames().isEmpty ? "nothing playing" : "paused \(sessionNames())"
        log("\(why): \(what) (\(Int(nowMs() - t)) ms\(note))")
    }
    func sessionNames() -> String {
        let others = sessionOthers.map {
            NSRunningApplication(processIdentifier: $0)?.localizedName ?? "pid \($0)"
        }
        return (sessionApps + others).joined(separator: ", ")
    }
    func unmuteWhenQuiet() {
        guard let since = mutedAt else { return }
        let waited = nowMs() - since
        if waited < muteMaxMs {
            if !sessionOthers.isEmpty, let playing = nowPlaying?.playing(),
               sessionOthers.contains(where: playing.contains) { return }
            if sessionApps.contains(where: { run(stateScripts[$0], $0) == "playing" }) { return }
        }
        unmuteNow()
        log("unmuted after \(Int(waited)) ms\(waited < muteMaxMs ? "" : " (gave up waiting for the player)")")
    }
    func unmuteNow() {
        muter.unmute()
        mutedAt = nil
    }
    func end(_ why: String) {
        if mutedAt != nil { unmuteNow() }
        let t = nowMs()
        let names = sessionNames()
        // Browsers first: they take ~100 ms longer to start than Spotify, so
        // this brings everything back closer together.
        for pid in sessionOthers where nowPlaying?.play(pid) != true {
            log("WARNING: could not resume pid \(pid)")
        }
        for app in sessionApps { _ = run(playScripts[app], app) }
        log("\(why): \(names.isEmpty ? "nothing to resume" : "resumed \(names)") (\(Int(nowMs() - t)) ms)")
        inSession = false
        sessionApps = []
        sessionOthers = []
    }

    let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Dictation key latency")
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now(), repeating: .milliseconds(tickMs), leeway: .milliseconds(2))
    timer.setEventHandler {
        ticks += 1
        // Key codes, not modifier *flags*: arrow and function keys also set
        // the Fn flag. Reading key state needs no permission.
        let key = keys.contains { combo in
            combo.allSatisfy { CGEventSource.keyState(.hidSystemState, key: $0) }
        }
        if key != keyWas {
            keyWas = key
            if key {
                pressStarts = !micWas || nowMs() - keyUpAt < tapGraceMs
                keyDownAt = nowMs()
                // Second tap of a double tap: wait for the mic afresh.
                if !micWas { micSeen = false }
                if !inSession { begin("key down") }
            } else {
                keyUpAt = nowMs()
            }
        }

        // The mic scan costs more than the key read: every 30 ms during a
        // session, every 150 ms otherwise.
        if ticks % (inSession ? 3 : 15) == 0 {
            let mic = wisprCapturing() != nil
            if mic != micWas {
                micWas = mic
                if mic {
                    log("mic on\(inSession ? " (\(Int(nowMs() - keyDownAt)) ms after key down)" : "")")
                    if !inSession { begin("mic on") }
                    micSeen = true
                } else {
                    log("mic off\(keyUpAt > keyDownAt ? " (\(Int(nowMs() - keyUpAt)) ms after key up)" : "")")
                }
            }
            unmuteWhenQuiet()
        }
        // Keeps the helper and the app lookup warm, so a press after a long
        // idle is as fast as any other.
        if !inSession && ticks % (2_000 / tickMs) == 0 { _ = othersPlaying() }
        // Pick up shortcut changes without a restart.
        if !inSession && ticks % (30_000 / tickMs) == 0 { keys = dictationKeys() }

        guard inSession, !micWas else { return }
        let sinceUp = nowMs() - keyUpAt
        let maybeDoubleTap = !key && pressStarts && keyUpAt - keyDownAt < 500 && sinceUp < tapGraceMs
        if micSeen {
            if !maybeDoubleTap { end("stop") }
        } else if !key && sinceUp > tapGraceMs {
            end("key up, no dictation")
        } else if key && nowMs() - keyDownAt > holdGraceMs {
            end("key held, no dictation")
        }
    }
    timer.resume()
    log("wispr-media-pause started — trigger=key, keys=\(keys), mute=\(useMute), now-playing=\(nowPlaying != nil)")
    // A real run loop, not dispatchMain(), so main-queue work stays on the
    // main thread.
    withExtendedLifetime((timer, activity, term)) { CFRunLoopRun() }
    exit(1)
}

// MARK: - mic trigger

let micPollMs = 150

if triggerMode == "mic" {
    var wasCapturing = false
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "wispr-media-pause.mic"))
    timer.schedule(deadline: .now(), repeating: .milliseconds(micPollMs), leeway: .milliseconds(20))
    timer.setEventHandler {
        let bundleID = wisprCapturing()
        guard (bundleID != nil) != wasCapturing else { return }
        wasCapturing = bundleID != nil
        if let bundleID {
            log("mic on: \(bundleID)")
            handleStartMarker()
        } else {
            log("mic off")
            handleStopMarker()
        }
    }
    timer.resume()
    log("wispr-media-pause started — trigger=mic, poll=\(micPollMs)ms, resume-delay=\(resumeDelayMs)ms")
    // Never returns, so the log tailing below only runs for --trigger log.
    withExtendedLifetime(timer) { dispatchMain() }
}

// MARK: - log tailing

let startMarker = "Acquired recording mutex for startRecording"
let stopMarker = "audioRecorder: Stopping audio capture"

func processLine(_ line: String) {
    if line.contains(startMarker) {
        handleStartMarker()
    } else if line.contains(stopMarker) {
        handleStopMarker()
    }
}

let pipe = Pipe()
var lineBuffer = Data()
let newline = Data([0x0A])

pipe.fileHandleForReading.readabilityHandler = { handle in
    let data = handle.availableData
    guard !data.isEmpty else { return }
    lineBuffer.append(data)
    while let r = lineBuffer.range(of: newline) {
        let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<r.lowerBound)
        lineBuffer.removeSubrange(lineBuffer.startIndex..<r.upperBound)
        if let line = String(data: lineData, encoding: .utf8) {
            processLine(line)
        }
    }
}

let tail = Process()
tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
tail.arguments = ["-F", "-n", "0", logPath]
tail.standardOutput = pipe
tail.standardError = FileHandle.nullDevice
tail.terminationHandler = { proc in
    log("tail exited (status \(proc.terminationStatus)) — exiting for launchd restart")
    exit(1)
}

do {
    try tail.run()
} catch {
    fail("failed to launch /usr/bin/tail: \(error)")
}

log("wispr-media-pause started — tailing \"\(logPath)\", resume-delay=\(resumeDelayMs)ms, failsafe=\(failsafeMin)min")

dispatchMain()
