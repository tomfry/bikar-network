import Foundation

/// Where a record lives in the ledger (docs/ledger.md, "Records"): the first 16 bytes of
/// `SHA-256("bikar-slot" ‖ writer ‖ topic ‖ subject)`. A writer has one slot per subject of each topic (a course, a
/// map, a race), and a newer record replaces the older one in it.
///
/// Kept as two integers rather than `Data`: millions of them are hashed, sorted and compared, and the byte order of
/// the slot is the order of `(hi, lo)`.
public struct ArchiveSlot: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var hi: UInt64
    public var lo: UInt64

    public static let size = 16
    public static let zero = ArchiveSlot(hi: 0, lo: 0)

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// Sixteen bytes off the wire; nil for any other length.
    public init?(_ data: Data) {
        guard data.count == Self.size else { return nil }
        hi = data.readBE(UInt64.self, at: 0)
        lo = data.readBE(UInt64.self, at: 8)
    }

    public init(writer: Data, topic: UInt8, subject: Data) {
        var d = Data("bikar-slot".utf8)
        d.append(writer)
        d.append(topic)
        d.append(subject)
        let h = d.sha256()
        self.init(hi: h.readBE(UInt64.self, at: 0), lo: h.readBE(UInt64.self, at: 8))
    }

    public var data: Data {
        var d = Data(capacity: Self.size)
        d.appendBE(hi)
        d.appendBE(lo)
        return d
    }

    public static func < (a: ArchiveSlot, b: ArchiveSlot) -> Bool { a.hi != b.hi ? a.hi < b.hi : a.lo < b.lo }

    /// Which of the digest tree's 4,096 leaves it's in: its first 12 bits.
    public var leaf: Int { Int(hi >> 52) }

    /// The slot after this one, for a cursor that carries on from it (nil after the very last).
    public var next: ArchiveSlot? {
        if lo != .max { return ArchiveSlot(hi: hi, lo: lo + 1) }
        return hi == .max ? nil : ArchiveSlot(hi: hi + 1, lo: 0)
    }

    public var description: String { data.hex }
}

/// A ledger, or a device's outbox: signed records by slot, the newest of each.
///
/// Merging two copies is keeping the newest record of each slot (by its signed time, then the larger id), so every
/// copy that has seen the same records holds the same ledger, whatever order they came in. To find out cheaply where
/// two copies differ, the slots are split by their first 12 bits into 4,096 leaves, with two levels of 16 above them
/// (the **digest tree**). A part of the tree's digest is how many records it holds and the wrapping sum of a mark of
/// each (`mark`), so it doesn't depend on order, and it's kept up to date as records come and go.
///
/// A device's outbox is the same store holding only its own records, and for each the servers that took it
/// (`Delivery`): a record taken by two servers (or one, for a week) isn't offered again until a newer one replaces it.
///
/// A pure value: the node owns one and does the sending (`MeshNode+Archive`).
public struct ArchiveStore: Sendable {
    public struct Record: Sendable, Equatable {
        /// The signed item, exactly as its writer signed it (`MeshNode.sign`).
        public var raw: Data
        /// The first 8 bytes of the SHA-256 of `raw`, as gossip ids are.
        public var id: Data
        public var writer: Data
        public var topic: UInt8
        /// When its writer signed it, milliseconds since 1970: its version.
        public var time: UInt64

        public init(raw: Data, writer: Data, topic: UInt8, time: UInt64) {
            self.raw = raw
            id = GossipStore.id(of: raw)
            self.writer = writer
            self.topic = topic
            self.time = time
        }

        /// Newer than another record in the same slot: signed later, or at the same moment with the larger id.
        public func isNewer(than other: Record) -> Bool {
            time != other.time ? time > other.time : other.id.lexicographicallyPrecedes(id)
        }
    }

    /// A part of the digest tree: how many records it holds, and the wrapping sum of their marks.
    public struct Digest: Equatable, Sendable {
        public var count: UInt32
        public var sum: UInt64
        public init(count: UInt32 = 0, sum: UInt64 = 0) {
            self.count = count
            self.sum = sum
        }
    }

    /// A slot and the version held in it, as offers and leaf entries carry them.
    public struct Entry: Equatable, Hashable, Sendable {
        public var slot: ArchiveSlot
        public var version: UInt64
        public init(slot: ArchiveSlot, version: UInt64) {
            self.slot = slot
            self.version = version
        }
    }

