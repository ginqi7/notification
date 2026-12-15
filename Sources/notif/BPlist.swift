import Foundation

/// 极简 binary plist（`bplist00`）解析器。
///
/// 为什么不用 `PropertyListSerialization`：
/// - 它会把 `NSKeyedArchiver` 归档里的 UID 解析成私有类型 `CFKeyedArchiverUID`，
///   Swift 侧无法取值；
/// - 先转 XML 也没用（CF 会认出 `{"CF$UID": N}` 又还原成 UID）。
///
/// 所以直接按 bplist 规范解析，UID 用 `UIDRef` 表示。
enum BPlist {
    struct UIDRef: Hashable {
        let index: Int
    }

    enum Failure: Error, CustomStringConvertible {
        case notBinary
        case malformed(String)

        var description: String {
            switch self {
            case .notBinary: return "不是 binary plist"
            case .malformed(let s): return "bplist 结构异常: \(s)"
            }
        }
    }

    /// 解析任意 plist 文件：binary 用自带解析器，其他格式回落到 PropertyListSerialization。
    static func parse(contentsOf url: URL) throws -> Any {
        let data = try Data(contentsOf: url)
        if data.starts(with: Array("bplist00".utf8)) {
            return try parse(data: data)
        }
        guard let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) else {
            throw Failure.notBinary
        }
        return plist
    }

    static func parse(data: Data) throws -> Any {
        let bytes = [UInt8](data)
        guard bytes.count > 8 + 32, bytes.starts(with: Array("bplist00".utf8)) else {
            throw Failure.notBinary
        }
        let trailerStart = bytes.count - 32
        let offsetIntSize = Int(bytes[trailerStart + 6])
        let objectRefSize = Int(bytes[trailerStart + 7])
        let numObjects = Int(beUInt(bytes, trailerStart + 8, 8))
        let topObject = Int(beUInt(bytes, trailerStart + 16, 8))
        let offsetTable = Int(beUInt(bytes, trailerStart + 24, 8))

        guard offsetIntSize > 0, objectRefSize > 0,
              numObjects > 0, topObject < numObjects,
              offsetTable > 0, offsetTable < trailerStart else {
            throw Failure.malformed("trailer 字段不合法")
        }

        var offsets = [Int]()
        offsets.reserveCapacity(numObjects)
        var cursor = offsetTable
        for _ in 0..<numObjects {
            guard cursor + offsetIntSize <= trailerStart else {
                throw Failure.malformed("offset table 越界")
            }
            offsets.append(Int(beUInt(bytes, cursor, offsetIntSize)))
            cursor += offsetIntSize
        }

        var cache: [Int: Any] = [:]
        var parser = Parser(bytes: bytes, offsets: offsets,
                            objectRefSize: objectRefSize, cache: cache)
        return try parser.object(at: topObject, depth: 0)
    }

    fileprivate static func beUInt(_ bytes: [UInt8], _ start: Int, _ size: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<size {
            value = (value << 8) | UInt64(bytes[start + i])
        }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        let offsets: [Int]
        let objectRefSize: Int
        var cache: [Int: Any]

        mutating func object(at index: Int, depth: Int) throws -> Any {
            guard depth < 64 else { throw Failure.malformed("嵌套过深") }
            guard index >= 0, index < offsets.count else {
                throw Failure.malformed("对象索引越界: \(index)")
            }
            if let cached = cache[index] { return cached }
            let result = try parseObject(at: offsets[index], depth: depth)
            cache[index] = result
            return result
        }

        private mutating func parseObject(at offset: Int, depth: Int) throws -> Any {
            guard offset < bytes.count else { throw Failure.malformed("对象偏移越界") }
            let marker = bytes[offset]
            let type = marker >> 4
            let low = Int(marker & 0x0F)

            switch type {
            case 0x0:  // 简单类型
                switch low {
                case 0x0: return NSNull()
                case 0x8: return false
                case 0x9: return true
                default: return NSNull()
                }

            case 0x1:  // 整数
                let size = 1 << low
                let start = offset + 1
                guard start + size <= bytes.count else { throw Failure.malformed("整数越界") }
                return Int(BPlist.beUInt(bytes, start, size))

            case 0x2:  // 浮点
                let size = 1 << low
                let start = offset + 1
                guard start + size <= bytes.count else { throw Failure.malformed("浮点越界") }
                if size == 4 {
                    let bits = UInt32(BPlist.beUInt(bytes, start, 4))
                    return Double(Float(bitPattern: bits))
                }
                let bits = BPlist.beUInt(bytes, start, 8)
                return Double(bitPattern: bits)

            case 0x3:  // 日期（2001 纪元）
                let start = offset + 1
                guard start + 8 <= bytes.count else { throw Failure.malformed("日期越界") }
                let bits = BPlist.beUInt(bytes, start, 8)
                return Time.fromAppleEpoch(Double(bitPattern: bits))

            case 0x4, 0x5, 0x6:  // data / ascii / utf16
                let (length, start) = try lengthAndStart(at: offset, low: low)
                if type == 0x4 {
                    guard start + length <= bytes.count else { throw Failure.malformed("data 越界") }
                    return Data(bytes[start..<(start + length)])
                }
                if type == 0x5 {
                    guard start + length <= bytes.count else { throw Failure.malformed("字符串越界") }
                    return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
                }
                guard start + length * 2 <= bytes.count else { throw Failure.malformed("utf16 越界") }
                var units = [UInt16]()
                units.reserveCapacity(length)
                for i in 0..<length {
                    let base = start + i * 2
                    units.append(UInt16(bytes[base]) << 8 | UInt16(bytes[base + 1]))
                }
                return String(decoding: units, as: UTF16.self)

            case 0x8:  // UID
                let size = low + 1
                let start = offset + 1
                guard start + size <= bytes.count else { throw Failure.malformed("UID 越界") }
                return UIDRef(index: Int(BPlist.beUInt(bytes, start, size)))

            case 0xA, 0xC:  // 数组
                let (count, start) = try lengthAndStart(at: offset, low: low)
                var items: [Any] = []
                items.reserveCapacity(count)
                for i in 0..<count {
                    let refStart = start + i * objectRefSize
                    guard refStart + objectRefSize <= bytes.count else {
                        throw Failure.malformed("数组引用越界")
                    }
                    let ref = Int(BPlist.beUInt(bytes, refStart, objectRefSize))
                    items.append(try object(at: ref, depth: depth + 1))
                }
                return items

            case 0xD:  // 字典
                let (count, start) = try lengthAndStart(at: offset, low: low)
                var dict: [String: Any] = [:]
                dict.reserveCapacity(count)
                for i in 0..<count {
                    let keyStart = start + i * objectRefSize
                    let valueStart = start + (count + i) * objectRefSize
                    guard valueStart + objectRefSize <= bytes.count else {
                        throw Failure.malformed("字典引用越界")
                    }
                    let keyRef = Int(BPlist.beUInt(bytes, keyStart, objectRefSize))
                    let valueRef = Int(BPlist.beUInt(bytes, valueStart, objectRefSize))
                    let key = try object(at: keyRef, depth: depth + 1)
                    let value = try object(at: valueRef, depth: depth + 1)
                    if let keyString = key as? String {
                        dict[keyString] = value
                    } else {
                        dict[String(describing: key)] = value
                    }
                }
                return dict

            default:
                throw Failure.malformed("不支持的对象类型 0x\(String(marker, radix: 16))")
            }
        }

        /// 解析「长度 + 内容起始偏移」。长度 ≥ 15 时，长度本身是一个整数对象。
        private mutating func lengthAndStart(at offset: Int, low: Int) throws -> (Int, Int) {
            if low != 0x0F {
                return (low, offset + 1)
            }
            let marker = bytes[offset + 1]
            guard marker >> 4 == 0x1 else {
                throw Failure.malformed("长度字段不是整数")
            }
            let size = 1 << Int(marker & 0x0F)
            let start = offset + 2
            guard start + size <= bytes.count else { throw Failure.malformed("长度越界") }
            return (Int(BPlist.beUInt(bytes, start, size)), start + size)
        }
    }
}
