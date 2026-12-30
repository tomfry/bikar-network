import Foundation

/// The messages a node has seen, and the durable ones it keeps so that peers who missed them can catch up.
///
/// A message spreads by flooding: each node passes it to its links once. On a lossy network with few links that
/// can miss someone, and for a race result that isn't good enough. So durable messages are kept for a while, and
/// linked peers compare notes every few seconds:
///
/// 1. **Summary.** "Here's what I hold": for each recent stretch of time (a bucket), how many messages and a
///    checksum of their ids. A few hundred bytes, however much is held.
/// 2. **Ids.** For any bucket where the two differ, the receiver sends the ids it holds there.
/// 3. **Want.** The first peer sends back the messages the other lacks, and asks for those it lacks itself.
///
/// Peers that agree exchange only the summary. A pure value: the node owns one and does the sending.
///
/// A message the store has no room for, or lets go to make room, stays listed by its id until it's out of date. So peers
/// that hold it see nothing to send us, and we don't ask for it again.
public struct GossipStore: Sendable {
    public struct Entry: Sendable {
        public var raw: Data
        public var channel: UInt8
        public var everywhere: Bool
        /// The writer's clock on the message, milliseconds since 1970: every peer files it under the same bucket.
        public var time: UInt64
        public var writer: Data
        /// The body it's one of many copies of (`insert`).
        var copyOf: Data?
    }

    /// One bucket's worth of what a peer holds: enough to tell whether two peers hold the same.
    public struct Digest: Equatable, Sendable {
        public var bucket: UInt32
        public var count: UInt16
        public var checksum: UInt64
    }

    /// How long a durable message is kept and offered, in seconds.
    public var keep: Double
    /// The length of a bucket, in seconds.
    public var bucketSeconds: Double
    /// A message dated further ahead of our clock than this is refused (a clock that wrong would never expire).
    public var maxAhead: Double = 120
    /// The most messages kept in all, and from any one writer: whatever anyone sends, the store stays bounded.
    /// (An honest rider writes a few dozen in the time they're kept.)
    public var maxEntries = 5_000
    public var maxPerWriter = 100
    public var maxBytesPerWriter = 64 * 1024
    /// The most bytes of messages kept in all.
    public var maxBytes = 4_000_000
    public static let idSize = 8
    private var perWriter: [Data: (count: Int, bytes: Int)] = [:]
    public private(set) var bytes = 0
    /// Times room has been made, which means going through everything held.
    private(set) var roomsMade = 0

    private var seen: [Data: Double] = [:]
    private var entries: [Data: Entry] = [:]
    /// Messages listed but not held (at most `maxEntries`).
    private struct Listed: Sendable {
        var channel: UInt8
        var everywhere: Bool
        var time: UInt64
    }
    private var listed: [Data: Listed] = [:]
    /// The message held for each body that only one copy is kept of.
    private var copies: [Data: Data] = [:]
    // Each id belongs to one group in its bucket: its channel, or nil for items that go everywhere.
    // Keep the XOR alongside the ids so a summary reads two counts and checksums per bucket, even on a
    // relay holding tens of thousands of messages. XOR removes an id just as it adds one.
    private struct Group: Sendable {
        var ids: Set<Data> = []
        var checksum: UInt64 = 0

        mutating func insert(_ id: Data) {
            ids.insert(id)
            checksum ^= id.readBE(UInt64.self, at: 0)
        }

        mutating func remove(_ id: Data) {
            ids.remove(id)
            checksum ^= id.readBE(UInt64.self, at: 0)
        }
    }
    private var buckets: [UInt32: [UInt8?: Group]] = [:]

    public init(keep: Double = 20 * 60, bucketSeconds: Double = 30) {
        self.keep = keep
        self.bucketSeconds = bucketSeconds
    }

    public var count: Int { entries.count }

    /// A message's id: the first eight bytes of the hash of the whole signed packet.
    public static func id(of raw: Data) -> Data { Data(raw.sha256().prefix(idSize)) }

