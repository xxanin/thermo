import Foundation
import IOKit.ps
import SMC

enum Group: String, CaseIterable {
    case cpu, gpu, battery, ssd, board
}

// Sensor keys on M2 Pro. Other Tp/Te keys are hotspots that spike at idle.
private let sensorKeys: [Group: [String]] = [
    .cpu: ["Tp05", "Tp0b", "Tp1F", "Tp1l", "Tp01", "Tp09", "Tp0X", "Tp0f", "Tp1B", "Tp1J", "Tp1h", "Tp1p"],
    .gpu: ["Tg0f", "Tg0j", "Tg1h", "Tg1l"],
    .battery: ["TB0T", "TB1T", "TB2T"],
    .ssd: ["TH0a"],
    .board: ["TaLP", "TaRF", "Ts0P", "Ts1P", "TCHP", "TPSP", "TaLT", "TaRT", "TW0P"],
]
// A power-gated core reads 0 or junk, so the SoC sensor TVV0 stands in for it.
private let gatedCore = "TVV0"
private let plausible = 15.0..<130.0

private func plausibleReading(_ key: String) -> Double? {
    read(key).flatMap { plausible.contains($0) ? $0 : nil }
}

struct Sensors {
    private(set) var keys: [Group: [String]] = [:]
    private(set) var missing: [String] = []

    init() {
        for group in Group.allCases {
            for key in sensorKeys[group]! {
                var value = SMCValue()
                if smc_read(fourcc(key), &value) == 0, fourcc(value.type) == "flt ", value.size == 4 {
                    keys[group, default: []].append(key)
                } else {
                    missing.append(key)
                }
            }
        }
    }

    func sample() -> [Group: Double] {
        let fallback = plausibleReading(gatedCore)
        return keys.compactMapValues { groupKeys in
            groupKeys.compactMap { key -> Double? in
                plausibleReading(key) ?? (key.hasPrefix("Tp") ? fallback : nil)
            }.max()
        }
    }
}

struct Fan {
    let index: Int
    let min: Double
    let max: Double

    var rpm: Double { read("F\(index)Ac") ?? 0 }
    var forced: Bool { read("F\(index)Md") == 1 }

    static func all() -> [Fan] {
        (0..<Int(read("FNum") ?? 0)).compactMap { index in
            guard let minRPM = read("F\(index)Mn"), let maxRPM = read("F\(index)Mx"), maxRPM > minRPM else { return nil }
            return Fan(index: index, min: minRPM, max: maxRPM)
        }
    }

    func set(_ rpm: Double) -> Int32 {
        if !forced {
            let result = write("F\(index)Md", byte: 1)
            if result != 0 { return result }
        }
        return write("F\(index)Tg", float: Float(rpm))
    }

    @discardableResult
    func release() -> Int32 { write("F\(index)Md", byte: 0) }
}

func onBattery() -> Bool {
    IOPSGetProvidingPowerSourceType(nil).takeUnretainedValue() as String == kIOPMBatteryPowerKey
}
