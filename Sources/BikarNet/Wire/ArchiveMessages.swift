import Foundation

/// The ledger's link messages (protocol 2.6; docs/ledger.md, "Link messages"). They go only to peers whose greeting
/// says they understand them (flag 32, an archive server; flag 64, a device that sends records), and an older
/// version never receives one: `Wire.frame` drops a kind it doesn't know.
///
/// | Kind | Payload |
/// |---|---|
/// | 19 offer | u8 n, n × (slot, version) |
/// | 20 want | u8 n, n × slot |
/// | 21 records | u8 n, n × (u16 length, signed record) |
/// | 22 ack | u8 n, n × id |
/// | 23 digests | u8 0 ask / 1 answer, u8 level, u16 node; an answer adds 16 × (u32 count, u64 sum) |
/// | 24 entries | u8 0 ask / 1 answer, u16 leaf, slot cursor; an answer adds u8 more, u8 n, n × (slot, version) |
/// | 25 busy | u8 the kind it answers, u16 seconds to wait |
///
/// Numbers are big-endian, slots 16 bytes, versions u64 milliseconds, ids 8 bytes. Every packet stays under 1,200
/// bytes. Readers are bounds-checked and return nil for anything short or out of range (bytes after the end are
/// ignored, as greetings' are, so a later version can add to the end).
public enum ArchiveWire {
    /// Room for a payload in one link packet.
    public static let room = Wire.maxPacket - Wire.linkHeader - LinkSecret.codeSize
    public static let maxOffer = 40
    public static let maxWant = 70
    public static let maxAck = 140
    public static let maxEntries = 40
    static let entrySize = ArchiveSlot.size + 8
    static let idSize = GossipStore.idSize

    public typealias Entry = ArchiveStore.Entry
    public typealias Digest = ArchiveStore.Digest

    // MARK: Offer, want, ack

    public static func offer(_ entries: [Entry]) -> Data {
        let list = entries.prefix(maxOffer)
        var w = ByteWriter(capacity: 1 + list.count * entrySize)
        w.u8(UInt8(list.count))
        for e in list { write(e, to: &w) }
        return w.data
    }

    public static func readOffer(_ data: Data) -> [Entry]? {
        var r = ByteReader(data)
        guard let n = r.u8(), Int(n) <= maxOffer else { return nil }
        return readEntries(Int(n), from: &r)
    }

    public static func want(_ slots: [ArchiveSlot]) -> Data {
        let list = slots.prefix(maxWant)
        var w = ByteWriter(capacity: 1 + list.count * ArchiveSlot.size)
        w.u8(UInt8(list.count))
        for s in list { w.bytes(s.data) }
        return w.data
    }

    public static func readWant(_ data: Data) -> [ArchiveSlot]? {
        var r = ByteReader(data)
        guard let n = r.u8(), Int(n) <= maxWant else { return nil }
        var out: [ArchiveSlot] = []
        for _ in 0..<n {
            guard let b = r.bytes(ArchiveSlot.size), let s = ArchiveSlot(b) else { return nil }
            out.append(s)
        }
        return out
    }

    public static func ack(_ ids: [Data]) -> Data {
        let list = ids.filter { $0.count == idSize }.prefix(maxAck)
        var w = ByteWriter(capacity: 1 + list.count * idSize)
        w.u8(UInt8(list.count))
        for id in list { w.bytes(id) }
        return w.data
    }

    public static func readAck(_ data: Data) -> [Data]? {
        var r = ByteReader(data)
        guard let n = r.u8(), Int(n) <= maxAck else { return nil }
        var out: [Data] = []
        for _ in 0..<n {
            guard let id = r.bytes(idSize) else { return nil }
            out.append(id)
        }
        return out
    }

    // MARK: Records

    /// As many of `raws` as fit one packet, in order, and how many that was. A record too big for any packet is
    /// skipped (and counted, so the caller moves past it).
    public static func records(_ raws: [Data]) -> (data: Data, count: Int) {
        var w = ByteWriter(capacity: room)
        w.u8(0)
        var n = 0, used = 0
        for raw in raws {
            guard n < 255 else { break }
            if raw.count > 65_535 || 1 + 2 + raw.count > room {
                used += 1
                continue
            }
            if w.data.count + 2 + raw.count > room { break }
            w.blob(raw)
            n += 1
            used += 1
        }
        var data = w.data
        data[data.startIndex] = UInt8(n)
        return (data, used)
    }

