import Foundation
import IOKit.ps
import SMC

enum Group: String, CaseIterable {
    case cpu, gpu, battery, ssd, board
}

// Sensor keys on M2 Pro. Other Tp/Te keys are hotspots that spike at idle.
private let map: [Group: [String]] = [
    .cpu: ["Tp05", "Tp0b", "Tp1F", "Tp1l", "Tp01", "Tp09", "Tp0X", "Tp0f", "Tp1B", "Tp1J", "Tp1h", "Tp1p"],
    .gpu: ["Tg0f", "Tg0j", "Tg1h", "Tg1l"],
    .battery: ["TB0T", "TB1T", "TB2T"],
    .ssd: ["TH0a"],
    .board: ["TaLP", "TaRF", "Ts0P", "Ts1P", "TCHP", "TPSP", "TaLT", "TaRT", "TW0P"],
]
// A power-gated core reads 0 or junk, so the SoC sensor TVV0 stands in for it.
private let gatedCore = "TVV0"
private let plausible = 15.0..<130.0

struct Sensors {
    private(set) var keys: [Group: [String]] = [:]
    private(set) var missing: [String] = []

    init() {
        for g in Group.allCases {
            for k in map[g]! {
                var v = SMCValue()
                if smc_read(fourcc(k), &v) == 0, fourcc(v.type) == "flt ", v.size == 4 { keys[g, default: []].append(k) }
                else { missing.append(k) }
            }
        }
    }

    func sample() -> [Group: Double] {
        let fallback = read(gatedCore).flatMap { plausible.contains($0) ? $0 : nil }
        return keys.compactMapValues { ks in
            ks.compactMap { k -> Double? in
                let v = read(k).flatMap { plausible.contains($0) ? $0 : nil }
                return v ?? (k.hasPrefix("Tp") ? fallback : nil)
            }.max()
        }
    }
}

struct Fan {
    let i: Int
    let min: Double
    let max: Double

    var rpm: Double { read("F\(i)Ac") ?? 0 }
    var forced: Bool { read("F\(i)Md") == 1 }

    static func all() -> [Fan] {
        (0..<Int(read("FNum") ?? 0)).compactMap { i in
            guard let lo = read("F\(i)Mn"), let hi = read("F\(i)Mx"), hi > lo else { return nil }
            return Fan(i: i, min: lo, max: hi)
        }
    }

    func set(_ rpm: Double) -> Int32 {
        if !forced {
            let r = write("F\(i)Md", byte: 1)
            if r != 0 { return r }
        }
        return write("F\(i)Tg", float: Float(rpm))
    }

    @discardableResult
    func release() -> Int32 { write("F\(i)Md", byte: 0) }
}

func onBattery() -> Bool {
    IOPSGetProvidingPowerSourceType(nil).takeUnretainedValue() as String == kIOPMBatteryPowerKey
}
