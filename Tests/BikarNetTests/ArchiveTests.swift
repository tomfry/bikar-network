import Foundation
import XCTest
@testable import BikarNet

/// The ledger on a simulated network (docs/ledger.md): devices with no server about, devices offering to servers,
/// servers copying each other and catching up, a crowd of devices at once, bad records, and older versions.
final class ArchiveTests: XCTestCase {
    /// Topics 5 (results), 9 (rides) and 10 (tallies) are records. A body is "subject|anything"; "nope" has no subject.
    /// The waits are shrunk to seconds; the budgets are the real ones unless a test says otherwise.
    static func policy(_ tweak: (inout ArchiveBudgets) -> Void = { _ in }) -> ArchivePolicy {
        var p = ArchivePolicy(topics: [5, 9, 10]) { _, body, _ in
            guard let bar = body.firstIndex(of: UInt8(ascii: "|")) else { return nil }
            let subject = Data(body[body.startIndex ..< bar])
            return subject == Data("nope".utf8) ? nil : subject
        }
        p.budgets.offerWait = 0.5...2
        p.budgets.offerGap = 1
        p.budgets.reofferAfter = 10
        p.budgets.inventoryEvery = 1
        p.budgets.antiEntropyEvery = 10
        p.budgets.firstSync = 1
        tweak(&p.budgets)
        return p
    }

    // MARK: Helpers

    private func server(_ sim: SimNet, _ name: String, seeds: [SimNet.SimNode] = [], dir: URL? = nil, identity: Identity? = nil,
                        _ tweak: @escaping (inout ArchiveBudgets) -> Void = { _ in }) throws -> SimNet.SimNode {
        try sim.add(name, role: .relay, seeds: seeds, identity: identity) {
            $0.archive = Self.policy(tweak)
            $0.archives = true
            $0.archiveDirectory = dir
            // As every relay node has: it links to no more than this.
            $0.maxLinks = 1000
        }
    }

    private func device(_ sim: SimNet, _ name: String, seeds: [SimNet.SimNode] = [], dir: URL? = nil, identity: Identity? = nil, maxLinks: Int = 3,
                        _ tweak: @escaping (inout ArchiveBudgets) -> Void = { _ in }) throws -> SimNet.SimNode {
        try sim.add(name, seeds: seeds, identity: identity) {
            $0.archive = Self.policy(tweak)
            $0.archiveDirectory = dir
            $0.relays = false
            $0.maxLinks = maxLinks
        }
    }

    private func item(_ body: String, topic: UInt8 = 9) -> GossipItem { GossipItem(topic: topic, channel: 0, body: Data(body.utf8)) }

    private func signed(_ body: String, by id: Identity, time: UInt64, topic: UInt8 = 9) -> Data {
        MeshNode.sign(item(body, topic: topic), identity: id, time: time)
    }

    private func stored(_ sim: SimNet, _ n: SimNet.SimNode) -> Int { sim.queue.sync { n.node.archive.store.count } }

    private func holds(_ sim: SimNet, _ n: SimNet.SimNode, _ raw: Data) -> Bool {
        guard let (_, slot, _) = Self.policy().open(raw) else { return false }
        return sim.queue.sync { n.node.archive.store.record(at: slot)?.raw == raw }
    }

    private func root(_ sim: SimNet, _ n: SimNet.SimNode) -> ArchiveStore.Digest { sim.queue.sync { n.node.archive.store.root } }

    private func status(_ n: SimNet.SimNode) -> ArchiveStatus { n.node.snapshot().archive }

    private func events(_ n: SimNet.SimNode) -> Box<[ArchiveEvent]> {
        let box = Box<[ArchiveEvent]>([])
        n.node.onArchive = { e in box.with { $0.append(e) } }
        return box
    }

    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bikar-ledger-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// One link packet a node received: its kind, who sent it, when, and what it carried.
    struct Heard {
        var kind: UInt8
        var from: Data?
        var at: Double
        var payload: Data
        /// An answer to a request (records, or digests or entries answered), rather than a request or news.
        var isAnswer: Bool { kind == 21 || ((kind == 23 || kind == 24) && payload.first == 1) }
        /// A request: a want, or digests or entries asked for.
        var isRequest: Bool { kind == 20 || ((kind == 23 || kind == 24) && payload.first == 0) }
    }

