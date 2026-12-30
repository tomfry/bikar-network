import XCTest
@testable import BikarNet

/// The things that go wrong on real networks: lost packets, peers that join late, phones that change network,
/// apps that restart, and people who send what they shouldn't.
final class RobustnessTests: XCTestCase {
    // MARK: Messages that must arrive

    func testDurableMessagesSurviveHeavyLossAndReachEveryone() throws {
        // A quarter of all packets lost, and peers strung along a road so each is linked to few others.
        let sim = SimNet(loss: 0.25)
        defer { sim.stop() }
        let seed = try sim.add("seed", role: .relay)
        var riders: [SimNet.SimNode] = []
        for i in 0..<8 {
            let n = try sim.add("r\(i)", v4: i % 2 == 0 ? .restricted : .open, seeds: [seed]) { $0.maxLinks = 4 }
            n.node.setLocal(channel: 1, position: Float(i) * 900, presence: Data("r\(i)".utf8))
            riders.append(n)
        }
        sim.run(until: { riders.allSatisfy { $0.node.snapshot().linked >= 2 } }, limit: 60, "everyone finds a couple of links despite the loss")
        for (i, r) in riders.enumerated() { r.node.publish(topic: 1, body: Data("crossing \(i)".utf8), scope: [.durable]) }
        let took = sim.run(until: { riders.allSatisfy { Set($0.bodies).count == 7 } }, limit: 60, "every rider should hold every other rider's crossing")
        XCTAssertLessThan(took, 45)
        for r in riders { XCTAssertEqual(r.bodies.count, Set(r.bodies).count, "\(r.name) was told something twice") }
    }