    /// Who has taken one of a device's own records, and when (wall-clock seconds), and when it was last offered.
    public struct Delivery: Sendable, Equatable {
        public var takenBy: [Data: Double] = [:]
        public var lastOffered: Double = 0
        public init(takenBy: [Data: Double] = [:], lastOffered: Double = 0) {
            self.takenBy = takenBy
            self.lastOffered = lastOffered
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Kept: new to the slot, or newer than what was there.
        case stored(replaced: Bool)
        /// The slot already holds this record, or a newer one.
        case held
        /// The writer already fills as many slots as it's allowed.
        case writerFull
        /// The store is at its limit.
        case full

        public var isStored: Bool {
            if case .stored = self { return true }
            return false
        }
    }

    public static let leafCount = 4096

    /// The most slots one writer may fill, and the most records and bytes in all: whatever anyone sends, the
    /// store stays bounded. A newer version of a slot already held is always taken.
    public var maxPerWriter = 5_000
    public var maxRecords = 20_000_000
    /// Writers allowed `maxPerExempt` slots instead (a tally server's key): asked only once a writer is at the usual
    /// allowance, so it's cheap.
    public var exempt: (@Sendable (Data) -> Bool)?
    public var maxPerExempt = 2_000_000
    public var maxBytes = 8_000_000_000
    /// Keep an index of records by id and a delivery for each (an outbox: acks name records by id).
    public var tracksDeliveries = false

    private struct Held: Sendable {
        var record: Record
        var mark: UInt64
    }

    private var held: [ArchiveSlot: Held] = [:]
    private var perWriter: [Data: Int] = [:]
    public private(set) var perTopic: [UInt8: Int] = [:]
    public private(set) var bytes = 0
    /// Each leaf's slots, in order (for its entries, from a cursor).
    private var leaves = [[ArchiveSlot]](repeating: [], count: leafCount)
    private var leafDigests = [Digest](repeating: Digest(), count: leafCount)
    private var midDigests = [Digest](repeating: Digest(), count: 256)
    private var topDigests = [Digest](repeating: Digest(), count: 16)
    private var byID: [Data: ArchiveSlot] = [:]
    public private(set) var deliveries: [ArchiveSlot: Delivery] = [:]

    public init() {}

    public var count: Int { held.count }
    /// How many writers have records here.
    public var writerCount: Int { perWriter.count }
    public var isEmpty: Bool { held.isEmpty }
    public func record(at slot: ArchiveSlot) -> Record? { held[slot]?.record }
    public var slots: [ArchiveSlot] { Array(held.keys) }
    /// Every record, in no particular order.
    public var records: [Record] { held.values.map(\.record) }
    public func slot(ofID id: Data) -> ArchiveSlot? { byID[id] }
    /// The digest of the whole store.
    public var root: Digest { topDigests.reduce(into: Digest()) { $0.count &+= $1.count; $0.sum &+= $1.sum } }

    /// The mark a record adds to its part of the tree: the first 8 bytes of `SHA-256(slot ‖ version)`.
    public static func mark(_ slot: ArchiveSlot, version: UInt64) -> UInt64 {
        var d = slot.data
        d.appendBE(version)
        return d.sha256().readBE(UInt64.self, at: 0)
    }

    // MARK: Keeping records

    /// Keeps a record in its slot if it's newer than what's there (the caller has checked it: its signature, its
    /// subject, which gave the slot).
    @discardableResult
    public mutating func insert(_ record: Record, at slot: ArchiveSlot) -> Outcome {
        if let old = held[slot] {
            guard record.isNewer(than: old.record) else { return .held }
            guard bytes - old.record.raw.count + record.raw.count <= maxBytes else { return .full }
            let mark = Self.mark(slot, version: record.time)
            adjust(slot.leaf, mark: old.mark, by: -1)
            adjust(slot.leaf, mark: mark, by: 1)
            bytes += record.raw.count - old.record.raw.count
            held[slot] = Held(record: record, mark: mark)
            if tracksDeliveries {
                byID[old.record.id] = nil
                byID[record.id] = slot
                deliveries[slot] = Delivery()
            }
            return .stored(replaced: true)
        }
        guard held.count < maxRecords, bytes + record.raw.count <= maxBytes else { return .full }
        let filled = perWriter[record.writer, default: 0]
        guard filled < maxPerWriter || (filled < maxPerExempt && exempt?(record.writer) == true) else { return .writerFull }
        let mark = Self.mark(slot, version: record.time)
        held[slot] = Held(record: record, mark: mark)
        perWriter[record.writer, default: 0] += 1
        perTopic[record.topic, default: 0] += 1
        bytes += record.raw.count
        let leaf = slot.leaf
        leaves[leaf].insert(slot, at: Self.lowerBound(leaves[leaf], slot))
        adjust(leaf, mark: mark, by: 1)
        if tracksDeliveries {
            byID[record.id] = slot
            deliveries[slot] = Delivery()
        }
        return .stored(replaced: false)
    }

