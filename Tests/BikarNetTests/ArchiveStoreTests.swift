import Foundation
import XCTest
@testable import BikarNet

/// The ledger's parts on their own: slots, the newest record of each, the digest tree, leaves compared page by page,
/// the link messages' bytes, and the log on disk (docs/ledger.md).
final class ArchiveStoreTests: XCTestCase {
    private let writer = Identity.generate(bits: 4)

    /// A signed record of `writer`'s about `subject`, signed at `time` (ms).
    private func signed(_ subject: String, by id: Identity? = nil, time: UInt64 = 1_800_000_000_000, topic: UInt8 = 9, pad: Int = 0) -> Data {
        MeshNode.sign(GossipItem(topic: topic, channel: 0, body: Data("\(subject)|\(String(repeating: "x", count: pad))".utf8)),
                      identity: id ?? writer, time: time)
    }

    private func record(_ raw: Data) -> (ArchiveStore.Record, ArchiveSlot) {
        let p = ArchiveTests.policy()
        let (r, s, _) = p.open(raw)!
        return (r, s)
    }

    // MARK: Slots and versions

    func testASlotIsTheWritersTopicAndSubject() {
        let a = ArchiveSlot(writer: writer.publicKey, topic: 9, subject: Data("london:city".utf8))
        XCTAssertEqual(a, ArchiveSlot(writer: writer.publicKey, topic: 9, subject: Data("london:city".utf8)))
        XCTAssertNotEqual(a, ArchiveSlot(writer: writer.publicKey, topic: 6, subject: Data("london:city".utf8)), "another topic")
        XCTAssertNotEqual(a, ArchiveSlot(writer: Identity.generate(bits: 4).publicKey, topic: 9, subject: Data("london:city".utf8)), "another writer")
        // The first 16 bytes of SHA-256("bikar-slot" ‖ writer ‖ topic ‖ subject).
        var d = Data("bikar-slot".utf8)
        d.append(writer.publicKey)
        d.append(9)
        d.append(Data("london:city".utf8))
        XCTAssertEqual(a.data, d.sha256().prefix(16))
        XCTAssertEqual(MeshNode.slot(writer: writer.publicKey, topic: 9, subject: Data("london:city".utf8)), a.data)
        XCTAssertEqual(ArchiveSlot(a.data), a)
        XCTAssertNil(ArchiveSlot(Data(count: 15)))
        // Byte order is (hi, lo) order, and the leaf is the first 12 bits.
        XCTAssertLessThan(ArchiveSlot(hi: 1, lo: .max), ArchiveSlot(hi: 2, lo: 0))
        XCTAssertEqual(ArchiveSlot(hi: 0xABC0_0000_0000_0000, lo: 0).leaf, 0xABC)
        XCTAssertEqual(ArchiveSlot(hi: 1, lo: .max).next, ArchiveSlot(hi: 2, lo: 0))
        XCTAssertNil(ArchiveSlot(hi: .max, lo: .max).next)
    }

