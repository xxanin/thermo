import Foundation

struct Rule: Equatable {
    let profile: String
    let percent: Double
    let sensor: String
    let above: Double
}

struct Failure: Error, CustomStringConvertible { let description: String }

private let maxFileSize = 65536

// Root reads user-owned files: refuse FIFOs, devices and big files.
func readSmall(_ path: String) throws -> String {
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure(description: "\(path): \(String(cString: strerror(errno)))") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxFileSize else {
        throw Failure(description: "\(path): not a regular file under 64 KB")
    }
    return String(decoding: try handle.read(upToCount: maxFileSize) ?? Data(), as: UTF8.self)
}

struct Config {
    var interval = 10.0
    var ramp = 10.0
    var hyst = 3.0
    var rules: [Rule] = []

    private static let intervalRange = 1.0...60
    private static let rampRange = 0.0...60
    private static let hystRange = 0.0...20
    private static let percentRange = 0.0...100

    // Lines: `interval|ramp <secs>`, `hyst <°C>`, `<adapter|battery> <percent> <any|cpu|gpu|battery|ssd|board> <above °C>`.
    static func load(_ path: String) throws -> Config {
        var config = Config()
        let lines = try readSmall(path).split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).map(String.init)
            let bad = Failure(description: "\(path):\(index + 1): cannot parse line")
            func number(in range: ClosedRange<Double>) throws -> Double {
                guard fields.count == 2, let value = Double(fields[1]), range.contains(value) else { throw bad }
                return value
            }
            switch fields.first {
            case nil: continue
            case "interval": config.interval = try number(in: intervalRange)
            case "ramp": config.ramp = try number(in: rampRange)
            case "hyst": config.hyst = try number(in: hystRange)
            case "adapter", "battery":
                guard fields.count == 4, let percent = Double(fields[1]), percentRange.contains(percent),
                      let above = Double(fields[3]),
                      fields[2] == "any" || Group(rawValue: fields[2]) != nil else { throw bad }
                config.rules.append(Rule(profile: fields[0], percent: percent, sensor: fields[2], above: above))
            default: throw bad
            }
        }
        return config
    }

    // Highest matching rule wins. The fraction is dropped: 45.9° does not pass "above 45".
    // Rules at or below the active speed keep matching until hyst° under their limit, so fans step down late.
    func pick(_ temps: [Group: Double], profile: String, active: Rule? = nil) -> Rule? {
        let held = active?.profile == profile ? active!.percent : -1
        return rules.filter { rule in
            guard rule.profile == profile, let temperature = temp(rule.sensor, temps) else { return false }
            return temperature.rounded(.down) > rule.above - (rule.percent <= held ? hyst : 0)
        }.max { $0.percent < $1.percent }
    }
}

func temp(_ sensor: String, _ temps: [Group: Double]) -> Double? {
    sensor == "any" ? temps.values.max() : Group(rawValue: sensor).flatMap { temps[$0] }
}
