import Foundation

/// A bencoded value, the format BitTorrent's DHT speaks (BEP 3).
indirect enum BValue: Equatable, Sendable {
    case int(Int)
    case bytes(Data)
    case list([BValue])
    case dict([String: BValue])

    init(_ s: String) { self = .bytes(Data(s.utf8)) }

    var data: Data? { if case .bytes(let d) = self { return d }; return nil }
    var string: String? { data.flatMap { String(data: $0, encoding: .utf8) } }
    var int: Int? { if case .int(let i) = self { return i }; return nil }
    var list: [BValue]? { if case .list(let l) = self { return l }; return nil }
    var dict: [String: BValue]? { if case .dict(let d) = self { return d }; return nil }
    subscript(key: String) -> BValue? { dict?[key] }
}

enum Bencode {
    static func encode(_ v: BValue) -> Data {
        var out = Data()
        write(v, into: &out)
        return out
    }

    private static func write(_ v: BValue, into out: inout Data) {
        switch v {
        case .int(let i):
            out.append(contentsOf: Array("i\(i)e".utf8))
        case .bytes(let d):
            out.append(contentsOf: Array("\(d.count):".utf8))
            out.append(d)
        case .list(let l):
            out.append(UInt8(ascii: "l"))
            for x in l { write(x, into: &out) }
            out.append(UInt8(ascii: "e"))
        case .dict(let d):
            out.append(UInt8(ascii: "d"))
            // Keys sorted as raw byte strings.
            for k in d.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
                write(.bytes(Data(k.utf8)), into: &out)
                write(d[k]!, into: &out)
            }
            out.append(UInt8(ascii: "e"))
        }
    }

    static func decode(_ data: Data) -> BValue? {
        let bytes = [UInt8](data)
        var i = 0
        guard let v = read(bytes, &i, depth: 0) else { return nil }
        return v
    }

    private static func read(_ b: [UInt8], _ i: inout Int, depth: Int) -> BValue? {
        guard i < b.count, depth < 32 else { return nil }
        switch b[i] {
        case UInt8(ascii: "i"):
            i += 1
            var neg = false
            if i < b.count && b[i] == UInt8(ascii: "-") { neg = true; i += 1 }
            var n = 0
            var digits = 0
            while i < b.count, b[i] >= 48, b[i] <= 57 {
                n = n &* 10 &+ Int(b[i] - 48)
                i += 1
                digits += 1
            }
            guard digits > 0, i < b.count, b[i] == UInt8(ascii: "e") else { return nil }
            i += 1
            // Wrapping negation: "i-9223372036854775808e" wraps `n` to Int.min, and `-n` would trap.
            return .int(neg ? 0 &- n : n)
        case UInt8(ascii: "l"):
            i += 1
            var out: [BValue] = []
            while i < b.count && b[i] != UInt8(ascii: "e") {
                guard let v = read(b, &i, depth: depth + 1) else { return nil }
                out.append(v)
            }
            guard i < b.count else { return nil }
            i += 1
            return .list(out)
        case UInt8(ascii: "d"):
            i += 1
            var out: [String: BValue] = [:]
            while i < b.count && b[i] != UInt8(ascii: "e") {
                guard case .bytes(let k)? = read(b, &i, depth: depth + 1), let v = read(b, &i, depth: depth + 1) else { return nil }
                out[String(decoding: k, as: UTF8.self)] = v
            }
            guard i < b.count else { return nil }
            i += 1
            return .dict(out)
        case 48...57:
            var n = 0
            while i < b.count, b[i] >= 48, b[i] <= 57 {
                n = n &* 10 &+ Int(b[i] - 48)
                guard n < 1 << 20 else { return nil }
                i += 1
            }
            guard i < b.count, b[i] == UInt8(ascii: ":"), i + 1 + n <= b.count else { return nil }
            i += 1
            let d = Data(b[i..<(i + n)])
            i += n
            return .bytes(d)
        default:
            return nil
        }
    }
}