    func testTheNewestRecordOfASlotWinsInAnyOrder() {
        let old = record(signed("london:city", time: 1000)), new = record(signed("london:city", time: 2000))
        XCTAssertEqual(old.1, new.1, "the same slot")
        var a = ArchiveStore(), b = ArchiveStore()
        XCTAssertEqual(a.insert(old.0, at: old.1), .stored(replaced: false))
        XCTAssertEqual(a.insert(new.0, at: new.1), .stored(replaced: true))
        XCTAssertEqual(b.insert(new.0, at: new.1), .stored(replaced: false))
        XCTAssertEqual(b.insert(old.0, at: old.1), .held, "an older one doesn't replace a newer")
        XCTAssertEqual(b.insert(new.0, at: new.1), .held, "nor the same one again")
        XCTAssertEqual(a.record(at: old.1), b.record(at: old.1))
        XCTAssertEqual(a.root, b.root, "and the two copies give the same digest")
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a.bytes, new.0.raw.count)
        // Signed at the same moment: the larger id wins, whichever comes first.
        let x = record(signed("london:city", time: 3000, pad: 1)), y = record(signed("london:city", time: 3000, pad: 2))
        let (big, small) = x.0.id.lexicographicallyPrecedes(y.0.id) ? (y, x) : (x, y)
        var c = ArchiveStore(), d = ArchiveStore()
        c.insert(small.0, at: small.1)
        c.insert(big.0, at: big.1)
        d.insert(big.0, at: big.1)
        XCTAssertEqual(d.insert(small.0, at: small.1), .held)
        XCTAssertEqual(c.record(at: x.1)?.id, big.0.id)
        XCTAssertEqual(d.record(at: x.1)?.id, big.0.id)
    }

    func testAWriterFillsOnlySoManySlotsButCanAlwaysUpdateThem() {
        var s = ArchiveStore()
        s.maxPerWriter = 3
        for i in 0..<3 { XCTAssertEqual(s.insert(record(signed("c\(i)")).0, at: record(signed("c\(i)")).1), .stored(replaced: false)) }
        let fourth = record(signed("c3"))
        XCTAssertEqual(s.insert(fourth.0, at: fourth.1), .writerFull)
        let newer = record(signed("c0", time: 1_900_000_000_000))
        XCTAssertEqual(s.insert(newer.0, at: newer.1), .stored(replaced: true), "a newer version of a slot it holds")
        let other = record(signed("c3", by: Identity.generate(bits: 4)))
        XCTAssertEqual(s.insert(other.0, at: other.1), .stored(replaced: false), "another writer has its own allowance")
        s.maxRecords = 4
        let fifth = record(signed("c9", by: Identity.generate(bits: 4)))
        XCTAssertEqual(s.insert(fifth.0, at: fifth.1), .full)
    }

    // MARK: The digest tree

    func testDigestsDontDependOnOrderAndFindWhereTwoCopiesDiffer() {
        let writers = (0..<5).map { _ in Identity.generate(bits: 4) }
        let raws = (0..<600).map { signed("course \($0)", by: writers[$0 % 5], time: 1_800_000_000_000 + UInt64($0)) }
        var a = ArchiveStore(), b = ArchiveStore()
        for raw in raws { let (r, s) = record(raw); a.insert(r, at: s) }
        for raw in raws.reversed() { let (r, s) = record(raw); b.insert(r, at: s) }
        XCTAssertEqual(a.root, b.root)
        XCTAssertEqual(a.root.count, 600)
        XCTAssertEqual(a.digests(level: 0, node: 0), b.digests(level: 0, node: 0))
        XCTAssertEqual(a.differing(level: 0, node: 0, theirs: b.digests(level: 0, node: 0)!), [])
        XCTAssertNil(a.digests(level: 1, node: 16))
        XCTAssertNil(a.digests(level: 3, node: 0))
        // The sums of each level add up to the one above.
        let top = a.digests(level: 0, node: 0)!
        for i in 0..<16 {
            let mids = a.digests(level: 1, node: i)!
            XCTAssertEqual(mids.reduce(UInt32(0)) { $0 + $1.count }, top[i].count)
            XCTAssertEqual(mids.reduce(UInt64(0)) { $0 &+ $1.sum }, top[i].sum)
        }
        // One newer record in b: the walk down the tree finds its leaf, and only its leaf.
        let changed = record(signed("course 17", by: writers[2], time: 1_900_000_000_000))
        b.insert(changed.0, at: changed.1)
        let leaf = changed.1.leaf
        XCTAssertEqual(a.differing(level: 0, node: 0, theirs: b.digests(level: 0, node: 0)!), [leaf >> 8])
        XCTAssertEqual(a.differing(level: 1, node: leaf >> 8, theirs: b.digests(level: 1, node: leaf >> 8)!), [(leaf >> 4) & 15])
        XCTAssertEqual(a.differing(level: 2, node: leaf >> 4, theirs: b.digests(level: 2, node: leaf >> 4)!), [leaf & 15])
        // Taking a record out puts the digest back as it was.
        var c = a
        let extra = record(signed("extra", time: 5))
        c.insert(extra.0, at: extra.1)
        XCTAssertNotEqual(c.root, a.root)
        c.remove(extra.1)
        XCTAssertEqual(c.root, a.root)
        XCTAssertEqual(c.digests(level: 2, node: extra.1.leaf >> 4), a.digests(level: 2, node: extra.1.leaf >> 4))
    }

    func testALeafIsComparedPageByPage() {
        // 100 records in one leaf (the store keeps each where it's told: the slot is the caller's to work out).
        var all: [(ArchiveStore.Record, ArchiveSlot)] = (0..<100).map { i in
            (record(signed("s\(i)")).0, ArchiveSlot(hi: UInt64(7) << 52 | UInt64(i * 7919) << 20, lo: UInt64(i)))
        }
        all.sort { $0.1 < $1.1 }
        var mine = ArchiveStore(), theirs = ArchiveStore()
        for (k, (r, s)) in all.enumerated() {
            if k % 3 != 0 { mine.insert(r, at: s) }          // we lack every third
            if k % 5 != 0 { theirs.insert(r, at: s) }        // they lack every fifth
        }
        var want = Set<ArchiveSlot>(), offer = Set<ArchiveSlot>()
        var cursor = ArchiveSlot.zero, pages = 0
        while true {
            let (page, more) = theirs.entries(leaf: 7, from: cursor, limit: 40)
            XCTAssertLessThanOrEqual(page.count, 40)
            let (w, o) = mine.compare(page, leaf: 7, from: cursor, more: more)
            want.formUnion(w)
            offer.formUnion(o.map(\.slot))
            pages += 1
            guard more, let next = page.last?.slot.next else { break }
            cursor = next
        }
        XCTAssertEqual(pages, 2, "80 of theirs, 40 a page")
        let lackHere = Set(all.enumerated().filter { $0.offset % 3 == 0 && $0.offset % 5 != 0 }.map(\.element.1))
        let lackThere = Set(all.enumerated().filter { $0.offset % 5 == 0 && $0.offset % 3 != 0 }.map(\.element.1))
        XCTAssertEqual(want, lackHere, "we ask for what only they hold")
        XCTAssertEqual(offer, lackThere, "and offer what only we hold")
        // Versions: theirs newer is wanted, ours newer is offered; the same is neither.
        let s = all[1].1
        let e = ArchiveStore.Entry(slot: s, version: all[1].0.time + 1)
        XCTAssertEqual(mine.compare([e], leaf: 7, from: s, more: true).want, [s])
        XCTAssertEqual(mine.compare([ArchiveStore.Entry(slot: s, version: all[1].0.time - 1)], leaf: 7, from: s, more: true).offer.map(\.slot), [s])
        XCTAssertEqual(mine.compare([ArchiveStore.Entry(slot: s, version: all[1].0.time)], leaf: 7, from: s, more: true).want, [])
        XCTAssertEqual(mine.wanted([e, ArchiveStore.Entry(slot: s, version: 1)]), [s])
    }

    func testAnOutboxKnowsWhichServersTookEachRecord() {
        var s = ArchiveStore()
        s.tracksDeliveries = true
        let (r, slot) = record(signed("london:city"))
        s.insert(r, at: slot)
        let one = Data(repeating: 1, count: 32), two = Data(repeating: 2, count: 32)
        XCTAssertFalse(s.isSettled(slot, now: 100, copies: 2, alone: 50))
        XCTAssertEqual(s.noteTaken(id: r.id, by: one, at: 100), slot)
        XCTAssertNil(s.noteTaken(id: r.id, by: one, at: 101), "once per server")
        XCTAssertNil(s.noteTaken(id: Data(count: 8), by: two, at: 100), "an id it doesn't hold")
        XCTAssertFalse(s.isSettled(slot, now: 120, copies: 2, alone: 50))
        XCTAssertTrue(s.isSettled(slot, now: 150, copies: 2, alone: 50), "one server, long enough ago")
        XCTAssertEqual(s.noteTaken(id: r.id, by: two, at: 110), slot)
        XCTAssertTrue(s.isSettled(slot, now: 111, copies: 2, alone: 50), "two servers")
        // A newer record in the slot starts again.
        let (newer, _) = record(signed("london:city", time: 1_900_000_000_000))
        s.insert(newer, at: slot)
        XCTAssertFalse(s.isSettled(slot, now: 200, copies: 2, alone: 50))
        XCTAssertNil(s.noteTaken(id: r.id, by: one, at: 200), "the old id is gone")
        XCTAssertTrue(s.noteHeld(slot, version: newer.time, by: one, at: 200), "a server holding this version or newer")
        XCTAssertFalse(s.noteHeld(slot, version: newer.time - 1, by: two, at: 200), "but not an older one")
    }

    // MARK: On the wire

    func testEveryLedgerMessageRoundTripsAndFitsAPacket() {
        let slots = (0..<100).map { ArchiveSlot(hi: UInt64($0) << 40, lo: UInt64($0)) }
        let entries = slots.map { ArchiveStore.Entry(slot: $0, version: 1_800_000_000_000 + UInt64($0.lo)) }
        let room = Wire.maxPacket - Wire.linkHeader - LinkSecret.codeSize
        let offer = ArchiveWire.offer(entries)
        XCTAssertEqual(ArchiveWire.readOffer(offer), Array(entries.prefix(40)))
        XCTAssertLessThanOrEqual(offer.count, room)
        let want = ArchiveWire.want(slots)
        XCTAssertEqual(ArchiveWire.readWant(want), Array(slots.prefix(70)))
        XCTAssertLessThanOrEqual(want.count, room)
        let ids = (0..<200).map { Data(repeating: UInt8($0), count: 8) }
        let ack = ArchiveWire.ack(ids)
        XCTAssertEqual(ArchiveWire.readAck(ack), Array(ids.prefix(140)))
        XCTAssertLessThanOrEqual(ack.count, room)
        let digests = (0..<16).map { ArchiveStore.Digest(count: UInt32($0), sum: UInt64($0) * 77) }
        for d in [ArchiveWire.Digests.ask(level: 1, node: 15), .answer(level: 2, node: 255, digests: digests)] {
            XCTAssertEqual(ArchiveWire.readDigests(ArchiveWire.digests(d)), d)
        }
        XCTAssertNil(ArchiveWire.readDigests(ArchiveWire.digests(.ask(level: 1, node: 16))), "no such node")
        XCTAssertNil(ArchiveWire.readDigests(ArchiveWire.digests(.ask(level: 3, node: 0))))
        for e in [ArchiveWire.Entries.ask(leaf: 4095, cursor: slots[3]), .answer(leaf: 12, cursor: .zero, more: true, entries: Array(entries.prefix(40)))] {
            let data = ArchiveWire.entries(e)
            XCTAssertEqual(ArchiveWire.readEntries(data), e)
            XCTAssertLessThanOrEqual(data.count, room)
        }
        XCTAssertNil(ArchiveWire.readEntries(ArchiveWire.entries(.ask(leaf: 4096, cursor: .zero))))
        let busy = ArchiveWire.readBusy(ArchiveWire.busy(answering: .ledgerOffer, seconds: 42))
        XCTAssertEqual(busy?.kind, 19)
        XCTAssertEqual(busy?.seconds, 42)
        // Records: as many as fit, each whole; the biggest a record may be always fits on its own.
        let raws = (0..<10).map { signed("r\($0)", pad: 300) }
        let (packed, used) = ArchiveWire.records(raws)
        XCTAssertLessThanOrEqual(packed.count, room)
        XCTAssertEqual(ArchiveWire.readRecords(packed), Array(raws.prefix(used)))
        XCTAssertEqual(used, room / (raws[0].count + 2))
        let biggest = Data(repeating: 7, count: 1_100)
        XCTAssertEqual(ArchiveWire.records([biggest]).count, 1)
        XCTAssertLessThanOrEqual(ArchiveWire.records([biggest]).data.count + Wire.linkHeader + LinkSecret.codeSize, Wire.maxPacket)
        // Short or out of range: nil, never a crash.
        XCTAssertNil(ArchiveWire.readOffer(Data([41])))
        XCTAssertNil(ArchiveWire.readOffer(Data([2]) + Data(count: 30)))
        XCTAssertNil(ArchiveWire.readWant(Data([71])))
        XCTAssertNil(ArchiveWire.readRecords(Data([1, 0, 9, 1])))
        XCTAssertNil(ArchiveWire.readAck(Data([1, 1])))
        XCTAssertNil(ArchiveWire.readBusy(Data([19])))
        // Each new kind is a link kind an older version drops (it doesn't know the number).
        XCTAssertEqual((19...25).compactMap { Wire.LinkKind(rawValue: UInt8($0)) }.filter(\.isLedger).count, 7)
    }

    func testGreetingsSayWhoKeepsTheLedger() throws {
        let id = Identity.generate(bits: 4)
        var h = Handshake(card: NodeCard(role: .relay, network: "n", app: "a", pow: id.nonce), exchange: LinkExchange().publicKey, linkSalt: 1,
                          channel: 0, position: nil, relays: true, addresses: [])
        h.archives = true
        let back = try XCTUnwrap(Handshake(h.encoded()))
        XCTAssertTrue(back.archives)
        XCTAssertFalse(back.ledgerClient)
        h.archives = false
        h.ledgerClient = true
        let device = try XCTUnwrap(Handshake(h.encoded()))
        XCTAssertFalse(device.archives)
        XCTAssertTrue(device.ledgerClient)
        // The other flags are untouched.
        XCTAssertTrue(device.relays)
        XCTAssertNil(device.position)
    }

    // MARK: On disk

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bikar-ledger-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testTheLogSurvivesATornWriteAndIsRewrittenWithoutOldVersions() throws {
        let base = try folder()
        let log = try ArchiveLog(base: base, network: "bikar/test 2")
        XCTAssertEqual(log.folder.lastPathComponent, "bikar_test_2", "one folder per network, safely named")
        let raws = (0..<20).map { signed("r\($0)") }
        for raw in raws { log.append(raw) }
        log.close()
        // A crash in the middle of the next write: half a length, or a length with half a record after it.
        var data = try Data(contentsOf: log.logURL)
        let whole = data.count
        data.append(contentsOf: [0, 0, 1])
        try data.write(to: log.logURL)
        let again = try ArchiveLog(base: base, network: "bikar/test 2")
        XCTAssertEqual(again.load(), raws, "every whole record, and nothing of the torn one")
        XCTAssertEqual(try Data(contentsOf: log.logURL).count, whole, "the torn tail is cut off")
        again.append(signed("after"))
        again.close()
        var bytes = try Data(contentsOf: log.logURL)
        bytes.appendBE(UInt32(500))
        bytes.append(Data(repeating: 9, count: 100))
        try bytes.write(to: log.logURL)
        let third = try ArchiveLog(base: base, network: "bikar/test 2")
        XCTAssertEqual(third.load().count, 21)
        // Rewritten once it's more than twice what's live.
        third.compactAbove = 0
        XCTAssertTrue(third.needsCompacting(liveBytes: 10))
        third.compact(Array(raws.prefix(2)))
        XCTAssertEqual(third.load(), Array(raws.prefix(2)))
        XCTAssertFalse(third.needsCompacting(liveBytes: raws.prefix(2).reduce(0) { $0 + 4 + $1.count }))
        third.close()
        // Appending without reading first cuts off a torn end too, or what's added would be lost behind it.
        var torn = try Data(contentsOf: log.logURL)
        torn.append(contentsOf: [0, 0, 2, 0, 1, 2, 3])
        try torn.write(to: log.logURL)
        let fourth = try ArchiveLog(base: base, network: "bikar/test 2")
        let last = signed("last")
        fourth.append(last)
        XCTAssertThrowsError(try ArchiveLog(base: base, network: "bikar/test 2")) { XCTAssertEqual($0 as? ArchiveLog.Failure, .inUse) }
        XCTAssertTrue(ArchiveLog.inUse(fourth.folder))
        fourth.close()
        XCTAssertFalse(ArchiveLog.inUse(fourth.folder))
        XCTAssertEqual(ArchiveLog.read(folder: fourth.folder).records, Array(raws.prefix(2)) + [last])
        // A device's acks.
        let d = ArchiveLog.SavedDelivery(slot: ArchiveSlot(hi: 5, lo: 6), id: Data(repeating: 3, count: 8),
                                         delivery: ArchiveStore.Delivery(takenBy: [Data(repeating: 4, count: 32): 1_800_000_000.5], lastOffered: 1_800_000_001))
        third.saveAcks([d])
        XCTAssertEqual(third.loadAcks(), [d])
        try Data("junk".utf8).write(to: third.acksURL)
        XCTAssertEqual(third.loadAcks(), [], "a broken acks file is nothing, not a crash")
    }
}
