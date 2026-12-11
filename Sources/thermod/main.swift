import Foundation
import IOKit.pwr_mgt
import SMC

let label = "local.thermod"
let daemonPath = "/usr/local/bin/thermod"
let logPath = "/var/log/thermod.log"
let clock = { let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"; return formatter }()

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("thermod: \(message)\n".utf8))
    exit(1)
}

func log(_ message: String) {
    print("\(clock.string(from: Date())) \(message)")
}

func configDir() -> String {
    let home = ProcessInfo.processInfo.environment["SUDO_USER"].flatMap(NSHomeDirectoryForUser) ?? NSHomeDirectory()
    return home + "/.config/thermo"
}

func fmt(_ temperature: Double?) -> String { temperature.map { String(format: "%.1f°", $0) } ?? "-" }

func describe(_ rule: Rule?, _ temps: [Group: Double]) -> String {
    guard let rule else { return "none" }
    return String(format: "%.0f%% (%@ %@ > %.0f°)", rule.percent, rule.sensor, fmt(temp(rule.sensor, temps)), rule.above)
}

// Kept in a user-owned file, so switching modes needs no sudo.
enum Mode: String { case auto, max, system }

func readMode(_ path: String) -> Mode {
    (try? readSmall(path)).flatMap { Mode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .auto
}

func mtime(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath))?[.modificationDate] as? Date
}

// Global so the C power callback can reach it.
var config = Config()
var rulesPath = ""
var modePath = ""
var rulesMTime: Date?
var modeMTime: Date?
var mode = Mode.auto
var sensors = Sensors()
var fans: [Fan] = []
var commandedRPM: [Int: Double] = [:]
var goalPercent = 0.0
var stepRPM: [Int: Double] = [:]
var stepsLeft = 0
var goalAt = 0.0
var reachedMinAt: Double?
var active: Rule?
var asleep = false
var rootPort: io_connect_t = 0
var releaseFailed = false
var writeError: [Int: Int32] = [:]
var evalTimer: DispatchSourceTimer?

var macOSHasFans: Bool { commandedRPM.isEmpty }

let firstStepDelay = 0.9
let evalLeeway = DispatchTimeInterval.milliseconds(250)
let timerLeeway = DispatchTimeInterval.milliseconds(100)
let traceIntervalMicroseconds: UInt32 = 500_000
let restartSettleSeconds: UInt32 = 2
let logFollowLines = "30"
let logRestartLines = "4"

// IOKit's kIOMessage* power messages are macros Swift doesn't import.
let canSystemSleep: UInt32 = 0xE000_0270
let systemWillSleep: UInt32 = 0xE000_0280
let systemHasPoweredOn: UInt32 = 0xE000_0300

func monotonic() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

func rpm(_ fan: Fan, _ percent: Double) -> Double { fan.min + percent / 100 * (fan.max - fan.min) }

func releaseAll() -> Bool {
    fans.reduce(false) { $1.release() != 0 || $0 }
}

func release() {
    releaseFailed = releaseAll()
    commandedRPM = [:]
    stepsLeft = 0
    reachedMinAt = nil
    active = nil
}

func apply(_ fan: Fan) {
    let error = fan.set(commandedRPM[fan.index]!)
    if error != writeError[fan.index, default: 0] {
        log("fan \(fan.index): SMC write \(error == 0 ? "ok" : "failed (\(error))")")
    }
    writeError[fan.index] = error
}

// Take over at min speed, then every change is a linear ramp of `ramp` one-second steps from where the fans are.
func setGoal(_ percent: Double) {
    if macOSHasFans {
        for fan in fans { commandedRPM[fan.index] = fan.min; apply(fan) }
    } else if percent == goalPercent {
        return
    }
    goalPercent = percent
    goalAt = monotonic()
    reachedMinAt = nil
    stepsLeft = max(1, Int(config.ramp.rounded()))
    for fan in fans { stepRPM[fan.index] = (rpm(fan, percent) - commandedRPM[fan.index]!) / Double(stepsLeft) }
}

func step() {
    guard !asleep else { return }
    reloadMode()
    // The first step comes a second after the decision, so a takeover spins at min first.
    guard stepsLeft > 0, !macOSHasFans, monotonic() - goalAt >= firstStepDelay else { return }
    stepsLeft -= 1
    for fan in fans {
        commandedRPM[fan.index] = stepsLeft == 0 ? rpm(fan, goalPercent) : commandedRPM[fan.index]! + stepRPM[fan.index]!
        apply(fan)
    }
    if stepsLeft == 0, goalPercent == 0 { reachedMinAt = monotonic() }
}

