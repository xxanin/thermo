import SMC

func fourcc(_ name: String) -> UInt32 { name.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

func fourcc(_ code: UInt32) -> String {
    String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
}

private let fixedPoint78Scale = 256.0
private let fixedPoint2Scale = 4.0

func decode(_ value: SMCValue) -> Double? {
    let bytes = withUnsafeBytes(of: value.bytes) { Array($0.prefix(Int(value.size))) }
    let bigEndian = { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
    switch fourcc(value.type) {
    case "flt " where bytes.count == 4:
        return Double(Float(bitPattern: bytes.withUnsafeBytes { $0.load(as: UInt32.self) }))
    case "ui8 ", "ui16", "ui32": return Double(bigEndian())
    case "sp78" where bytes.count == 2: return Double(Int16(bitPattern: UInt16(bigEndian()))) / fixedPoint78Scale
    case "fpe2" where bytes.count == 2: return Double(bigEndian()) / fixedPoint2Scale
    default: return nil
    }
}

func read(_ key: String) -> Double? {
    read(fourcc(key))
}

func read(_ key: UInt32) -> Double? {
    var value = SMCValue()
    return smc_read(key, &value) == 0 ? decode(value) : nil
}

@discardableResult
func write(_ key: String, float number: Float) -> Int32 {
    var value = SMCValue()
    value.key = fourcc(key)
    value.type = fourcc("flt ")
    value.size = 4
    withUnsafeMutableBytes(of: &value.bytes) { $0.storeBytes(of: number.bitPattern, as: UInt32.self) }
    return smc_write(&value)
}

@discardableResult
func write(_ key: String, byte: UInt8) -> Int32 {
    var value = SMCValue()
    value.key = fourcc(key)
    value.type = fourcc("ui8 ")
    value.size = 1
    value.bytes.0 = byte
    return smc_write(&value)
}