    func bucket(of time: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: time / UInt64(bucketSeconds * 1000)) }

    /// Notes a message. False if it has been seen before (so it's delivered and passed on only once). A durable
    /// one is kept, unless it's too old or dated in the future. `now` is our clock, seconds since 1970. `copyOf`: what
    /// marks it as one of many copies of the same thing, of which only the newest is kept.
    ///
    /// A full store makes room by letting go the oldest messages of the writers who fill most of it, so a few of them can't
    /// keep everyone else's out.
    public mutating func insert(id: Data, raw: Data, channel: UInt8, everywhere: Bool, durable: Bool, time: UInt64, now: Double,
                                writer: Data = Data(), copyOf: Data? = nil) -> Bool {
        guard seen[id] == nil else { return false }
        seen[id] = now
        guard durable, isCurrent(time, now) else { return true }
        let what = Listed(channel: channel, everywhere: everywhere, time: time)
        if let copyOf, let other = copies[copyOf], let held = entries[other] {
            // Every node keeps the same one: the newest, and of two signed at the same moment the larger id.
            guard time != held.time ? time > held.time : other.lexicographicallyPrecedes(id) else {
                list(id, what)
                return true
            }
            letGo(other)
        }
        let theirs = perWriter[writer] ?? (0, 0)
        guard writer.isEmpty || (theirs.count < maxPerWriter && theirs.bytes + raw.count <= maxBytesPerWriter) else {
            list(id, what)
            return true
        }
        if entries.count >= maxEntries || bytes + raw.count > maxBytes { makeRoom(for: raw.count) }
        guard entries.count < maxEntries, bytes + raw.count <= maxBytes else {
            list(id, what)
            return true
        }
        entries[id] = Entry(raw: raw, channel: channel, everywhere: everywhere, time: time, writer: writer, copyOf: copyOf)
        // (Counted afresh: making room may have taken some of theirs.)
        let held = perWriter[writer] ?? (0, 0)
        perWriter[writer] = (held.count + 1, held.bytes + raw.count)
        bytes += raw.count
        if let copyOf { copies[copyOf] = id }
        buckets[bucket(of: time), default: [:]][everywhere ? nil : channel, default: Group()].insert(id)
        return true
    }

    /// Notes a message that isn't to be kept, whatever room there is (the app won't have it), so it isn't looked at again.
    public mutating func refuse(id: Data, channel: UInt8, everywhere: Bool, durable: Bool, time: UInt64, now: Double) {
        guard seen[id] == nil else { return }
        seen[id] = now
        if durable, isCurrent(time, now) { list(id, Listed(channel: channel, everywhere: everywhere, time: time)) }
    }

    private func isCurrent(_ time: UInt64, _ now: Double) -> Bool {
        let age = now - Double(time) / 1000
        return age < keep && age > -maxAhead
    }

    private mutating func list(_ id: Data, _ what: Listed) {
        guard listed.count < maxEntries else { return }
        listed[id] = what
        buckets[bucket(of: what.time), default: [:]][what.everywhere ? nil : what.channel, default: Group()].insert(id)
    }

    /// Takes a held message out (its id is still in its bucket).
    private mutating func drop(_ id: Data) -> Entry? {
        guard let e = entries.removeValue(forKey: id) else { return nil }
        bytes -= e.raw.count
        if var w = perWriter[e.writer] {
            w.count -= 1
            w.bytes -= e.raw.count
            perWriter[e.writer] = w.count > 0 ? w : nil
        }
        if let c = e.copyOf, copies[c] == id { copies[c] = nil }
        return e
    }

    private mutating func unlist(_ id: Data, time: UInt64, group: UInt8?) {
        let b = bucket(of: time)
        buckets[b]?[group]?.remove(id)
        if buckets[b]?[group]?.ids.isEmpty == true { buckets[b]?[group] = nil }
        if buckets[b]?.isEmpty == true { buckets[b] = nil }
    }

    private mutating func letGo(_ id: Data) {
        guard let e = drop(id) else { return }
        if listed.count < maxEntries {
            listed[id] = Listed(channel: e.channel, everywhere: e.everywhere, time: e.time)
        } else {
            unlist(id, time: e.time, group: e.everywhere ? nil : e.channel)
        }
    }

    /// Lets go a sixteenth of what the store may hold (so this needn't be done for every message), bringing down the
    /// writers who hold most, each to the same level, their oldest messages first. Between writers who hold the same,
    /// the one whose latest message is oldest goes first.
    private mutating func makeRoom(for size: Int) {
        roomsMade += 1
        let byBytes = bytes + size > maxBytes
        let need = byBytes ? max(maxBytes / 16, size) : max(maxEntries / 16, 1)
        struct Message { var id: Data, time: UInt64, weight: Int }
        struct Writer { var list: [Message] = [], weight = 0, latest: UInt64 = 0 }
        var byWriter: [Data: Writer] = [:]
        for (id, e) in entries {
            let weight = byBytes ? e.raw.count : 1
            byWriter[e.writer, default: Writer()].list.append(Message(id: id, time: e.time, weight: weight))
            byWriter[e.writer]!.weight += weight
            byWriter[e.writer]!.latest = max(byWriter[e.writer]!.latest, e.time)
        }
        let writers = byWriter.values.sorted { (a: Writer, b: Writer) -> Bool in
            a.weight != b.weight ? a.weight > b.weight : a.latest < b.latest
        }
        // The level that frees enough: the first so many writers, brought down to it.
        var level = 0, sum = 0
        for (i, w) in writers.enumerated() {
            sum += w.weight
            let next = i + 1 < writers.count ? writers[i + 1].weight : 0
            if sum - (i + 1) * next >= need {
                level = max(0, (sum - need) / (i + 1))
                break
            }
        }
        var freed = 0
        for w in writers {
            var left = w.weight
            guard left > level else { return }
            for m in w.list.sorted(by: { $0.time < $1.time }) where left > level {
                guard freed < need else { return }
                letGo(m.id)
                left -= m.weight
                freed += m.weight
            }
        }
    }

    public func contains(_ id: Data) -> Bool { seen[id] != nil }
    public func raw(_ id: Data) -> Data? { entries[id]?.raw }

    /// Forgets what's too old to matter: kept messages past `keep`, and the memory of having seen the rest
    /// (after a few minutes nobody is still passing them round).
    public mutating func prune(now: Double) {
        let cutoff = UInt64(max(now - keep, 0) * 1000)
        for (id, e) in entries where e.time < cutoff {
            _ = drop(id)
            unlist(id, time: e.time, group: e.everywhere ? nil : e.channel)
        }
        for (id, l) in listed where l.time < cutoff {
            listed[id] = nil
            unlist(id, time: l.time, group: l.everywhere ? nil : l.channel)
        }
        // A writer's clock may be ahead of ours. Never forget an id while its message is still held, or listed.
        seen = seen.filter { now - $0.value < 180 || entries[$0.key] != nil || listed[$0.key] != nil }
    }

    /// What we hold that concerns a channel, bucket by bucket, newest first, at most `limit` buckets.
    public func summary(channel: UInt8, limit: Int = 48) -> [Digest] {
        var out: [Digest] = []
        for b in buckets.keys.sorted(by: >) {
            let local = buckets[b]?[channel], global = buckets[b]?[nil]
            let count = (local?.ids.count ?? 0) + (global?.ids.count ?? 0)
            guard count > 0 else { continue }
            let sum = (local?.checksum ?? 0) ^ (global?.checksum ?? 0)
            out.append(Digest(bucket: b, count: UInt16(truncatingIfNeeded: count), checksum: sum))
            if out.count >= limit { break }
        }
        return out
    }

    /// The buckets where a peer's summary and ours differ, including ones only we hold.
    public func differing(from theirs: [Digest], channel: UInt8) -> [UInt32] {
        let mine = Dictionary(uniqueKeysWithValues: summary(channel: channel).map { ($0.bucket, $0) })
        let them = Dictionary(theirs.map { ($0.bucket, $0) }) { a, _ in a }
        var out: Set<UInt32> = []
        for (b, d) in them where mine[b] != d { out.insert(b) }
        for b in mine.keys where them[b] == nil { out.insert(b) }
        return out.sorted(by: >)
    }

    /// The ids we list in a bucket for a channel, in order.
    public func ids(in bucket: UInt32, channel: UInt8) -> [Data] {
        let local = buckets[bucket]?[channel]?.ids ?? []
        let global = buckets[bucket]?[nil]?.ids ?? []
        return (Array(local) + global).sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// A stretch of a bucket's ids: every id a peer holds from `from` up to (not including) `upTo`. A busy bucket
    /// is sent as several, each small enough for one packet.
    public struct IDRange: Equatable, Sendable {
        public var bucket: UInt32
        public var from: Data
        public var upTo: Data
        public var ids: [Data]

        public func covers(_ id: Data) -> Bool {
            !id.lexicographicallyPrecedes(from) && (id.lexicographicallyPrecedes(upTo) || upTo == GossipStore.lastID)
        }
    }

    static let firstID = Data(count: idSize)
    static let lastID = Data(repeating: 0xFF, count: idSize)

    /// The ids we hold in a bucket for a channel, cut into ranges of at most `size`, which together cover every
    /// possible id (so the peer can tell what we lack as well as what we hold).
    public func ranges(in bucket: UInt32, channel: UInt8, size: Int = 120) -> [IDRange] {
        let all = ids(in: bucket, channel: channel)
        guard all.count > size else { return [IDRange(bucket: bucket, from: Self.firstID, upTo: Self.lastID, ids: all)] }
        var out: [IDRange] = []
        var i = 0
        while i < all.count {
            let end = min(i + size, all.count)
            out.append(IDRange(bucket: bucket, from: i == 0 ? Self.firstID : all[i], upTo: end < all.count ? all[end] : Self.lastID,
                               ids: Array(all[i..<end])))
            i = end
        }
        return out
    }

    /// A peer holds `theirs.ids` in that stretch of a bucket: what they lack that we have (to send), and what we
    /// lack (to ask for).
    public func reconcile(_ theirs: IDRange, channel: UInt8) -> (send: [Data], want: [Data]) {
        let them = Set(theirs.ids)
        // Only sort the missing ids in this range, not the whole bucket for every packet.
        let local = buckets[theirs.bucket]?[channel]?.ids ?? []
        let global = buckets[theirs.bucket]?[nil]?.ids ?? []
        let send = [local, global].joined().filter { theirs.covers($0) && !them.contains($0) && entries[$0] != nil }
        return (send.sorted { $0.lexicographicallyPrecedes($1) },
                them.filter { seen[$0] == nil }.sorted { $0.lexicographicallyPrecedes($1) })
    }

    // MARK: On the wire

    public static func encode(summary: [Digest], channel: UInt8) -> Data {
        var w = ByteWriter(capacity: 2 + summary.count * 14)
        w.u8(channel)
        w.u8(UInt8(min(summary.count, 80)))
        for d in summary.prefix(80) {
            w.u32(d.bucket)
            w.u16(d.count)
            w.u64(d.checksum)
        }
        return w.data
    }

    public static func decodeSummary(_ data: Data) -> (channel: UInt8, digests: [Digest])? {
        var r = ByteReader(data)
        guard let channel = r.u8(), let n = r.u8() else { return nil }
        var out: [Digest] = []
        for _ in 0..<n {
            guard let b = r.u32(), let c = r.u16(), let x = r.u64() else { return nil }
            out.append(Digest(bucket: b, count: c, checksum: x))
        }
        return (channel, out)
    }

    public static func encode(_ range: IDRange, channel: UInt8) -> Data {
        var w = ByteWriter(capacity: 24 + range.ids.count * idSize)
        w.u8(channel)
        w.u32(range.bucket)
        w.bytes(range.from.count == idSize ? range.from : firstID)
        w.bytes(range.upTo.count == idSize ? range.upTo : lastID)
        w.u8(UInt8(min(range.ids.count, 255)))
        for id in range.ids.prefix(255) where id.count == idSize { w.bytes(id) }
        return w.data
    }

    public static func decodeRange(_ data: Data) -> (channel: UInt8, range: IDRange)? {
        var r = ByteReader(data)
        guard let channel = r.u8(), let bucket = r.u32(), let from = r.bytes(idSize), let upTo = r.bytes(idSize), let n = r.u8() else { return nil }
        var ids: [Data] = []
        for _ in 0..<n {
            guard let id = r.bytes(idSize) else { return nil }
            ids.append(id)
        }
        return (channel, IDRange(bucket: bucket, from: from, upTo: upTo, ids: ids))
    }

    /// A plain list of ids: the messages a peer is asking for.
    public static func encode(wanted ids: [Data], limit: Int = 130) -> Data {
        var w = ByteWriter(capacity: 1 + ids.count * idSize)
        let list = ids.filter { $0.count == idSize }.prefix(limit)
        w.u8(UInt8(list.count))
        for id in list { w.bytes(id) }
        return w.data
    }

    public static func decodeWanted(_ data: Data) -> [Data] {
        var r = ByteReader(data)
        guard let n = r.u8() else { return [] }
        var out: [Data] = []
        for _ in 0..<n {
            guard let id = r.bytes(idSize) else { break }
            out.append(id)
        }
        return out
    }
}
