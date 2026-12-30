import XCTest
@testable import BikarNet

/// How two peers work out what the other is missing.
final class GossipStoreTests: XCTestCase {
    private let now = 1_800_000_000.0

    private func item(_ n: Int, channel: UInt8 = 1, secondsAgo: Double = 10) -> (id: Data, raw: Data, time: UInt64) {
        let raw = Data("item \(n) on \(channel)".utf8)
        return (GossipStore.id(of: raw), raw, UInt64((now - secondsAgo) * 1000))
    }

    @discardableResult
    private func add(_ s: inout GossipStore, _ n: Int, channel: UInt8 = 1, secondsAgo: Double = 10, durable: Bool = true) -> Bool {
        let i = item(n, channel: channel, secondsAgo: secondsAgo)
        return s.insert(id: i.id, raw: i.raw, channel: channel, everywhere: false, durable: durable, time: i.time, now: now)
    }

    func testAMessageIsDeliveredOnceAndOnlyDurableOnesAreKept() {
        var s = GossipStore()
        XCTAssert(add(&s, 1))
        XCTAssertFalse(add(&s, 1), "seen before")
        XCTAssert(add(&s, 2, durable: false))
        XCTAssertFalse(add(&s, 2, durable: false))
        XCTAssertEqual(s.count, 1, "only the durable one is held for others")
        XCTAssertNotNil(s.raw(item(1).id))
        XCTAssertNil(s.raw(item(2).id))
        // Too old, or dated in the future: delivered, not kept.
        XCTAssert(add(&s, 3, secondsAgo: 3600))
        XCTAssert(add(&s, 4, secondsAgo: -600))
        XCTAssertEqual(s.count, 1)
    }

    func testOldMessagesAreForgotten() {
        var s = GossipStore(keep: 600)
        add(&s, 1, secondsAgo: 500)
        add(&s, 2, secondsAgo: 5)
        s.prune(now: now + 200)
        XCTAssertEqual(s.count, 1)
        XCTAssertNil(s.raw(item(1, secondsAgo: 500).id))
        XCTAssertFalse(add(&s, 2, secondsAgo: 5), "still remembered as seen")
    }

    func testFastClockDoesNotMakeAHeldMessageNewAgain() {
        var s = GossipStore()
        let i = item(1, secondsAgo: -90)
        let later = now + s.keep + 65
        XCTAssert(add(&s, 1, secondsAgo: -90))
        s.prune(now: later)
        XCTAssertEqual(s.raw(i.id), i.raw)
        XCTAssert(s.contains(i.id))
        XCTAssertFalse(s.insert(id: i.id, raw: i.raw, channel: 1, everywhere: false, durable: true, time: i.time, now: later))
        XCTAssertEqual(s.bytes, i.raw.count)
        s.prune(now: later + 30)
        XCTAssertEqual(s.count, 0)
        XCTAssertEqual(s.bytes, 0)
    }

    func testSummariesMatchTheHeldIDsAcrossChannelsAndExpiry() {
        var s = GossipStore(keep: 90)
        for n in 0..<300 {
            let channel = UInt8(n % 3)
            let i = item(n, channel: channel, secondsAgo: Double(n % 90))
            XCTAssert(s.insert(id: i.id, raw: i.raw, channel: channel, everywhere: n % 7 == 0,
                               durable: true, time: i.time, now: now))
        }
        let buckets = (0...3).map { s.bucket(of: UInt64((now - Double($0 * 30)) * 1000)) }
        for elapsed in [0, 19, 55, 91] {
            s.prune(now: now + Double(elapsed))
            for channel in UInt8(0)...3 {
                let expected: [GossipStore.Digest] = buckets.compactMap { bucket in
                    let ids = s.ids(in: bucket, channel: channel)
                    guard !ids.isEmpty else { return nil }
                    let checksum = ids.reduce(UInt64(0)) { $0 ^ $1.readBE(UInt64.self, at: 0) }
                    return .init(bucket: bucket, count: UInt16(ids.count), checksum: checksum)
                }
                XCTAssertEqual(s.summary(channel: channel), expected)
            }
        }
    }

