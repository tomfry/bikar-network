import Foundation
import XCTest
@testable import BikarNet

/// What the ledger's tallies ask of the network (docs/ledger.md): writers an app trusts get an allowance of their
/// own (a tally server writes a slot per course, map and rider), a record that's also gossip is one signature, a
/// server hands its records to the app for adding up, and a tool can read a server's log without disturbing it.
final class ArchiveTrustTests: XCTestCase {
    private func signed(_ subject: String, by id: Identity, time: UInt64 = 1_800_000_000_000, topic: UInt8 = 10) -> Data {
        MeshNode.sign(GossipItem(topic: topic, channel: 0, body: Data("\(subject)|x".utf8)), identity: id, time: time)
    }

    private func record(_ raw: Data) -> (ArchiveStore.Record, ArchiveSlot) {
        let (r, s, _) = ArchiveTests.policy().open(raw)!
        return (r, s)
    }

    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bikar-ledger-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: Exempt writers

    func testAnExemptWriterHasAnAllowanceOfItsOwn() {
        let tally = Identity.generate(bits: 4), rider = Identity.generate(bits: 4)
        let trusted = tally.publicKey
        var s = ArchiveStore()
        s.maxPerWriter = 3
        s.maxPerExempt = 6
        s.exempt = { $0 == trusted }
        for i in 0..<6 {
            let (r, slot) = record(signed("course:\(i)", by: tally))
            XCTAssertEqual(s.insert(r, at: slot), .stored(replaced: false), "a tally key past the usual three")
        }
        let (over, overSlot) = record(signed("course:6", by: tally))
        XCTAssertEqual(s.insert(over, at: overSlot), .writerFull, "but not past its own allowance")
        for i in 0..<3 { s.insert(record(signed("c\(i)", by: rider)).0, at: record(signed("c\(i)", by: rider)).1) }
        let (fourth, fourthSlot) = record(signed("c3", by: rider))
        XCTAssertEqual(s.insert(fourth, at: fourthSlot), .writerFull, "anyone else keeps the usual allowance")
        XCTAssertEqual(s.writerCount, 2)
    }

