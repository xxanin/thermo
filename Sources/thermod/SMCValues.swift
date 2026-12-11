import SMC

func fourcc(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

func fourcc(_ v: UInt32) -> String {
    String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }, as: UTF8.self)
}

func decode(_ v: SMCValue) -> Double? {
    let b = withUnsafeBytes(of: v.bytes) { Array($0.prefix(Int(v.size))) }
    let be = { b.reduce(0) { $0 << 8 | UInt64($1) } }
    switch fourcc(v.type) {
    case "flt " where b.count == 4: return Double(Float(bitPattern: b.withUnsafeBytes { $0.load(as: UInt32.self) }))
    case "ui8 ", "ui16", "ui32": return Double(be())
    case "sp78" where b.count == 2: return Double(Int16(bitPattern: UInt16(be()))) / 256
    case "fpe2" where b.count == 2: return Double(be()) / 4
    default: return nil
    }
}

func read(_ key: String) -> Double? {
    var v = SMCValue()
    return smc_read(fourcc(key), &v) == 0 ? decode(v) : nil
}

func read(_ key: UInt32) -> Double? {
    var v = SMCValue()
    return smc_read(key, &v) == 0 ? decode(v) : nil
}

@discardableResult
func write(_ key: String, float x: Float) -> Int32 {
    var v = SMCValue()
    v.key = fourcc(key)
    v.type = fourcc("flt ")
    v.size = 4
    withUnsafeMutableBytes(of: &v.bytes) { $0.storeBytes(of: x.bitPattern, as: UInt32.self) }
    return smc_write(&v)
}

@discardableResult
func write(_ key: String, byte x: UInt8) -> Int32 {
    var v = SMCValue()
    v.key = fourcc(key)
    v.type = fourcc("ui8 ")
    v.size = 1
    v.bytes.0 = x
    return smc_write(&v)
}