    func testPeersThatAgreeHaveNothingToSay() {
        var a = GossipStore(), b = GossipStore()
        for n in 0..<40 { add(&a, n, secondsAgo: Double(n * 20)); add(&b, n, secondsAgo: Double(n * 20)) }
        XCTAssertEqual(a.summary(channel: 1), b.summary(channel: 1))
        XCTAssertEqual(b.differing(from: a.summary(channel: 1), channel: 1), [])
        XCTAssertEqual(a.summary(channel: 2), [], "nothing for another channel")
        let wire = GossipStore.encode(summary: a.summary(channel: 1), channel: 1)
        XCTAssertLessThan(wire.count, 700)
        XCTAssertEqual(GossipStore.decodeSummary(wire)?.digests, a.summary(channel: 1))
    }

    /// The three steps, as the node runs them, until both hold everything.
    private func sync(_ a: inout GossipStore, _ b: inout GossipStore, channel: UInt8 = 1) -> Int {
        var moved = 0
        for bucket in b.differing(from: a.summary(channel: channel), channel: channel) {
            for range in b.ranges(in: bucket, channel: channel) {
                let wire = GossipStore.encode(range, channel: channel)
                XCTAssertLessThanOrEqual(wire.count, Wire.maxPacket)
                guard let (_, theirs) = GossipStore.decodeRange(wire) else { XCTFail("range didn't decode"); continue }
                let (send, want) = a.reconcile(theirs, channel: channel)
                for id in send {
                    guard let raw = a.raw(id) else { continue }
                    if b.insert(id: id, raw: raw, channel: channel, everywhere: false, durable: true, time: UInt64((now - 10) * 1000), now: now) { moved += 1 }
                }
                for id in GossipStore.decodeWanted(GossipStore.encode(wanted: want)) {
                    guard let raw = b.raw(id) else { continue }
                    if a.insert(id: id, raw: raw, channel: channel, everywhere: false, durable: true, time: UInt64((now - 10) * 1000), now: now) { moved += 1 }
                }
            }
        }
        return moved
    }

    func testEachSideGetsWhatItLacks() {
        var a = GossipStore(), b = GossipStore()
        for n in 0..<10 { add(&a, n) }
        for n in 5..<20 { add(&b, n) }
        add(&a, 99, channel: 2)
        XCTAssertEqual(sync(&a, &b), 15, "ten to one side, five to the other")
        XCTAssertEqual(a.count, 21)
        XCTAssertEqual(b.count, 20, "the other channel's message stays where it is")
        XCTAssertEqual(a.summary(channel: 1), b.summary(channel: 1))
        XCTAssertEqual(sync(&a, &b), 0)
    }

    func testABusyBucketIsSentInRangesThatCoverEveryID() {
        var a = GossipStore(), b = GossipStore()
        // 500 messages in the same thirty seconds: far more than one packet of ids.
        for n in 0..<500 { add(&a, n) }
        for n in stride(from: 0, to: 500, by: 7) { add(&b, n) }
        add(&b, 1000)
        let bucket = a.summary(channel: 1)[0].bucket
        let ranges = a.ranges(in: bucket, channel: 1)
        XCTAssertGreaterThan(ranges.count, 3)
        XCTAssertEqual(ranges.reduce(0) { $0 + $1.ids.count }, 500)
        XCTAssertEqual(ranges.first?.from, Data(count: 8))
        XCTAssertEqual(ranges.last?.upTo, Data(repeating: 0xFF, count: 8))
        for (r, next) in zip(ranges, ranges.dropFirst()) { XCTAssertEqual(r.upTo, next.from, "no gaps between ranges") }
        for r in ranges { XCTAssert(r.ids.allSatisfy(r.covers)) }
        XCTAssertGreaterThan(sync(&a, &b), 400)
        // b's own extra reaches a when the roles are swapped (each side sends a summary in turn).
        _ = sync(&b, &a)
        XCTAssertEqual(a.count, 501)
        XCTAssertEqual(b.count, 501)
    }

    // MARK: A full store

    private func raw(_ writer: Int, _ n: Int, size: Int = 8300) -> Data { Data("\(writer)/\(n)/".utf8) + Data(count: size) }

    @discardableResult
    private func put(_ s: inout GossipStore, _ raw: Data, writer: Int, secondsAgo: Double = 10, copyOf: Data? = nil) -> Data {
        let id = GossipStore.id(of: raw)
        XCTAssert(s.insert(id: id, raw: raw, channel: 1, everywhere: false, durable: true, time: UInt64((now - secondsAgo) * 1000), now: now,
                           writer: Data("w\(writer)".utf8), copyOf: copyOf))
        return id
    }