func reloadRules() {
    let modified = mtime(rulesPath)
    guard modified != rulesMTime else { return }
    rulesMTime = modified
    do {
        let oldInterval = config.interval
        config = try Config.load(rulesPath)
        if config.interval != oldInterval {
            evalTimer?.schedule(deadline: .now() + config.interval, repeating: config.interval, leeway: evalLeeway)
        }
        log("loaded \(config.rules.count) rules from \(rulesPath)")
    } catch {
        log("keeping previous rules: \(error)")
    }
}

func reloadMode() {
    let modified = mtime(modePath)
    guard modified != modeMTime else { return }
    modeMTime = modified
    let newMode = readMode(modePath)
    guard newMode != mode else { return }
    mode = newMode
    log("mode \(mode.rawValue)")
    evaluate()
}

// Instantaneous temps, no smoothing; steps down only `hyst`° under a limit.
func evaluate() {
    guard !asleep else { return }
    if releaseFailed { releaseFailed = releaseAll() }
    reloadRules()
    switch mode {
    case .system:
        if !macOSHasFans { release() }
        return
    case .max:
        setGoal(100)
        return
    case .auto:
        break
    }
    let temps = sensors.sample()
    guard temps[.cpu] != nil else {
        if !macOSHasFans {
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
    } else if !macOSHasFans {
        // Below every rule: ramp to min, hold it about one interval, then hand back to macOS, which stops them.
        if goalPercent != 0 {
            setGoal(0)
        } else if let reachedMinAt, monotonic() - reachedMinAt >= config.interval - 1 {
            release()
            log("fans back to macOS")
        }
    }
}

let powerCallback: IOServiceInterestCallback = { _, _, message, argument in
    switch message {
    case canSystemSleep:
        IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case systemWillSleep:
        release()
        asleep = true
        log("sleep: fans released")
        IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case systemHasPoweredOn:
        asleep = false
        log("wake")
        evaluate()
    default: break
    }
}

func timer(_ seconds: Double, _ handler: @escaping () -> Void) -> DispatchSourceTimer {
    let source = DispatchSource.makeTimerSource(queue: .main)
    source.schedule(deadline: .now(), repeating: seconds, leeway: timerLeeway)
    source.setEventHandler(handler: handler)
    source.resume()
    return source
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
    let counts = Group.allCases.map { "\($0.rawValue) \(sensors.keys[$0]?.count ?? 0)" }.joined(separator: ", ")
    log("mode \(mode.rawValue); sensors: " + counts)
    if !sensors.missing.isEmpty { log("missing sensor keys: \(sensors.missing.joined(separator: " "))") }

    var signalSources: [DispatchSourceSignal] = []
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            release()
            log("exit: fans released")
            exit(0)
        }
        source.resume()
        signalSources.append(source)
    }

    var notifyPort: IONotificationPortRef?
    var notifier: io_object_t = 0
    rootPort = IORegisterForSystemPower(nil, &notifyPort, powerCallback, &notifier)
    if rootPort == 0 {
        log("cannot watch sleep; fans will not be released on sleep")
    } else {
        IONotificationPortSetDispatchQueue(notifyPort, .main)
    }

    evalTimer = timer(config.interval, evaluate)
    let stepTimer = timer(1, step)
    withExtendedLifetime((signalSources, stepTimer)) { dispatchMain() }
}

func daemonPID() -> pid_t? {
    let pgrep = Process()
    pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    pgrep.arguments = ["-f", "^\(daemonPath) run"]
    let output = Pipe()
    pgrep.standardOutput = output
    try? pgrep.run()
    pgrep.waitUntilExit()
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .split(separator: "\n").first.flatMap { pid_t($0) }
}

func setMode(_ newMode: Mode) {
    do {
        try FileManager.default.createDirectory(atPath: configDir(), withIntermediateDirectories: true)
        try (newMode.rawValue + "\n").write(toFile: modePath, atomically: false, encoding: .utf8)
    } catch { die("cannot write \(modePath): \(error)") }
    // Under sudo, keep the file the user's so a later plain `thermod max` can still write it.
    let environment = ProcessInfo.processInfo.environment
    if let uid = environment["SUDO_UID"].flatMap(uid_t.init), let gid = environment["SUDO_GID"].flatMap(gid_t.init) {
        chown(modePath, uid, gid)
    }
    let what = [Mode.auto: "rules control the fans", .max: "fans at full speed", .system: "macOS controls the fans"][newMode]!
    print("mode \(newMode.rawValue): \(what)")
    if daemonPID() == nil { print("warning: daemon not running; start it with `thermod restart` or sudo ./install.sh") }
}

func exec(_ argv: [String]) -> Never {
    var cArgv = argv.map { strdup($0) } + [nil]
    execvp(argv[0], &cArgv)
    die("cannot run \(argv[0]): \(String(cString: strerror(errno)))")
}