    /// Records every link packet a node receives, and hands it on to the node as usual.
    private func tap(_ sim: SimNet, _ n: SimNet.SimNode) -> Box<[Heard]> {
        let got = Box<[Heard]>([])
        let node = n.node, clock = sim.clock
        n.transport.setHandler { data, ep in
            if let f = Wire.frame(data) { got.with { $0.append(Heard(kind: f.kind.rawValue, from: node.linkIndex[f.link], at: clock.t, payload: f.payload)) } }
            if Wire.isCookie(data) { node.receiveCookie(data, from: ep) } else { node.dispatch(data, from: ep, relayedBy: nil) }
        }
        return got
    }

    /// The most of `times` in any `window` seconds.
    private func peak(_ times: [Double], window: Double) -> Int {
        let t = times.sorted()
        var best = 0, lo = 0
        for hi in t.indices {
            while t[hi] - t[lo] >= window { lo += 1 }
            best = max(best, hi - lo + 1)
        }
        return best
    }

    // MARK: No server

    func testWithNoServerADeviceKeepsItsRecordsAndTheyOutliveARestart() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let dir = folder(), id = Identity.generate(bits: 8)
        let plain = try sim.add("P")
        let heard = tap(sim, plain)
        let d = try device(sim, "D", seeds: [plain], dir: dir, identity: id)
        // Written before it's even linked: nothing waits for the network.
        let first = try XCTUnwrap(d.node.record(item("london:city|14 rides")))
        XCTAssertNil(d.node.record(item("london:city|x", topic: 7)), "not a ledger topic")
        XCTAssertNil(d.node.record(item("nope|x")), "no subject")
        XCTAssertNil(d.node.record(item("big|" + String(repeating: "x", count: 1_100))), "too big for a record")
        for i in 0..<5 { XCTAssertNotNil(d.node.record(item("course \(i)|1 ride"))) }
        sim.run(until: { d.isLinked(to: plain) }, limit: 10, "linked to a peer that keeps no ledger")
        sim.clock.t += 1
        let newer = try XCTUnwrap(d.node.record(item("london:city|15 rides")))
        XCTAssertNotEqual(first, newer)
        XCTAssertNotNil(GossipItem.open(newer), "a record is a signed item like any other")
        sim.run(5)
        XCTAssertEqual(stored(sim, d), 6, "the newer record replaced the older in its slot")
        XCTAssertTrue(holds(sim, d, newer))
        XCTAssertEqual(status(d).outboxPending, 6)
        XCTAssertEqual(status(d).archivePeers, 0)
        XCTAssert(heard.get.allSatisfy { !(19...25).contains($0.kind) }, "nothing of the ledger goes to a peer that doesn't speak it")
        // Stopped and started again: the outbox is as it was.
        sim.remove(d)
        let again = try device(sim, "D", seeds: [plain], dir: dir, identity: id)
        sim.run(1)
        XCTAssertEqual(stored(sim, again), 6)
        XCTAssertTrue(holds(sim, again, newer))
        XCTAssertFalse(holds(sim, again, first))
        XCTAssertEqual(status(again).outboxPending, 6)
        // And killed mid-write (half a record at the end of the log): what was whole is still there.
        // (Read from a copy: a killed app lets go of its folder, but this one's node is still in the test's process.)
        sim.queue.sync { again.node.archive.log?.flush() }
        sim.kill(again)
        let left = folder()
        try FileManager.default.copyItem(at: dir, to: left)
        let h = try FileHandle(forWritingTo: ArchiveLog.folder(base: left, network: SimNet.network).appendingPathComponent("records.log"))
        try h.seekToEnd()
        try h.write(contentsOf: Data([0, 0, 2, 0, 1, 2, 3]))
        try h.close()
        let third = try device(sim, "D", seeds: [plain], dir: left, identity: id)
        sim.run(1)
        XCTAssertEqual(stored(sim, third), 6)
        XCTAssertNotNil(third.node.record(item("course 9|1 ride")))
        sim.run(1)
        XCTAssertEqual(stored(sim, third), 7, "and appending carries on after the cut")
    }

    // MARK: Devices and servers

    func testRecordsReachTwoServersAreAckedAndStopBeingOfferedUntilANewerOne() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s1 = try server(sim, "S1"), s2 = try server(sim, "S2", seeds: [s1])
        let dir = folder(), id = Identity.generate(bits: 8)
        let d = try device(sim, "D", seeds: [s1, s2], dir: dir, identity: id)
        let delivered = events(d)
        let kept = events(s1)
        var raws: [Data] = []
        for i in 0..<5 { raws.append(try XCTUnwrap(d.node.record(item("course \(i)|\(i) rides")))) }
        sim.run(until: { self.stored(sim, s1) == 5 && self.stored(sim, s2) == 5 }, limit: 30, "both servers hold the device's records")
        sim.run(until: { self.status(d).outboxDelivered == 5 }, limit: 30, "each taken by two servers")
        XCTAssertEqual(status(d).outboxPending, 0)
        let by = delivered.get.reduce(into: [Data: Set<Data>]()) { acc, e in
            if case .delivered(let ids, let server) = e { acc[server, default: []].formUnion(ids) }
        }
        XCTAssertEqual(by[s1.key]?.count, 5)
        XCTAssertEqual(by[s2.key]?.count, 5)
        XCTAssertEqual(kept.get.filter { if case .archived = $0 { true } else { false } }.count, 5, "the server tells its app what it keeps")
        // Settled: nothing more is offered.
        let t1 = tap(sim, s1), t2 = tap(sim, s2)
        sim.run(30)
        XCTAssertEqual((t1.get + t2.get).filter { $0.kind == 19 && $0.from == d.key }.count, 0, "a record two servers took isn't offered again")
        // The acks outlive a restart.
        sim.remove(d)
        let back = try device(sim, "D", seeds: [s1, s2], dir: dir, identity: id)
        sim.run(1)
        XCTAssertEqual(status(back).outboxDelivered, 5)
        // A newer record in a slot is offered again, and replaces the old one on both servers.
        sim.clock.t += 1
        let newer = try XCTUnwrap(back.node.record(item("course 2|9 rides")))
        sim.run(until: { self.holds(sim, s1, newer) && self.holds(sim, s2, newer) }, limit: 30, "the newer record replaces the older")
        XCTAssertFalse(holds(sim, s1, raws[2]))
        XCTAssertEqual(stored(sim, s1), 5)
        sim.run(until: { self.status(back).outboxDelivered == 5 }, limit: 30, "and is taken by both")
        XCTAssertGreaterThan((t1.get + t2.get).filter { $0.kind == 19 && $0.from == back.key }.count, 0)
    }

    func testOneServerIsEnoughAfterAWeek() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try server(sim, "S")
        let d = try device(sim, "D", seeds: [s]) { $0.settleAlone = 60 }
        for i in 0..<3 { d.node.record(item("course \(i)|1")) }
        sim.run(until: { self.stored(sim, s) == 3 }, limit: 30, "the server holds them")
        sim.run(2)
        XCTAssertEqual(status(d).outboxDelivered, 0, "one server isn't enough yet")
        sim.run(65)
        XCTAssertEqual(status(d).outboxDelivered, 3, "a 'week' on (a minute here) with no other server, it is")
    }

    // MARK: Servers copying each other

    func testServersShareWhatsNewAndOneBackFromAwayCatchesUpByTheTree() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // Comparisons held off for the first half minute: what reaches S2 before then is S1's news.
        let later: (inout ArchiveBudgets) -> Void = { $0.firstSync = 30; $0.antiEntropyEvery = 30 }
        let dir = folder(), id2 = Identity.generate(bits: 8)
        let s1 = try server(sim, "S1", later)
        var s2 = try server(sim, "S2", seeds: [s1], dir: dir, identity: id2, later)
        sim.run(until: { s1.isLinked(to: s2) }, limit: 10, "linked")
        for i in 0..<3 { XCTAssertNotNil(s1.node.record(item("course:\(i)|totals", topic: 10))) }
        sim.run(until: { self.stored(sim, s2) == 3 }, limit: 5, "S2 hears of them from S1's news")
        XCTAssertEqual(status(s2).syncRounds, 0, "not by comparing")
        // S2 goes away for a while, and S1 takes in a few hundred records from elsewhere.
        sim.remove(s2)
        let writers = (0..<30).map { _ in Identity.generate(bits: 4) }
        let base = UInt64(sim.clock.t * 1000)
        let raws = (0..<300).map { signed("course \($0)|x", by: writers[$0 % 30], time: base + UInt64($0)) }
        XCTAssertEqual(sim.queue.sync { s1.node.archiveImport(raws) }, 300)
        s1.node.record(item("course:99|totals", topic: 10))
        sim.run(5)
        XCTAssertEqual(stored(sim, s1), 304)
        // Back, with what it kept on disk; the rest comes by comparing the digest tree.
        s2 = try server(sim, "S2", seeds: [s1], dir: dir, identity: id2)
        XCTAssertEqual(stored(sim, s2), 3, "loaded from its log")
        sim.run(until: { self.stored(sim, s2) == 304 }, limit: 150, "S2 catches up")
        XCTAssertEqual(root(sim, s1), root(sim, s2), "the two ledgers are the same")
        // Pulled by its own comparisons, or offered by S1's (S1 compares with it too). (The status is the last tick's.)
        sim.run(until: { self.status(s2).received >= 301 }, limit: 5, "S2's status counts them")
        XCTAssertGreaterThanOrEqual(status(s2).received, 301)
        XCTAssertGreaterThan(status(s2).syncPulled, 0)
        // Once they agree, a comparison is a packet each way.
        sim.run(until: { self.root(sim, s1) == self.root(sim, s2) && !self.status(s1).syncing && !self.status(s2).syncing }, limit: 60,
                "both rounds over")
        sim.run(2)
        let t = tap(sim, s1)
        sim.run(65)
        let asks = t.get.filter { $0.from == s2.key && $0.isRequest }
        XCTAssertGreaterThan(asks.count, 0, "they still compare")
        XCTAssert(asks.allSatisfy { $0.kind == 23 && Array($0.payload).count >= 2 && Array($0.payload)[1] == 0 }, "and only the root's digests are asked for")
    }

    func testAFreshServerBootstrapsFromSeveralAtItsOwnPaceAndTheirs() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // The sources hold the same 2,000 records and don't start comparisons of their own here, so every request
        // they get is the newcomer's catching up.
        let quiet: (inout ArchiveBudgets) -> Void = { $0.antiEntropyEvery = 1e6; $0.firstSync = 1e6 }
        let a = try server(sim, "A", quiet), b = try server(sim, "B", seeds: [a], quiet), c = try server(sim, "C", seeds: [a, b], quiet)
        let writers = (0..<100).map { _ in Identity.generate(bits: 4) }
        let base = UInt64(sim.clock.t * 1000)
        let raws = (0..<2000).map { signed("course \($0)|" + String(repeating: "r", count: 150), by: writers[$0 % 100], time: base + UInt64($0)) }
        for n in [a, b, c] { XCTAssertEqual(sim.queue.sync { n.node.archiveImport(raws) }, 2000) }
        sim.run(until: { a.isLinked(to: b) && a.isLinked(to: c) && b.isLinked(to: c) }, limit: 10, "the sources link")
        let f = try server(sim, "F", seeds: [a, b, c])
        let intoF = tap(sim, f)
        let intoSources = [a, b, c].map { tap(sim, $0) }
        let start = sim.clock.t
        let took = sim.run(until: { self.stored(sim, f) == 2000 }, limit: 600, "the newcomer pulls the whole ledger")
        XCTAssertEqual(root(sim, f), root(sim, a))
        let s = status(f)
        // The puller's pace: never more than 4 requests out at once, nor more than 20 a second (4 at once to begin).
        XCTAssertLessThanOrEqual(s.syncMostInFlight, 4)
        let requests = intoSources.flatMap { $0.get.filter { $0.from == f.key && $0.isRequest }.map(\.at) }
        let duration = sim.clock.t - start
        XCTAssertLessThanOrEqual(peak(requests, window: 1), 24)
        XCTAssertLessThanOrEqual(Double(requests.count), 20 * duration + 4)
        // Each source's pace: never more answer packets to one link than 20 a second (20 at once to begin).
        var served: [String: Int] = [:], peaks: [String: Int] = [:]
        for src in [a, b, c] {
            let answers = intoF.get.filter { $0.from == src.key && $0.isAnswer }.map(\.at)
            served[src.name] = answers.count
            peaks[src.name] = peak(answers, window: 1)
            XCTAssertLessThanOrEqual(peak(answers, window: 1), 40, src.name)
            XCTAssertLessThanOrEqual(Double(answers.count), 20 * duration + 20, src.name)
        }
        XCTAssertGreaterThanOrEqual(served.values.filter { $0 > 0 }.count, 2, "it pulled from more than one source: \(served)")
        let recordPackets = intoF.get.filter { $0.kind == 21 }.count
        print("ledger bootstrap: 2,000 records in \(Int(took)) s, \(requests.count) requests (peak \(peak(requests, window: 1))/s),"
              + " answers by source \(served) (peak in 1 s \(peaks)), \(recordPackets) record packets, most in flight \(s.syncMostInFlight),"
              + " busy received \(s.busyReceived), rounds \(s.syncRounds)")
    }

    // MARK: A crowd at once

    func testACrowdReconnectingAtOnceIsToldBusyAndEverythingStillArrives() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try server(sim, "S")
        let into = tap(sim, s)
        var crowd: [SimNet.SimNode] = []
        for i in 0..<200 {
            let d = try device(sim, "D\(i)", seeds: [s], maxLinks: 1) { $0.offerWait = 0.5...1.5 }
            for k in 0..<10 { d.node.record(item("course \(k)|\(i)")) }
            crowd.append(d)
        }
        var wantedAt: [(Double, Int)] = []
        let took = sim.run(until: {
            wantedAt.append((sim.clock.t, self.status(s).wanted))
            return self.stored(sim, s) == 2000
        }, limit: 240, "every record of every device arrives")
        let st = status(s)
        XCTAssertGreaterThan(st.busySent, 0, "the crowd was told to wait")
        // Intake: records in no faster than the budget (200 a second, with 200 at once to begin).
        let records = into.get.filter { $0.kind == 21 }.flatMap { h in Array(repeating: h.at, count: Int(h.payload.first ?? 0)) }
        XCTAssertGreaterThanOrEqual(records.count, 2000)
        XCTAssertLessThan(records.count, 2100, "each record sent about once")
        XCTAssertLessThanOrEqual(peak(records, window: 1), 400)
        let span = (records.max() ?? 0) - (records.min() ?? 0)
        XCTAssertLessThanOrEqual(Double(records.count), 200 * span + 200)
        // No link sent more than 20 a second (each device had only 10).
        let busiest = Dictionary(grouping: into.get.filter { $0.kind == 21 }, by: { $0.from ?? Data() }).values.map { $0.reduce(0) { $0 + Int($1.payload.first ?? 0) } }.max() ?? 0
        XCTAssertLessThanOrEqual(busiest, 10)
        // Busy is never held against anyone, and every device knows its records were taken.
        sim.run(5)
        XCTAssertEqual(s.node.snapshot().defence.peersBanned, 0)
        XCTAssert(crowd.allSatisfy { $0.node.snapshot().defence.peersBanned == 0 })
        let taken = sim.queue.sync { crowd.map { d in d.node.archive.store.deliveries.values.filter { $0.takenBy[s.key] != nil }.count } }
        XCTAssertEqual(taken.filter { $0 == 10 }.count, 200, "every device's records were acked")
        var peakWanted = 0
        for (i, w) in wantedAt.enumerated() where i >= 2 { peakWanted = max(peakWanted, w.1 - wantedAt[i - 2].1) }
        print("ledger crowd: 200 devices × 10 records in \(Int(took)) s; busy sent \(st.busySent);"
              + " records in, peak \(peak(records, window: 1)) in 1 s, average \(Int(Double(records.count) / max(span, 1)))/s;"
              + " wanted, peak \(peakWanted) in 1 s")
    }

    // MARK: Bad records, bad packets

    func testBadRecordsAreRefusedAndOnlyBadPacketsAreHeldAgainstTheSender() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try server(sim, "V")
        let m = try device(sim, "M", seeds: [v])
        sim.run(until: { v.isLinked(to: m) && m.isLinked(to: v) }, limit: 10, "linked")
        let now = UInt64(sim.clock.t * 1000), me = m.node.identity
        let good = signed("good|1", by: me, time: now)
        let future = signed("future|1", by: me, time: now + 20 * 60_000)
        let nope = signed("nope|1", by: me, time: now)
        // Over 1,100 bytes signed, but small enough to fit a packet.
        let big = signed("big|" + String(repeating: "x", count: 1_036), by: me, time: now)
        XCTAssert((1_101...1_170).contains(big.count))
        let unasked = signed("unasked|1", by: me, time: now)
        func slot(_ subject: String) -> ArchiveSlot { ArchiveSlot(writer: me.publicKey, topic: 9, subject: Data(subject.utf8)) }
        func offer(_ subjects: [String]) {
            sim.queue.sync {
                _ = m.node.sendLink(.ledgerOffer, ArchiveWire.offer(subjects.map { ArchiveStore.Entry(slot: slot($0), version: now) }), to: v.key)
            }
            sim.run(0.5)
        }
        func send(_ raws: [Data]) {
            sim.queue.sync { for raw in raws { _ = m.node.sendLink(.ledgerRecords, ArchiveWire.records([raw]).data, to: v.key) } }
            sim.run(0.5)
        }
        offer(["good", "future", "nope", "big"])
        send([good, future, nope, unasked])
        XCTAssertTrue(holds(sim, v, good))
        XCTAssertFalse(holds(sim, v, unasked), "a record nobody asked for is dropped unread")
        XCTAssertEqual(stored(sim, v), 1)
        XCTAssertEqual(status(v).refused, 2, "dated ahead, and with no subject")
        XCTAssertTrue(v.isLinked(to: m), "neither is held against the sender: another version could send them honestly")
        send([big])
        XCTAssertEqual(status(v).refused, 3, "too big for any record")
        XCTAssertTrue(v.isLinked(to: m))
        // A forged record (changed after it was signed): only a dishonest node sends one.
        // The last byte of the body, after the subject (so it's still the slot asked for), just before the signature.
        var forged = signed("forged|1", by: me, time: now)
        forged[forged.count - Wire.signatureSize - 1] ^= 1
        var forged2 = signed("forged2|1", by: me, time: now)
        forged2[forged2.count - Wire.signatureSize - 1] ^= 1
        offer(["forged", "forged2"])
        send([forged, forged2])
        XCTAssertEqual(stored(sim, v), 1)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 1)
        XCTAssertFalse(v.isLinked(to: m))
    }

    func testAMalformedLedgerPacketIsHeldAgainstTheSenderAsOtherBadPacketsAre() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try server(sim, "V")
        let m = try device(sim, "M", seeds: [v]), o = try device(sim, "O", seeds: [v])
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: o) }, limit: 10, "linked")
        sim.queue.sync {
            for kind in [Wire.LinkKind.ledgerOffer, .ledgerWant, .ledgerRecords, .ledgerAck, .ledgerDigests, .ledgerEntries, .ledgerBusy] {
                _ = m.node.sendLink(kind, Data([200, 1]), to: v.key)
                _ = m.node.sendLink(kind, Data([1]), to: v.key)
            }
        }
        sim.run(1)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 1)
        XCTAssertFalse(v.isLinked(to: m))
        XCTAssertTrue(v.isLinked(to: o), "an honest neighbour is unaffected")
    }

    // MARK: Older versions

    func testAPeerWithoutTheFlagIsNeverSentTheLedgerAndGossipIsUnchanged() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try server(sim, "S")
        // An older version: no ledger, no flag. It still gossips results, and the server keeps them.
        let old = try sim.add("Old", seeds: [s])
        let d = try device(sim, "D", seeds: [s])
        for n in [old, d] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        let toOld = tap(sim, old)
        for i in 0..<3 { d.node.record(item("course \(i)|1")) }
        sim.run(until: { old.isLinked(to: s) && d.isLinked(to: s) }, limit: 10, "linked")
        old.node.publish(topic: 5, body: Data("race 7|first".utf8), scope: [.durable, .everywhere])
        // Dated too far ahead, heard as gossip: refused.
        let ahead = MeshNode.sign(item("race 8|x", topic: 5), identity: old.node.identity, time: UInt64((sim.clock.t + 3600) * 1000))
        old.node.forward(ahead, to: s.key)
        sim.run(until: { self.stored(sim, s) == 4 }, limit: 30, "three offered by the device, one heard as gossip from the old version")
        d.node.publish(topic: 1, body: Data("hello".utf8))
        sim.run(20)
        XCTAssertEqual(old.bodies, ["hello"], "gossip goes on as it did")
        XCTAssertEqual(stored(sim, s), 4)
        XCTAssertEqual(toOld.get.filter { (19...25).contains($0.kind) }.count, 0, "and not one ledger message to it")
        XCTAssertGreaterThan(toOld.get.count, 20)
        XCTAssertEqual(s.node.snapshot().peers.first { $0.key == old.key }?.archives, false)
        XCTAssertEqual(d.node.snapshot().peers.first { $0.key == s.key }?.archives, true)
        // A ledger message from a peer that never said it speaks them is dropped, and not held against it.
        sim.queue.sync {
            for _ in 0..<20 { _ = old.node.sendLink(.ledgerOffer, Data([200]), to: s.key) }
        }
        sim.run(1)
        XCTAssertEqual(s.node.snapshot().defence.peersBanned, 0)
        XCTAssertTrue(s.isLinked(to: old))
    }

    // MARK: Fetching

    func testADeviceFetchesRecordsBySlotWithoutKeepingThem() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s = try server(sim, "S")
        let tally = Identity.generate(bits: 4)
        let now = UInt64(sim.clock.t * 1000)
        let totals = (0..<3).map { signed("course:london:city:\($0)|riders=\($0)", by: tally, time: now, topic: 10) }
        XCTAssertEqual(sim.queue.sync { s.node.archiveImport(totals) }, 3)
        let d = try device(sim, "D", seeds: [s])
        let got = events(d)
        sim.run(until: { d.isLinked(to: s) }, limit: 10, "linked")
        let slots = (0..<4).map { MeshNode.slot(writer: tally.publicKey, topic: 10, subject: Data("course:london:city:\($0)".utf8)) }
        d.node.fetch(slots: slots)
        sim.run(until: { got.get.count == 3 }, limit: 10, "the three that exist arrive")
        let raws = Set(got.get.compactMap { e -> Data? in if case .archived(let raw, _, let writer, _) = e, writer == tally.publicKey { return raw }; return nil })
        XCTAssertEqual(raws, Set(totals))
        XCTAssertEqual(stored(sim, d), 0, "a device keeps nobody else's records")
        sim.run(40)
        XCTAssertEqual(got.get.count, 3, "the missing one is asked for a few times, then given up")
        XCTAssertEqual(sim.queue.sync { d.node.archive.fetches.count }, 0)
    }
}

