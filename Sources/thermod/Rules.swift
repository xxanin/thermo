import Foundation

struct Rule: Equatable {
    let profile: String
    let percent: Double
    let sensor: String
    let above: Double
}

struct Failure: Error, CustomStringConvertible { let description: String }

// Root reads user-owned files: refuse FIFOs, devices and big files.
func readSmall(_ path: String) throws -> String {
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure(description: "\(path): \(String(cString: strerror(errno)))") }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= 65536 else {
        throw Failure(description: "\(path): not a regular file under 64 KB")
    }
    return String(decoding: try h.read(upToCount: 65536) ?? Data(), as: UTF8.self)
}

struct Config {
    var interval = 10.0
    var ramp = 10.0
    var hyst = 3.0
    var rules: [Rule] = []

    // Lines: `interval|ramp <secs>`, `hyst <°C>`, `<adapter|battery> <percent> <any|cpu|gpu|battery|ssd|board> <above °C>`.
    static func load(_ path: String) throws -> Config {
        var c = Config()
        for (n, line) in try readSmall(path).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let f = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).map(String.init)
            let bad = Failure(description: "\(path):\(n + 1): cannot parse line")
            switch f.first {
            case nil: continue
            case "interval": guard f.count == 2, let x = Double(f[1]), (1...60).contains(x) else { throw bad }; c.interval = x
            case "ramp": guard f.count == 2, let x = Double(f[1]), (0...60).contains(x) else { throw bad }; c.ramp = x
            case "hyst": guard f.count == 2, let x = Double(f[1]), (0...20).contains(x) else { throw bad }; c.hyst = x
            case "adapter", "battery":
                guard f.count == 4, let p = Double(f[1]), (0...100).contains(p), let t = Double(f[3]),
                      f[2] == "any" || Group(rawValue: f[2]) != nil else { throw bad }
                c.rules.append(Rule(profile: f[0], percent: p, sensor: f[2], above: t))
            default: throw bad
            }
        }
        return c
    }

    // Highest matching rule wins. The fraction is dropped: 45.9° does not pass "above 45".
    // Rules at or below the active speed keep matching until hyst° under their limit, so fans step down late.
    func pick(_ temps: [Group: Double], profile: String, active: Rule? = nil) -> Rule? {
        let held = active?.profile == profile ? active!.percent : -1
        return rules.filter { r in
            guard r.profile == profile, let t = temp(r.sensor, temps) else { return false }
            return t.rounded(.down) > r.above - (r.percent <= held ? hyst : 0)
        }.max { $0.percent < $1.percent }
    }
}

func temp(_ sensor: String, _ temps: [Group: Double]) -> Double? {
    sensor == "any" ? temps.values.max() : Group(rawValue: sensor).flatMap { temps[$0] }
}