func launchctl(_ args: [String], sudo: Bool) -> Int32 {
    let process = Process()
    let elevate = sudo && getuid() != 0
    process.executableURL = URL(fileURLWithPath: elevate ? "/usr/bin/sudo" : "/bin/launchctl")
    process.arguments = (elevate ? ["/bin/launchctl"] : []) + args
    process.standardOutput = FileHandle.nullDevice
    do { try process.run() } catch { die("cannot run launchctl: \(error)") }
    process.waitUntilExit()
    return process.terminationStatus
}

func restart() -> Never {
    let plist = "/Library/LaunchDaemons/\(label).plist"
    guard FileManager.default.fileExists(atPath: plist) else { die("not installed; run sudo ./install.sh") }
    let loaded = launchctl(["print", "system/\(label)"], sudo: false) == 0
    let args = loaded ? ["kickstart", "-k", "system/\(label)"] : ["bootstrap", "system", plist]
    let result = launchctl(args, sudo: true)
    guard result == 0 else { die("launchctl \(args[0]) failed (\(result))") }
    sleep(restartSettleSeconds)
    print(daemonPID().map { "\(loaded ? "restarted" : "started"), pid \($0)" } ?? "not running, see \(logPath)")
    exec(["/usr/bin/tail", "-n", logRestartLines, logPath])
}

func groupTemps(_ temps: [Group: Double], separator: String) -> String {
    Group.allCases.map { "\($0.rawValue) \(fmt(temps[$0]))" }.joined(separator: separator)
}

func status() {
    let temps = sensors.sample()
    let profile = onBattery() ? "battery" : "adapter"
    print("daemon   \(daemonPID().map { "running, pid \($0)" } ?? "not running")")
    print("mode     \(readMode(modePath).rawValue)")
    print("power    \(profile)")
    do {
        let rules = try Config.load(rulesPath)
        print("rule     \(describe(rules.pick(temps, profile: profile), temps))")
    } catch {
        print("rule     \(error)")
    }
    for fan in Fan.all() {
        let state = fan.forced ? String(format: "forced, target %.0f", read("F\(fan.index)Tg") ?? 0) : "macOS"
        print(String(format: "fan %d    %4.0f rpm  %@  (%.0f-%.0f)", fan.index, fan.rpm, state, fan.min, fan.max))
    }
    print(groupTemps(temps, separator: "  "))
}

func trace() -> Never {
    setvbuf(stdout, nil, _IOLBF, 0)
    let wall = DateFormatter()
    wall.dateFormat = "HH:mm:ss.S"
    let allFans = Fan.all()
    while true {
        let temps = sensors.sample()
        let fanStates = allFans.map { fan in
            String(format: "%@%4.0f/%4.0f", fan.forced ? "F" : "a", read("F\(fan.index)Tg") ?? -1, fan.rpm)
        }.joined(separator: " ")
        print("\(wall.string(from: Date())) \(fanStates)  " + groupTemps(temps, separator: " "))
        usleep(traceIntervalMicroseconds)
    }
}

func fanKeys(_ fan: Fan) -> [String] {
    ["F\(fan.index)Md", "F\(fan.index)Tg", "F\(fan.index)Ac"]
}

func dump() -> Never {
    setvbuf(stdout, nil, _IOLBF, 0)
    var temperatureKeys: [UInt32] = []
    for index in 0..<smc_key_count() {
        let key = smc_key_at(index)
        var value = SMCValue()
        if fourcc(key).hasPrefix("T"), smc_read(key, &value) == 0, fourcc(value.type) == "flt ", value.size == 4 {
            temperatureKeys.append(key)
        }
    }
    let allFans = Fan.all()
    print((["t"] + allFans.flatMap(fanKeys) + temperatureKeys.map(fourcc)).joined(separator: ","))
    while true {
        let fanValues = allFans.flatMap(fanKeys).map { String(format: "%.0f", read($0) ?? -1) }
        let temperatureValues = temperatureKeys.map { String(format: "%.2f", read($0) ?? 0) }
        print(([String(format: "%.2f", Date().timeIntervalSince1970)] + fanValues + temperatureValues).joined(separator: ","))
        usleep(traceIntervalMicroseconds)
    }
}

func keys(_ prefixes: [String]) {
    for index in 0..<smc_key_count() {
        let key = smc_key_at(index)
        let name = fourcc(key)
        guard prefixes.contains(where: name.hasPrefix) else { continue }
        var value = SMCValue()
        guard smc_read(key, &value) == 0 else { continue }
        print(name, fourcc(value.type), value.size, decode(value).map { String(format: "%.2f", $0) } ?? "-")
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
let command = args.isEmpty ? "status" : args.removeFirst()
rulesPath = (command == "run" || command == "status") && !args.isEmpty ? args[0] : configDir() + "/rules"
modePath = (rulesPath as NSString).deletingLastPathComponent + "/mode"

switch command {
case "status": status()
case "auto", "max", "system": setMode(Mode(rawValue: command)!)
case "restart": restart()
case "log": exec(["/usr/bin/tail", "-n", logFollowLines, "-f", logPath])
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