    func testAServerKeepsAnExemptWritersRecordsPastTheUsualAllowance() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let tally = Identity.generate(bits: 8)
        let trusted = tally.publicKey
        let s = try sim.add("S", role: .relay) {
            var p = ArchiveTests.policy()
            p.limits.perWriter = 5
            p.limits.perExempt = 50
            p.exempt = { $0 == trusted }
            $0.archive = p
            $0.archives = true
        }
        let other = Identity.generate(bits: 8)
        let now = UInt64(sim.clock.t * 1000)
        let mine = (0..<20).map { signed("course:\($0)", by: tally, time: now) }
        let theirs = (0..<20).map { signed("course:\($0)", by: other, time: now) }
        XCTAssertEqual(sim.queue.sync { s.node.archiveImport(mine) }, 20)
        XCTAssertEqual(sim.queue.sync { s.node.archiveImport(theirs) }, 5)
        sim.run(0.5)
        let status = s.node.snapshot().archive
        XCTAssertEqual(status.stored, 25)
        XCTAssertEqual(status.writers, 2)
        XCTAssertEqual(status.byTopic[10], 25)
    }

    // MARK: One signature

    func testARecordPublishedAsGossipIsOneSignatureAndKeptForOthers() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A") { $0.archive = ArchiveTests.policy() }
        let b = try sim.add("B", seeds: [a])
        for n in [a, b] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { a.isLinked(to: b) }, limit: 5, "linked")
        // A result: a record in the outbox, and the very same bytes as gossip.
        let raw = try XCTUnwrap(a.node.record(GossipItem(topic: 5, scope: [.durable, .everywhere], channel: 1, body: Data("race 7|first".utf8))))
        a.node.publish(signed: raw)
        sim.run(1)
        XCTAssertEqual(b.bodies, ["race 7|first"])
        let id = GossipStore.id(of: raw)
        XCTAssert(sim.queue.sync { a.node.store.contains(id) }, "the sender holds it to fill others' gaps, as with any item it publishes")
        XCTAssert(sim.queue.sync { b.node.store.contains(id) })
        XCTAssertEqual(sim.queue.sync { a.node.archive.store.count }, 1, "and it's the outbox's record")
        XCTAssertEqual(sim.queue.sync { a.node.archive.store.records.first?.raw }, raw)
        // Someone else's item, or anything that isn't one, isn't published as ours.
        let theirs = MeshNode.sign(GossipItem(topic: 5, scope: [.durable], channel: 1, body: Data("race 8|x".utf8)), identity: Identity.generate(bits: 8),
                                   time: UInt64(sim.clock.t * 1000))
        a.node.publish(signed: theirs)
        a.node.publish(signed: Data([1, 2, 3]))
        sim.run(1)
        XCTAssertEqual(b.bodies, ["race 7|first"])
        XCTAssertFalse(sim.queue.sync { a.node.store.contains(GossipStore.id(of: theirs)) })
    }

    // MARK: Records signed earlier

    func testARecordSignedEarlierGoesIntoTheOutboxUnchanged() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let id = Identity.generate(bits: 8)
        let d = try sim.add("D", identity: id) { $0.archive = ArchiveTests.policy() }
        // Signed an hour ago, offline: kept as it is, not signed again.
        let raw = signed("course:1", by: id, time: UInt64((sim.clock.t - 3_600) * 1000), topic: 9)
        XCTAssert(d.node.keep(signed: raw))
        XCTAssertFalse(d.node.keep(signed: signed("course:2", by: Identity.generate(bits: 8), topic: 9)), "someone else's")
        XCTAssertFalse(d.node.keep(signed: signed("nope", by: id, topic: 9)), "not a record the app takes")
        var forged = raw
        forged[forged.count - 1] ^= 1
        XCTAssertFalse(d.node.keep(signed: forged))
        sim.run(0.5)
        XCTAssertEqual(sim.queue.sync { d.node.archive.store.records.map(\.raw) }, [raw])
        // What the outbox holds, by slot and version.
        let got = Box<[ArchiveStore.Entry]>([])
        let done = expectation(description: "entries")
        d.node.archivedEntries { list in
            got.with { $0 = list }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        let (record, slot) = record(raw)
        XCTAssertEqual(got.get, [ArchiveStore.Entry(slot: slot, version: record.time)])
        // A node without a ledger keeps nothing.
        let plain = try sim.add("P", identity: Identity.generate(bits: 8))
        XCTAssertFalse(plain.node.keep(signed: signed("course:1", by: plain.node.identity, topic: 9)))
    }

    // MARK: Reading a server's ledger

    func testAServerHandsItsRecordsToTheApp() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try sim.add("S", role: .relay) {
            $0.archive = ArchiveTests.policy()
            $0.archives = true
        }
        let writer = Identity.generate(bits: 8), now = UInt64(sim.clock.t * 1000)
        let raws = (0..<4).map { signed("course:\($0)", by: writer, time: now) }
        sim.queue.sync { _ = s.node.archiveImport(raws) }
        let got = Box<[Data]>([])
        let done = expectation(description: "records")
        s.node.archivedRecords { list in
            got.with { $0 = list }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(Set(got.get), Set(raws))
    }

    func testAToolReadsALogWithoutCuttingItAndKnowsWhenANodeHasIt() throws {
        let dir = folder()
        let writer = Identity.generate(bits: 4)
        let log = try ArchiveLog(base: dir, network: "bikar-test-2")
        XCTAssertEqual(log.folder, ArchiveLog.folder(base: dir, network: "bikar-test-2"))
        XCTAssert(ArchiveLog.inUse(log.folder), "a node has it open")
        let a = signed("one", by: writer), b = signed("two", by: writer)
        log.append(a)
        log.append(b)
        log.flush()
        // Half a record at the end: a node in the middle of writing.
        let url = log.folder.appendingPathComponent("records.log")
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: Data([0, 0, 1, 0, 9, 9]))
        try h.close()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let read = ArchiveLog.read(folder: log.folder)
        XCTAssertEqual(read.records, [a, b])
        XCTAssertEqual(read.bytes, size)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size, "the torn tail is left for its node")
        log.close()
        XCTAssertFalse(ArchiveLog.inUse(log.folder), "closed, it's free")
        let again = try ArchiveLog(folder: log.folder)
        XCTAssert(ArchiveLog.inUse(log.folder))
        XCTAssertEqual(again.load(), [a, b], "a node opening it cuts the torn tail off, as before")
        again.close()
        XCTAssertFalse(ArchiveLog.inUse(dir.appendingPathComponent("nowhere")))
    }

    // MARK: Filling a ledger

    private func record(_ subject: String, by id: Identity, time: UInt64) -> (ArchiveStore.Record, ArchiveSlot) {
        let raw = MeshNode.sign(GossipItem(topic: 9, channel: 0, body: Data("\(subject)|x".utf8)), identity: id, time: time)
        return (ArchiveStore.Record(raw: raw, writer: id.publicKey, topic: 9, time: time),
                ArchiveSlot(writer: id.publicKey, topic: 9, subject: Data(subject.utf8)))
    }

    func testAFullLedgerMakesRoomForRidersItHasMet() {
        var s = ArchiveStore()
        s.maxRecords = 200
        let strangers = (0..<20).map { _ in Identity.generate(bits: 1) }, rider = Identity.generate(bits: 1), other = Identity.generate(bits: 1)
        for i in 0..<200 {
            let (r, slot) = record("c\(i)", by: strangers[i % 20], time: UInt64(1000 + i))
            XCTAssert(s.insert(r, at: slot).isStored)
        }
        let (mine, slot) = record("race", by: rider, time: 5000)
        XCTAssertEqual(s.insert(mine, at: slot), .full)
        let known: (Data) -> Bool = { $0 == rider.publicKey || $0 == other.publicKey }
        let gone = s.makeRoom(for: rider.publicKey, known: known)
        XCTAssertEqual(gone.count, 2, "a hundredth of it")
        XCTAssert(s.insert(mine, at: slot).isStored)
        // A new stranger gets a place only from strangers with many more.
        let stranger = Identity.generate(bits: 1)
        XCTAssertFalse(s.makeRoom(for: stranger.publicKey, known: known).isEmpty)
        XCTAssertNotNil(s.record(at: slot), "never from a rider the server has met")
        // All of it held by riders it has met, evenly: nobody gives way.
        XCTAssertEqual(s.makeRoom(for: stranger.publicKey, known: { _ in true }).count > 0, true)
        var even = ArchiveStore()
        even.maxRecords = 10
        for (i, id) in strangers.prefix(10).enumerated() {
            let (r, at) = record("c", by: id, time: UInt64(i))
            _ = even.insert(r, at: at)
        }
        XCTAssertEqual(even.makeRoom(for: stranger.publicKey, known: { _ in false }), [])
        XCTAssertEqual(even.count, 10)
    }

    func testRecordsLetGoStayGoneAndAnOpenLogIsntOpenedTwice() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bikar-ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let sim = SimNet()
        defer { sim.stop() }
        let me = Identity.generate(bits: 8)
        func server() throws -> SimNet.SimNode {
            try sim.add("S", role: .relay, identity: me) {
                var p = ArchiveTests.policy()
                p.limits.maxRecords = 10
                $0.archive = p
                $0.archives = true
                $0.archiveDirectory = base
            }
        }
        let writers = (0..<2).map { _ in Identity.generate(bits: 1) }, now = UInt64(sim.clock.t * 1000)
        let old = (0..<10).map { record("c\($0)", by: writers[0], time: now + UInt64($0)).0.raw }
        let new = record("race", by: writers[1], time: now + 50).0.raw
        let s = try server()
        XCTAssertEqual(sim.queue.sync { s.node.archiveImport(old) }, 10)
        XCTAssertEqual(sim.queue.sync { s.node.archiveImport([new]) }, 1, "the busiest writer makes room")
        let held = sim.queue.sync { Set(s.node.archive.store.records.map(\.raw)) }
        XCTAssertFalse(held.contains(old[0]))
        XCTAssertEqual(sim.queue.sync { s.node.archive.refused.count }, 1, "what went isn't copied back")
        XCTAssertThrowsError(try ArchiveLog(base: base, network: SimNet.network), "one log, one writer")
        // A second server on the same folder carries on in memory and leaves the log alone.
        let second = try server()
        XCTAssert(sim.queue.sync { second.node.archive.log == nil && second.node.archive.started && second.node.archive.stats.diskError })
        sim.remove(second)
        sim.remove(s)
        let again = try server()
        XCTAssertEqual(sim.queue.sync { Set(again.node.archive.store.records.map(\.raw)) }, held)
        // Riders it has met are remembered too.
        let log = try XCTUnwrap(sim.queue.sync { again.node.archive.log })
        let keys = (0..<3).map { Data(repeating: UInt8($0), count: 32) }
        sim.queue.sync {
            log.appendKnown([keys[0]])
            log.appendKnown([keys[1], keys[2]])
        }
        XCTAssertEqual(log.loadKnown(), Set(keys))
    }

    func testADeviceHandsInOnlyItsOwnRecordsAndAPlaceOnlySoManyADay() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try sim.add("S", role: .relay) {
            var p = ArchiveTests.policy()
            p.limits.newPerSiteDay = 5
            $0.archive = p
            $0.archives = true
        }
        let d = try sim.add("D", seeds: [s]) { $0.archive = ArchiveTests.policy() }
        sim.run(until: { s.isLinked(to: d) && d.isLinked(to: s) }, limit: 10, "linked")
        let someone = Identity.generate(bits: 1), now = UInt64(sim.clock.t * 1000)
        let (theirs, slot) = record("made up", by: someone, time: now)
        sim.queue.sync {
            _ = d.node.sendLink(.ledgerOffer, ArchiveWire.offer([ArchiveStore.Entry(slot: slot, version: now)]), to: s.key)
        }
        sim.run(0.5)
        sim.queue.sync { _ = d.node.sendLink(.ledgerRecords, ArchiveWire.records([theirs.raw]).data, to: s.key) }
        sim.run(0.5)
        XCTAssertEqual(sim.queue.sync { s.node.archive.store.count }, 0, "another key's record isn't a device's to hand in")
        XCTAssertEqual(s.node.snapshot().defence.peersBanned, 0)
        // Its own: five new slots today. The rest wait in its outbox, and it's told when to come back.
        for i in 0..<8 { XCTAssertNotNil(d.node.record(GossipItem(topic: 9, channel: 0, body: Data("mine \(i)|x".utf8)))) }
        sim.run(60)
        XCTAssertEqual(sim.queue.sync { s.node.archive.store.count }, 5)
        XCTAssertGreaterThan(s.node.snapshot().archive.busySent, 0)
        XCTAssertEqual(d.node.snapshot().archive.stored, 8)
        XCTAssert(s.isLinked(to: d))
    }
}