    func testALateJoinerCatchesUpOnWhatItMissed() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let seed = try sim.add("seed", role: .relay)
        let a = try sim.add("A", seeds: [seed]), b = try sim.add("B", seeds: [seed])
        a.node.setLocal(channel: 3, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 3, position: 50, presence: Data("B".utf8))
        sim.run(until: { a.isLinked(to: b) }, limit: 20, "A and B link")
        for i in 0..<12 { a.node.publish(topic: 1, body: Data("lap \(i)".utf8), scope: [.durable]) }
        a.node.publish(topic: 2, body: Data("a wave".utf8))
        a.node.publish(topic: 1, body: Data("elsewhere".utf8), scope: [.durable])
        sim.run(120)
        // Two minutes later a third rider arrives on the same channel, and one on another.
        let late = try sim.add("late", v4: .restricted, seeds: [seed])
        let other = try sim.add("other", seeds: [seed])
        late.node.setLocal(channel: 3, position: 80, presence: Data("late".utf8))
        other.node.setLocal(channel: 4, position: 80, presence: Data("other".utf8))
        sim.run(until: { Set(late.bodies).isSuperset(of: (0..<12).map { "lap \($0)" }) }, limit: 30, "the late rider should be handed the race so far")
        XCTAssertFalse(late.bodies.contains("a wave"), "what wasn't durable is gone")
        XCTAssertEqual(late.bodies.count, Set(late.bodies).count)
        sim.run(10)
        XCTAssertEqual(other.bodies, [], "another channel's messages stay off this one")
    }

    func testRepeatedSummariesReachTheEndOfABusyBucketAndOlderBuckets() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a])
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 10, "linked")
        // Watch the ranges without answering them, as if the packets back to A were lost.
        let received = Box<[GossipStore.IDRange]>([])
        b.transport.setHandler { data, _ in
            guard let frame = Wire.frame(data), frame.kind == .ids,
                  let (_, range) = GossipStore.decodeRange(frame.payload) else { return }
            received.with { $0.append(range) }
        }
        let summary = GossipStore.encode(summary: [], channel: 1)
        sim.queue.sync {
            // Thirteen packets of ids in the newest bucket, plus six older buckets.
            for n in 0..<1447 {
                var id = Data()
                id.appendBE(UInt64(n))
                let time = UInt64((sim.clock.t - 30 * Double(max(n - 1440, 0))) * 1000)
                _ = a.node.store.insert(id: id, raw: id, channel: 1, everywhere: false,
                                        durable: true, time: time, now: sim.clock.t)
            }
        }
        for _ in 0..<3 {
            let before = received.get.count
            sim.queue.sync { a.node.receiveSummary(summary, from: b.key) }
            sim.run(0.1)
            XCTAssertLessThanOrEqual(received.get.count - before, 12)
        }
        XCTAssertEqual(Set(received.get.flatMap(\.ids)).count, 1447)
    }

    func testOldMessagesStopBeingHandedOn() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a])
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 10, presence: Data("B".utf8))
        sim.run(until: { a.isLinked(to: b) }, limit: 10, "A and B link")
        a.node.publish(topic: 1, body: Data("old news".utf8), scope: [.durable])
        sim.run(25 * 60)
        XCTAssertEqual(a.node.snapshot().itemsHeld, 0, "kept twenty minutes, no longer")
        let late = try sim.add("late", seeds: [a])
        late.node.setLocal(channel: 1, position: 20, presence: Data("late".utf8))
        sim.run(20)
        XCTAssertEqual(late.bodies, [])
    }

    // MARK: Changing network, and coming back

    func testALinkSurvivesThePeerChangingNetwork() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let seed = try sim.add("seed", role: .relay)
        let home = try sim.add("home", v4: .restricted, seeds: [seed])
        let phone = try sim.add("phone", v4: .restricted, seeds: [seed])
        home.node.setLocal(channel: 1, position: 0, presence: Data("home".utf8))
        phone.node.setLocal(channel: 1, position: 30, presence: Data("phone".utf8))
        sim.run(until: { home.isLinked(to: phone) && phone.isLinked(to: home) }, limit: 30, "linked")
        sim.run(5)
        let before = home.peer(phone)?.endpoint
        // The phone walks out of Wi-Fi range: new address, old one dead.
        sim.net.move(phone.transport)
        sim.run(until: { home.peer(phone)?.endpoint != before && (home.peer(phone)?.presenceAge ?? 99) < 1.5 && (phone.peer(home)?.presenceAge ?? 99) < 1.5 },
                limit: 30, "presence should flow again, at the phone's new address")
        XCTAssertFalse(home.events.get.contains { $0.hasPrefix("left") }, "the link was never dropped: \(home.events.get)")
        XCTAssertEqual(home.peer(phone)?.endpoint, phone.transport.endpoint)
        XCTAssertEqual(phone.node.snapshot().publicEndpoint, phone.transport.endpoint, "and it has learned its own new address")
    }

    func testAPeerThatRestartsLinksAgainAtOnce() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A")
        let identity = Identity.generate(bits: 8)
        let b1 = try sim.add("B", seeds: [a], identity: identity)
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b1.node.setLocal(channel: 1, position: 10, presence: Data("first run".utf8))
        sim.run(until: { a.isLinked(to: b1) && a.peer(b1)?.presence != nil }, limit: 10, "linked")
        // The app is killed (no goodbye) and started again: the same identity, a new session.
        sim.kill(b1)
        let b2 = try sim.add("B", seeds: [a], identity: identity)
        b2.node.setLocal(channel: 1, position: 10, presence: Data("second run".utf8))
        sim.run(until: { a.peer(b2)?.presence == Data("second run".utf8) && b2.peer(a)?.presence != nil }, limit: 15,
                "A should be talking to the new session within seconds, not after a timeout")
    }

    /// A node whose clock reads before 1970 (a test's simulated clock set back, say) stamps what it sends 0 rather than
    /// stopping: turning such a time into milliseconds would trap, and take a whole test run down with it.
    func testAClockBefore1970DoesntStopANode() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a], clockAhead: -sim.clock.t - 7200)
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 10, presence: Data("B".utf8))
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 10, "they link")
        b.node.publish(topic: 1, body: Data("crossing".utf8))
        sim.run(until: { a.bodies.contains("crossing") }, limit: 5, "and what it sends arrives")
    }

    // MARK: People who send what they shouldn't

    /// A host that isn't a node: it records what it's sent and can send anything.
    private final class Attacker: @unchecked Sendable {
        let transport: MemoryTransport
        let got = Box<[Data]>([])
        init(_ sim: SimNet) {
            transport = sim.net.makeTransport()
            let clock = sim.clock
            transport.now = { clock.t }
            transport.setHandler { [got] data, _ in got.with { $0.append(data) } }
        }
    }

    func testAnOverheardGreetingCantBeUsedToFloodAnyoneOrStealALink() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a])
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 10, presence: Data("B".utf8))
        let attacker = Attacker(sim)
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 10, "linked")
        // A genuine greeting of B's, as someone listening on the network would have recorded it.
        let helloFromB = sim.queue.sync { b.node.makeHello(padded: true) }
        let endpointBefore = a.peer(b)?.endpoint
        // 1. Replayed at A from the attacker's address, 50 times.
        for _ in 0..<50 { attacker.transport.send(helloFromB, to: a.transport.endpoint) }
        sim.run(3)
        XCTAssertEqual(a.peer(b)?.endpoint, endpointBefore, "a replayed greeting doesn't move the link")
        XCTAssert(a.isLinked(to: b) && (a.peer(b)?.presenceAge ?? 99) < 1.5, "and the real link carries on")
        let replies = attacker.got.get
        XCTAssertLessThanOrEqual(replies.count, 50, "at most one reply per greeting")
        XCTAssertLessThanOrEqual(replies.map(\.count).max() ?? 0, helloFromB.count, "and no bigger than what was sent: no amplification")
        // 2. Without the secret, nothing else gets any answer at all: not a peer list, not a relay.
        attacker.got.with { $0 = [] }
        var forged = Data([0xB1, 0x4C, Wire.LinkKind.getPeers.rawValue])
        forged.append(Data(repeating: 0x55, count: 8 + 12))
        for _ in 0..<50 { attacker.transport.send(forged, to: a.transport.endpoint) }
        attacker.transport.send(Data("d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe".utf8), to: a.transport.endpoint)
        attacker.transport.send(Data(repeating: 0xB1, count: 900), to: a.transport.endpoint)
        sim.run(2)
        XCTAssertEqual(attacker.got.get.count, 0)
    }

    func testARecordedLinkPacketIsRefusedTheSecondTime() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a])
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 10, presence: Data("at 10".utf8))
        sim.run(until: { a.peer(b)?.presence != nil }, limit: 10, "linked")
        // Capture one of B's presence packets as A would receive it, then move B on.
        let recorded: Data = sim.queue.sync {
            let p = b.node.peers[a.key]!
            var w = ByteWriter()
            w.u8(1); w.float(10); w.bytes(Data("at 10".utf8))
            return Wire.seal(.presence, payload: w.data, link: p.theirLink, counter: p.counter, secret: p.secret!)
        }
        b.node.setLocal(channel: 1, position: 500, presence: Data("at 500".utf8))
        sim.run(3)
        XCTAssertEqual(a.peer(b)?.presence, Data("at 500".utf8))
        let attacker = Attacker(sim)
        for _ in 0..<10 { attacker.transport.send(recorded, to: a.transport.endpoint) }
        sim.run(1)
        XCTAssertEqual(a.peer(b)?.position, 500, "the old position doesn't come back")
        XCTAssertEqual(a.peer(b)?.endpoint, b.transport.endpoint, "and the link isn't redirected to the sender of the copy")
    }

    // MARK: Many peers

    func testAMixedCrowdSeesItsNeighbours() throws {
        let sim = SimNet(loss: 0.02)
        defer { sim.stop() }
        let relays = [try sim.add("relay1", role: .relay), try sim.add("relay2", role: .relay)]
        _ = try sim.add("relay-link", role: .relay, seeds: relays)
        let kinds: [(MemorySwitch.NAT?, Bool, Bool)] = [(.restricted, false, false), (.restricted, true, false), (.symmetric, false, false),
                                                        (.open, false, false), (nil, false, true), (.fullCone, false, false)]
        var riders: [SimNet.SimNode] = []
        for i in 0..<36 {
            let k = kinds[i % kinds.count]
            let n = try sim.add("r\(i)", v4: k.0, v6: k.1, nat64: k.2, seeds: [relays[i % 2]])
            n.node.setLocal(channel: 1, position: Float(i) * 25, presence: Data("r\(i)".utf8))
            riders.append(n)
        }
        sim.run(60)
        var seen = 0, expected = 0
        for (i, r) in riders.enumerated() {
            let snap = r.node.snapshot()
            for (j, other) in riders.enumerated() where i != j && abs(i - j) * 25 < 400 {
                expected += 1
                if let p = snap.peers.first(where: { $0.key == other.key }), p.presenceAge < 3 { seen += 1 }
            }
        }
        XCTAssertGreaterThan(Double(seen) / Double(expected), 0.97, "\(seen) of \(expected) neighbour pairs have fresh presence")
        let strict = riders.filter { $0.health.nat == .strict }
        XCTAssertEqual(strict.count, 6, "the six on strict networks know it")
        XCTAssert(strict.allSatisfy { $0.health.relayedLinks > 0 })
    }
}
