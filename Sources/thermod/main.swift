import Foundation
import IOKit.pwr_mgt
import SMC

let label = "local.thermod"
let logPath = "/var/log/thermod.log"
let clock = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("thermod: \(msg)\n".utf8))
    exit(1)
}

func log(_ msg: String) {
    print("\(clock.string(from: Date())) \(msg)")
}

func configDir() -> String {
    let home = ProcessInfo.processInfo.environment["SUDO_USER"].flatMap(NSHomeDirectoryForUser) ?? NSHomeDirectory()
    return home + "/.config/thermo"
}

func fmt(_ t: Double?) -> String { t.map { String(format: "%.1f°", $0) } ?? "-" }

func describe(_ r: Rule?, _ temps: [Group: Double]) -> String {
    guard let r else { return "none" }
    return String(format: "%.0f%% (%@ %@ > %.0f°)", r.percent, r.sensor, fmt(temp(r.sensor, temps)), r.above)
}

// auto: rules; max: full speed; system: macOS controls the fans. Kept in a user-owned file so no sudo is needed.
enum Mode: String { case auto, max, system }

func readMode(_ path: String) -> Mode {
    (try? readSmall(path)).flatMap { Mode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .auto
}

func mtime(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath))?[.modificationDate] as? Date
}

// MARK: - Controller state, global so the C power callback can reach it

var config = Config()
var rulesPath = ""
var modePath = ""
var rulesMTime: Date?
var modeMTime: Date?
var mode = Mode.auto
var sensors = Sensors()
var fans: [Fan] = []
var commanded: [Int: Double] = [:] // empty = macOS has the fans
var goal = 0.0                      // percent between min and max
var stepRPM: [Int: Double] = [:]
var stepsLeft = 0
var goalAt = 0.0
var minAt: Double?                  // when a ramp down to min finished
var active: Rule?
var asleep = false
var rootPort: io_connect_t = 0
var releaseFailed = false
var writeError: [Int: Int32] = [:]
var evalTimer: DispatchSourceTimer?

func monotonic() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

func rpm(_ f: Fan, _ percent: Double) -> Double { f.min + percent / 100 * (f.max - f.min) }

func release() {
    releaseFailed = fans.reduce(false) { $1.release() != 0 || $0 }
    commanded = [:]
    stepsLeft = 0
    minAt = nil
    active = nil
}

func apply(_ f: Fan) {
    let e = f.set(commanded[f.i]!)
    if e != writeError[f.i, default: 0] { log("fan \(f.i): SMC write \(e == 0 ? "ok" : "failed (\(e))")") }
    writeError[f.i] = e
}

// Take over at min speed, then every change is a linear ramp of `ramp` one-second steps from where the fans are.
func setGoal(_ percent: Double) {
    if commanded.isEmpty {
        for f in fans { commanded[f.i] = f.min; apply(f) }
    } else if percent == goal {
        return
    }
    goal = percent
    goalAt = monotonic()
    minAt = nil
    stepsLeft = max(1, Int(config.ramp.rounded()))
    for f in fans { stepRPM[f.i] = (rpm(f, percent) - commanded[f.i]!) / Double(stepsLeft) }
}

func step() {
    guard !asleep else { return }
    reloadMode()
    // The first step comes a second after the decision, so a takeover spins at min first.
    guard stepsLeft > 0, !commanded.isEmpty, monotonic() - goalAt >= 0.9 else { return }
    stepsLeft -= 1
    for f in fans {
        commanded[f.i] = stepsLeft == 0 ? rpm(f, goal) : commanded[f.i]! + stepRPM[f.i]!
        apply(f)
    }
    if stepsLeft == 0, goal == 0 { minAt = monotonic() }
}

func reloadRules() {
    let m = mtime(rulesPath)
    guard m != rulesMTime else { return }
    rulesMTime = m
    do {
        let old = config.interval
        config = try Config.load(rulesPath)
        if config.interval != old { evalTimer?.schedule(deadline: .now() + config.interval, repeating: config.interval, leeway: .milliseconds(250)) }
        log("loaded \(config.rules.count) rules from \(rulesPath)")
    } catch {
        log("keeping previous rules: \(error)")
    }
}

func reloadMode() {
    let m = mtime(modePath)
    guard m != modeMTime else { return }
    modeMTime = m
    let new = readMode(modePath)
    guard new != mode else { return }
    mode = new
    log("mode \(mode.rawValue)")
    evaluate()
}

// Every `interval` secs, on instantaneous temps, no smoothing; steps down only `hyst`° under a limit.
func evaluate() {
    guard !asleep else { return }
    if releaseFailed { releaseFailed = fans.reduce(false) { $1.release() != 0 || $0 } }
    reloadRules()
    switch mode {
    case .system:
        if !commanded.isEmpty { release() }
        return
    case .max:
        setGoal(100)
        return
    case .auto:
        break
    }
    let temps = sensors.sample()
    guard temps[.cpu] != nil else {
        if !commanded.isEmpty {
            log("no CPU readings, releasing fans")
            release()
        }
        return
    }
    let profile = onBattery() ? "battery" : "adapter"
    let rule = config.pick(temps, profile: profile, active: active)
    if rule != active { log("\(profile): \(describe(rule, temps))") }
    active = rule
    if let rule {
        setGoal(rule.percent)
    } else if !commanded.isEmpty {
        // Below every rule: ramp to min, hold it about one interval, then hand back to macOS, which stops them.
        if goal != 0 {
            setGoal(0)
        } else if let t = minAt, monotonic() - t >= config.interval - 1 {
            release()
            log("fans back to macOS")
        }
    }
}