    /// Takes a slot's record out (a device's outbox letting its oldest go).
    @discardableResult
    public mutating func remove(_ slot: ArchiveSlot) -> Record? {
        guard let h = held.removeValue(forKey: slot) else { return nil }
        let r = h.record
        perWriter[r.writer, default: 1] -= 1
        if perWriter[r.writer] == 0 { perWriter[r.writer] = nil }
        perTopic[r.topic, default: 1] -= 1
        if perTopic[r.topic] == 0 { perTopic[r.topic] = nil }
        bytes -= r.raw.count
        let leaf = slot.leaf
        let i = Self.lowerBound(leaves[leaf], slot)
        if i < leaves[leaf].count, leaves[leaf][i] == slot { leaves[leaf].remove(at: i) }
        adjust(leaf, mark: h.mark, by: -1)
        byID[r.id] = nil
        deliveries[slot] = nil
        return r
    }

    /// Makes room in a full ledger for a record of `writer`'s: lets go about a hundredth of it, so this isn't done for
    /// every record, and says what went. Riders this server has met (`known`) come before keys that only ever appear on
    /// records, which anyone can make by the thousand: for a rider's record those go first, the busiest keys first.
    /// Otherwise writers with more records than this one give up at most half the difference, the busiest first. A
    /// writer's oldest records go first, and an exempt writer's never do. Nothing goes if nobody has more than their share.
    public mutating func makeRoom(for writer: Data, known: (Data) -> Bool) -> [Entry] {
        let mine = perWriter[writer] ?? 0, isKnown = known(writer) || exempt?(writer) == true
        var givers: [(writer: Data, count: Int, known: Bool)] = []
        for (w, n) in perWriter where w != writer {
            let k = known(w)
            if k ? (isKnown && n > mine + 1) : (isKnown || n > mine + 1) { givers.append((w, n, k)) }
        }
        givers.sort { $0.known != $1.known ? !$0.known : $0.count > $1.count }
        let need = max(maxRecords / 100, 1)
        var give: [Data: Int] = [:], sum = 0
        for g in givers {
            guard sum < need else { break }
            if exempt?(g.writer) == true { continue }
            let n = min(isKnown && !g.known ? g.count : (g.count - mine) / 2, need - sum)
            give[g.writer] = n
            sum += n
        }
        guard !give.isEmpty else { return [] }
        var theirs: [Data: [Entry]] = [:]
        for (slot, h) in held where give[h.record.writer] != nil {
            theirs[h.record.writer, default: []].append(Entry(slot: slot, version: h.record.time))
        }
        var gone: [Entry] = []
        for (w, list) in theirs { gone += list.sorted { $0.version < $1.version }.prefix(give[w] ?? 0) }
        for e in gone { remove(e.slot) }
        return gone
    }

    /// The oldest records of a topic beyond the newest `keep` of it: what an outbox lets go.
    public func oldest(topic: UInt8, beyond keep: Int) -> [ArchiveSlot] {
        guard perTopic[topic, default: 0] > keep else { return [] }
        let mine = held.filter { $0.value.record.topic == topic }.sorted { $0.value.record.time > $1.value.record.time }
        return mine.dropFirst(keep).map(\.key)
    }

    /// The oldest records of all beyond the newest `keep`.
    public func oldest(beyond keep: Int) -> [ArchiveSlot] {
        guard held.count > keep else { return [] }
        return held.sorted { $0.value.record.time > $1.value.record.time }.dropFirst(keep).map(\.key)
    }

    private mutating func adjust(_ leaf: Int, mark: UInt64, by sign: Int) {
        func apply(_ d: inout Digest) {
            if sign > 0 {
                d.count &+= 1
                d.sum &+= mark
            } else {
                d.count &-= 1
                d.sum &-= mark
            }
        }
        apply(&leafDigests[leaf])
        apply(&midDigests[leaf >> 4])
        apply(&topDigests[leaf >> 8])
    }