    func testAFewWritersCantKeepEveryoneElseOut() {
        var s = GossipStore()
        s.maxBytesPerWriter = 1_000_000
        for w in 0..<5 { for n in 0..<100 { put(&s, raw(w, n), writer: w, secondsAgo: 500 - Double(n)) } }
        XCTAssertGreaterThan(s.bytes, 3_700_000, "five writers have filled it")
        var small: [Data] = []
        for w in 100..<200 { small.append(put(&s, raw(w, 0, size: 300), writer: w)) }
        XCTAssert(small.allSatisfy { s.raw($0) != nil }, "everyone else's messages are still kept")
        XCTAssertLessThanOrEqual(s.bytes, s.maxBytes)
        // By count, as by size.
        var c = GossipStore()
        c.maxEntries = 500
        for w in 0..<5 { for n in 0..<100 { put(&c, raw(w, n, size: 20), writer: w, secondsAgo: 500 - Double(n)) } }
        let id = put(&c, raw(9, 0, size: 20), writer: 9)
        XCTAssertNotNil(c.raw(id))
        XCTAssertNil(c.raw(GossipStore.id(of: raw(0, 0, size: 20))), "the oldest of those who hold most went")
        XCTAssertNotNil(c.raw(GossipStore.id(of: raw(0, 99, size: 20))))
        XCTAssertLessThanOrEqual(c.count, 500)
    }

    func testAWriterKeepsOnlySoManyBytes() {
        var s = GossipStore()
        for n in 0..<20 { put(&s, raw(1, n), writer: 1) }
        XCTAssertEqual(s.count, 7)
        XCTAssertLessThanOrEqual(s.bytes, s.maxBytesPerWriter)
    }

    func testWhatIsntKeptIsListedSoNobodySendsItAgain() {
        var full = GossipStore(), other = GossipStore()
        full.maxEntries = 32
        var ids: [Data] = []
        for w in 0..<64 {
            let r = raw(w, 0, size: 50)
            ids.append(put(&full, r, writer: w, secondsAgo: 60 - Double(w) / 2))
            put(&other, r, writer: w, secondsAgo: 60 - Double(w) / 2)
        }
        XCTAssertLessThanOrEqual(full.count, 32)
        XCTAssertEqual(other.count, 64)
        XCTAssertEqual(full.summary(channel: 1), other.summary(channel: 1), "they agree on what there is")
        for b in other.summary(channel: 1).map(\.bucket) {
            for r in other.ranges(in: b, channel: 1) {
                let (send, want) = full.reconcile(r, channel: 1)
                XCTAssertEqual(send, [])
                XCTAssertEqual(want, [], "nothing it let go is asked for again")
            }
        }
        // It never offers what it hasn't got, and forgets it all in the end.
        let empty = GossipStore.IDRange(bucket: full.summary(channel: 1)[0].bucket, from: GossipStore.firstID, upTo: GossipStore.lastID, ids: [])
        XCTAssert(full.reconcile(empty, channel: 1).send.allSatisfy { full.raw($0) != nil })
        full.prune(now: now + 600)
        XCTAssert(ids.allSatisfy { full.contains($0) }, "remembered as long as anyone may offer it")
        full.prune(now: now + full.keep + 1)
        XCTAssertEqual(full.summary(channel: 1), [])
        XCTAssertEqual(full.count, 0)
        XCTAssertEqual(full.bytes, 0)
    }

    func testOnlyTheNewestOfManyCopiesIsKept() {
        let body = Data("the list".utf8)
        let copies = (0..<20).map { (raw($0, 0, size: 5000), $0) }
        var kept: Set<Data> = []
        for order in [copies, copies.reversed(), copies.shuffled()] {
            var s = GossipStore()
            for (r, w) in order { put(&s, r, writer: w, secondsAgo: 100 - Double(w / 2), copyOf: body) }
            XCTAssertEqual(s.count, 1)
            kept.formUnion(copies.map { GossipStore.id(of: $0.0) }.filter { s.raw($0) != nil })
        }
        XCTAssertEqual(kept.count, 1, "whatever order they came in, everyone keeps the same one")
    }

    func testAFullStoreOfOneMessageWritersStaysQuick() {
        var s = GossipStore()
        for w in 0..<20_000 { put(&s, raw(w, 0, size: 100), writer: w) }
        XCTAssertLessThanOrEqual(s.roomsMade, 15_000 / (s.maxEntries / 16) + 1, "gone through now and then, not for every message")
        XCTAssertLessThanOrEqual(s.count, s.maxEntries)
    }
}