    public static func readRecords(_ data: Data) -> [Data]? {
        var r = ByteReader(data)
        guard let n = r.u8() else { return nil }
        var out: [Data] = []
        for _ in 0..<n {
            guard let raw = r.blob(), !raw.isEmpty else { return nil }
            out.append(raw)
        }
        return out
    }

    // MARK: Digests

    public enum Digests: Equatable, Sendable {
        case ask(level: UInt8, node: UInt16)
        case answer(level: UInt8, node: UInt16, digests: [Digest])
    }

    /// Whether a node of the digest tree exists: the root (level 0, node 0), 16 nodes below it, 256 below those.
    static func isNode(level: UInt8, node: UInt16) -> Bool {
        switch level {
        case 0: node == 0
        case 1: node < 16
        case 2: node < 256
        default: false
        }
    }

    public static func digests(_ d: Digests) -> Data {
        var w = ByteWriter(capacity: 4 + 16 * 12)
        switch d {
        case .ask(let level, let node):
            w.u8(0)
            w.u8(level)
            w.u16(node)
        case .answer(let level, let node, let digests):
            w.u8(1)
            w.u8(level)
            w.u16(node)
            for i in 0..<16 {
                let g = i < digests.count ? digests[i] : Digest()
                w.u32(g.count)
                w.u64(g.sum)
            }
        }
        return w.data
    }

    public static func readDigests(_ data: Data) -> Digests? {
        var r = ByteReader(data)
        guard let kind = r.u8(), kind <= 1, let level = r.u8(), let node = r.u16(), isNode(level: level, node: node) else { return nil }
        if kind == 0 { return .ask(level: level, node: node) }
        var out: [Digest] = []
        for _ in 0..<16 {
            guard let c = r.u32(), let s = r.u64() else { return nil }
            out.append(Digest(count: c, sum: s))
        }
        return .answer(level: level, node: node, digests: out)
    }

    // MARK: Entries

    public enum Entries: Equatable, Sendable {
        case ask(leaf: UInt16, cursor: ArchiveSlot)
        case answer(leaf: UInt16, cursor: ArchiveSlot, more: Bool, entries: [Entry])
    }

    public static func entries(_ e: Entries) -> Data {
        var w = ByteWriter(capacity: 22 + maxEntries * entrySize)
        switch e {
        case .ask(let leaf, let cursor):
            w.u8(0)
            w.u16(leaf)
            w.bytes(cursor.data)
        case .answer(let leaf, let cursor, let more, let entries):
            let list = entries.prefix(maxEntries)
            w.u8(1)
            w.u16(leaf)
            w.bytes(cursor.data)
            w.u8(more ? 1 : 0)
            w.u8(UInt8(list.count))
            for e in list { write(e, to: &w) }
        }
        return w.data
    }

    public static func readEntries(_ data: Data) -> Entries? {
        var r = ByteReader(data)
        guard let kind = r.u8(), kind <= 1, let leaf = r.u16(), Int(leaf) < ArchiveStore.leafCount,
              let c = r.bytes(ArchiveSlot.size), let cursor = ArchiveSlot(c) else { return nil }
        if kind == 0 { return .ask(leaf: leaf, cursor: cursor) }
        guard let more = r.u8(), more <= 1, let n = r.u8(), Int(n) <= maxEntries, let list = readEntries(Int(n), from: &r) else { return nil }
        return .answer(leaf: leaf, cursor: cursor, more: more == 1, entries: list)
    }

    // MARK: Busy

    /// "Not now": the kind of request it answers, and how long to wait before asking again.
    public static func busy(answering kind: Wire.LinkKind, seconds: UInt16) -> Data {
        var w = ByteWriter(capacity: 3)
        w.u8(kind.rawValue)
        w.u16(max(seconds, 1))
        return w.data
    }

    public static func readBusy(_ data: Data) -> (kind: UInt8, seconds: UInt16)? {
        var r = ByteReader(data)
        guard let kind = r.u8(), let seconds = r.u16() else { return nil }
        return (kind, seconds)
    }

    // MARK: Shared

    private static func write(_ e: Entry, to w: inout ByteWriter) {
        w.bytes(e.slot.data)
        w.u64(e.version)
    }

    private static func readEntries(_ n: Int, from r: inout ByteReader) -> [Entry]? {
        var out: [Entry] = []
        for _ in 0..<n {
            guard let b = r.bytes(ArchiveSlot.size), let s = ArchiveSlot(b), let v = r.u64() else { return nil }
            out.append(Entry(slot: s, version: v))
        }
        return out
    }
}