let powerCallback: IOServiceInterestCallback = { _, _, msg, arg in
    switch msg {
    case 0xE000_0270: // can system sleep
        IOAllowPowerChange(rootPort, Int(bitPattern: arg))
    case 0xE000_0280: // system will sleep
        release()
        asleep = true
        log("sleep: fans released")
        IOAllowPowerChange(rootPort, Int(bitPattern: arg))
    case 0xE000_0300: // system has powered on
        asleep = false
        log("wake")
        evaluate()
    default: break
    }
}

func timer(_ secs: Double, _ handler: @escaping () -> Void) -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now(), repeating: secs, leeway: .milliseconds(100))
    t.setEventHandler(handler: handler)
    t.resume()
    return t
}

func run() -> Never {
    guard getuid() == 0 else { die("run needs root; use the LaunchDaemon (sudo ./install.sh)") }
    setvbuf(stdout, nil, _IOLBF, 0)
    fans = Fan.all()
    guard !fans.isEmpty else { die("no fans found") }
    // Fans left forced by a killed run or another app would otherwise stay stuck.
    release()
    reloadRules()
    guard rulesMTime != nil else { die("no rules at \(rulesPath)") }
    mode = readMode(modePath)
    modeMTime = mtime(modePath)
    log("mode \(mode.rawValue); sensors: " + Group.allCases.map { "\($0.rawValue) \(sensors.keys[$0]?.count ?? 0)" }.joined(separator: ", "))
    if !sensors.missing.isEmpty { log("missing sensor keys: \(sensors.missing.joined(separator: " "))") }

    var sources: [DispatchSourceSignal] = []
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler {
            release()
            log("exit: fans released")
            exit(0)
        }
        s.resume()
        sources.append(s)
    }

    var notifyPort: IONotificationPortRef?
    var notifier: io_object_t = 0
    rootPort = IORegisterForSystemPower(nil, &notifyPort, powerCallback, &notifier)
    if rootPort == 0 { log("cannot watch sleep; fans will not be released on sleep") }
    else { IONotificationPortSetDispatchQueue(notifyPort, .main) }

    evalTimer = timer(config.interval, evaluate)
    let stepTimer = timer(1, step)
    withExtendedLifetime((sources, stepTimer)) { dispatchMain() }
}

// MARK: - CLI

func daemonPID() -> pid_t? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", "^/usr/local/bin/thermod run"]
    let out = Pipe()
    p.standardOutput = out
    try? p.run()
    p.waitUntilExit()
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .split(separator: "\n").first.flatMap { pid_t($0) }
}

func setMode(_ m: Mode) {
    do {
        try FileManager.default.createDirectory(atPath: configDir(), withIntermediateDirectories: true)
        try (m.rawValue + "\n").write(toFile: modePath, atomically: false, encoding: .utf8)
    } catch { die("cannot write \(modePath): \(error)") }
    // Under sudo, keep the file the user's so a later plain `thermod max` can still write it.
    if let u = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(uid_t.init),
       let g = ProcessInfo.processInfo.environment["SUDO_GID"].flatMap(gid_t.init) { chown(modePath, u, g) }
    let what = [Mode.auto: "rules control the fans", .max: "fans at full speed", .system: "macOS controls the fans"][m]!
    print("mode \(m.rawValue): \(what)")
    if daemonPID() == nil { print("warning: daemon not running; start it with `thermod restart` or sudo ./install.sh") }
}

func exec(_ argv: [String]) -> Never {
    var c = argv.map { strdup($0) } + [nil]
    execvp(argv[0], &c)
    die("cannot run \(argv[0]): \(String(cString: strerror(errno)))")
}

func launchctl(_ args: [String], sudo: Bool) -> Int32 {
    let p = Process()
    let elevate = sudo && getuid() != 0
    p.executableURL = URL(fileURLWithPath: elevate ? "/usr/bin/sudo" : "/bin/launchctl")
    p.arguments = (elevate ? ["/bin/launchctl"] : []) + args
    p.standardOutput = FileHandle.nullDevice
    do { try p.run() } catch { die("cannot run launchctl: \(error)") }
    p.waitUntilExit()
    return p.terminationStatus
}