extension ArchiveTests {
    /// A server whose rules refuse records another holds (a version that's stricter, or knows fewer topics) asks for
    /// each once: it can't file one, so it's matched to the slot it was asked for, and neither the other's offers nor
    /// the comparisons that never agree ask for it again.
    func testRecordsAServersRulesRefuseAreAskedForOnce() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let fast: (inout ArchiveBudgets) -> Void = { $0.antiEntropyEvery = 5; $0.firstSync = 1 }
        var strict = Self.policy(fast)
        let loose = strict.subject
        strict.subject = { t, b, w in b.contains(UInt8(ascii: "#")) ? nil : loose(t, b, w) }
        let a = try server(sim, "A", fast)
        let writer = Identity.generate(bits: 4), base = UInt64(sim.clock.t * 1000)
        let raws = ["s1|ok", "s2|#bad", "s3|#bad"].enumerated().map { signed($1, by: writer, time: base + UInt64($0)) }
        XCTAssertEqual(sim.queue.sync { a.node.archiveImport(raws) }, 3)
        let b = try sim.add("B", role: .relay, seeds: [a]) {
            $0.archive = strict
            $0.archives = true
        }
        sim.run(until: { self.stored(sim, b) == 1 }, limit: 60, "B keeps the one its rules take")
        sim.run(until: { sim.queue.sync { b.node.archive.refused.count } == 2 }, limit: 60, "and refuses the others by their slots")
        sim.run(10)
        let t = tap(sim, a)
        sim.run(60)
        let fromB = t.get.filter { $0.from == b.key }
        XCTAssertGreaterThan(fromB.filter(\.isRequest).count, 0, "they still compare")
        XCTAssertEqual(fromB.filter { $0.kind == 20 }.count, 0, "but nothing is asked for again")
        XCTAssertEqual(stored(sim, b), 1)
    }
}