    static func lowerBound(_ list: [ArchiveSlot], _ slot: ArchiveSlot) -> Int {
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid] < slot { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: The digest tree

    /// The 16 digests under a node of the tree: the root (level 0, node 0), one of the 16 below it (level 1), or one
    /// of the 256 below those (level 2, whose children are leaves). Nil for a node that doesn't exist.
    public func digests(level: Int, node: Int) -> [Digest]? {
        switch level {
        case 0 where node == 0: return topDigests
        case 1 where (0..<16).contains(node): return Array(midDigests[node * 16 ..< node * 16 + 16])
        case 2 where (0..<256).contains(node): return Array(leafDigests[node * 16 ..< node * 16 + 16])
        default: return nil
        }
    }

    /// Which of the 16 children of a node differ between a peer's digests and ours (all 16, if theirs isn't 16 long).
    public func differing(level: Int, node: Int, theirs: [Digest]) -> [Int] {
        guard let mine = digests(level: level, node: node), theirs.count == 16 else { return Array(0..<16) }
        return (0..<16).filter { mine[$0] != theirs[$0] }
    }

    /// A leaf's entries from `cursor` (inclusive), at most `limit`, in slot order; and whether there are more.
    public func entries(leaf: Int, from cursor: ArchiveSlot, limit: Int = 40) -> (entries: [Entry], more: Bool) {
        guard (0..<Self.leafCount).contains(leaf) else { return ([], false) }
        let list = leaves[leaf]
        let start = Self.lowerBound(list, cursor)
        let end = min(start + max(limit, 0), list.count)
        let out = list[start..<end].compactMap { s in held[s].map { Entry(slot: s, version: $0.record.time) } }
        return (out, end < list.count)
    }

    /// The slots among an offer where the version offered is newer than ours, or we hold none.
    public func wanted(_ offered: [Entry]) -> [ArchiveSlot] {
        offered.filter { e in held[e.slot].map { $0.record.time < e.version } ?? true }.map(\.slot)
    }

    /// A page of a peer's entries for a leaf (from `cursor`; with `more`, they reach only as far as its last slot):
    /// the slots where theirs is newer or we hold none (to ask for), and ours where we hold newer or they hold none
    /// (to offer them).
    public func compare(_ theirs: [Entry], leaf: Int, from cursor: ArchiveSlot, more: Bool) -> (want: [ArchiveSlot], offer: [Entry]) {
        guard (0..<Self.leafCount).contains(leaf) else { return ([], []) }
        let page = theirs.filter { $0.slot.leaf == leaf && $0.slot >= cursor }.sorted { $0.slot < $1.slot }
        let upTo: ArchiveSlot? = more ? page.last?.slot : nil
        let list = leaves[leaf]
        var i = Self.lowerBound(list, cursor), j = 0
        var want: [ArchiveSlot] = [], offer: [Entry] = []
        while true {
            let ours: ArchiveSlot? = i < list.count && (upTo.map { list[i] <= $0 } ?? true) ? list[i] : nil
            let them: Entry? = j < page.count ? page[j] : nil
            switch (ours, them) {
            case (nil, nil):
                return (want, offer)
            case (let s?, nil):
                offer.append(Entry(slot: s, version: held[s]?.record.time ?? 0))
                i += 1
            case (nil, let e?):
                want.append(e.slot)
                j += 1
            case (let s?, let e?):
                if s < e.slot {
                    offer.append(Entry(slot: s, version: held[s]?.record.time ?? 0))
                    i += 1
                } else if e.slot < s {
                    want.append(e.slot)
                    j += 1
                } else {
                    let v = held[s]?.record.time ?? 0
                    if e.version > v { want.append(s) } else if v > e.version { offer.append(Entry(slot: s, version: v)) }
                    i += 1
                    j += 1
                }
            }
        }
    }

    // MARK: Deliveries (an outbox)

    /// A server took one of our records (its ack named the record's id). The slot, if it's news.
    public mutating func noteTaken(id: Data, by server: Data, at wall: Double) -> ArchiveSlot? {
        guard let slot = byID[id], deliveries[slot]?.takenBy[server] == nil else { return nil }
        deliveries[slot, default: Delivery()].takenBy[server] = wall
        return slot
    }

    /// A server holds this version of the slot or a newer one: as good as taking ours.
    @discardableResult
    public mutating func noteHeld(_ slot: ArchiveSlot, version: UInt64, by server: Data, at wall: Double) -> Bool {
        guard let r = held[slot]?.record, version >= r.time, deliveries[slot]?.takenBy[server] == nil else { return false }
        deliveries[slot, default: Delivery()].takenBy[server] = wall
        return true
    }

    public mutating func noteOffered(_ slot: ArchiveSlot, at wall: Double) {
        guard held[slot] != nil else { return }
        deliveries[slot, default: Delivery()].lastOffered = wall
    }

    /// Puts back what was saved about a record's delivery, if the slot still holds that record.
    public mutating func restore(_ d: Delivery, slot: ArchiveSlot, id: Data) {
        guard held[slot]?.record.id == id else { return }
        deliveries[slot] = d
    }

    /// Taken by `copies` servers, or by one at least `alone` seconds ago: not offered again.
    public func isSettled(_ slot: ArchiveSlot, now wall: Double, copies: Int, alone: Double) -> Bool {
        guard let taken = deliveries[slot]?.takenBy, !taken.isEmpty else { return false }
        if taken.count >= copies { return true }
        return (taken.values.min() ?? wall) <= wall - alone
    }
}