// Restarts a loaded daemon, or loads it again after a bootout.
func restart() -> Never {
    let plist = "/Library/LaunchDaemons/\(label).plist"
    guard FileManager.default.fileExists(atPath: plist) else { die("not installed; run sudo ./install.sh") }
    let loaded = launchctl(["print", "system/\(label)"], sudo: false) == 0
    let args = loaded ? ["kickstart", "-k", "system/\(label)"] : ["bootstrap", "system", plist]
    let r = launchctl(args, sudo: true)
    guard r == 0 else { die("launchctl \(args[0]) failed (\(r))") }
    sleep(2)
    print(daemonPID().map { "\(loaded ? "restarted" : "started"), pid \($0)" } ?? "not running, see \(logPath)")
    exec(["/usr/bin/tail", "-n", "4", logPath])
}

func status() {
    let temps = sensors.sample()
    let profile = onBattery() ? "battery" : "adapter"
    print("daemon   \(daemonPID().map { "running, pid \($0)" } ?? "not running")")
    print("mode     \(readMode(modePath).rawValue)")
    print("power    \(profile)")
    do {
        let c = try Config.load(rulesPath)
        print("rule     \(describe(c.pick(temps, profile: profile), temps))")
    } catch {
        print("rule     \(error)")
    }
    for f in Fan.all() {
        let state = f.forced ? String(format: "forced, target %.0f", read("F\(f.i)Tg") ?? 0) : "macOS"
        print(String(format: "fan %d    %4.0f rpm  %@  (%.0f-%.0f)", f.i, f.rpm, state, f.min, f.max))
    }
    print(Group.allCases.map { "\($0.rawValue) \(fmt(temps[$0]))" }.joined(separator: "  "))
}

// Fan state and group temps every 0.5 s, for watching the controller.
func trace() -> Never {
    setvbuf(stdout, nil, _IOLBF, 0)
    let wall = DateFormatter()
    wall.dateFormat = "HH:mm:ss.S"
    let fs = Fan.all()
    while true {
        let temps = sensors.sample()
        let f = fs.map { f in String(format: "%@%4.0f/%4.0f", f.forced ? "F" : "a", read("F\(f.i)Tg") ?? -1, f.rpm) }.joined(separator: " ")
        print("\(wall.string(from: Date())) \(f)  " + Group.allCases.map { "\($0.rawValue) \(fmt(temps[$0]))" }.joined(separator: " "))
        usleep(500_000)
    }
}

func dump() -> Never {
    setvbuf(stdout, nil, _IOLBF, 0)
    var ks: [UInt32] = []
    for i in 0..<smc_key_count() {
        let k = smc_key_at(i)
        var v = SMCValue()
        if fourcc(k).hasPrefix("T"), smc_read(k, &v) == 0, fourcc(v.type) == "flt ", v.size == 4 { ks.append(k) }
    }
    let fs = Fan.all()
    print((["t"] + fs.flatMap { ["F\($0.i)Md", "F\($0.i)Tg", "F\($0.i)Ac"] } + ks.map(fourcc)).joined(separator: ","))
    while true {
        let fv = fs.flatMap { f in ["F\(f.i)Md", "F\(f.i)Tg", "F\(f.i)Ac"].map { String(format: "%.0f", read($0) ?? -1) } }
        let tv = ks.map { String(format: "%.2f", read($0) ?? 0) }
        print(([String(format: "%.2f", Date().timeIntervalSince1970)] + fv + tv).joined(separator: ","))
        usleep(500_000)
    }
}

func keys(_ prefixes: [String]) {
    for i in 0..<smc_key_count() {
        let k = smc_key_at(i)
        let name = fourcc(k)
        guard prefixes.contains(where: name.hasPrefix) else { continue }
        var v = SMCValue()
        guard smc_read(k, &v) == 0 else { continue }
        print(name, fourcc(v.type), v.size, decode(v).map { String(format: "%.2f", $0) } ?? "-")
    }
}

let usage = """
usage: thermod [command]
  status          daemon, mode, active rule, fans, temps (default)
  auto            fans follow the rules
  max             fans at full speed until `thermod auto`
  system          macOS controls the fans; the daemon stays idle
  restart         restart the daemon (asks for sudo)
  log             follow the daemon log
  run [rules]     the daemon itself (root, started by launchd)
  release         hand the fans to macOS right now (root, emergencies)
  trace | dump | keys [prefix...]   debugging
"""

guard smc_open() == 0 else { die("cannot open AppleSMC") }
var args = Array(CommandLine.arguments.dropFirst())
let cmd = args.isEmpty ? "status" : args.removeFirst()
rulesPath = (cmd == "run" || cmd == "status") && !args.isEmpty ? args[0] : configDir() + "/rules"
modePath = (rulesPath as NSString).deletingLastPathComponent + "/mode"

switch cmd {
case "status": status()
case "auto", "max", "system": setMode(Mode(rawValue: cmd)!)
case "restart": restart()
case "log": exec(["/usr/bin/tail", "-n", "30", "-f", logPath])
case "run": run()
case "release":
    guard getuid() == 0 else { die("release needs root") }
    Fan.all().forEach { $0.release() }
case "trace": trace()
case "dump": dump()
case "keys": keys(args.isEmpty ? ["T", "F"] : args)
case "-h", "help", "--help": print(usage)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}
