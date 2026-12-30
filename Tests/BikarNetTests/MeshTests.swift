import XCTest
@testable import BikarNet

/// Whole nodes on a simulated internet: finding each other, linking through the networks that make it hard, and
/// getting presence and messages across.
final class MeshTests: XCTestCase {
    func testPeersFindEachOtherThroughASeedAndSwapPresenceAndMessages() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let b = try sim.add("B")
        let a = try sim.add("A", seeds: [b])
        let c = try sim.add("C", seeds: [b])
        a.node.setLocal(channel: 1, position: 100, presence: Data("a's state".utf8))
        b.node.setLocal(channel: 1, position: 120, presence: Data("b's state".utf8))
        c.node.setLocal(channel: 1, position: 140, presence: Data("c's state".utf8))
        sim.run(until: { a.isLinked(to: c) && c.isLinked(to: a) }, limit: 20, "A and C should meet through B's peer exchange")
        sim.run(2)
        let seen = try XCTUnwrap(a.peer(c))
        XCTAssertEqual(seen.presence, Data("c's state".utf8))
        XCTAssertEqual(seen.position, 140)
        XCTAssertEqual(seen.channel, 1)
        XCTAssertEqual(seen.card?.profile, Data("C".utf8))
        XCTAssertFalse(seen.viaRelay)
        XCTAssertNotNil(seen.rtt)
        XCTAssertEqual(a.health.state, .connected)

        a.node.publish(topic: 7, body: Data("sprint".utf8))
        a.node.publish(topic: 8, body: Data("thumbs".utf8), to: b.key)
        sim.run(2)
        XCTAssertEqual(c.bodies, ["sprint"], "delivered once, however many peers pass it on")
        XCTAssertEqual(b.bodies.sorted(), ["sprint", "thumbs"])
        XCTAssertEqual(a.bodies, [], "nobody is told what they said themselves")
        XCTAssertEqual(b.items.get.first { $0.item.topic == 8 }?.from, a.key)
    }

    func testNodesOnDifferentNetworksIgnoreEachOther() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A")
        let stranger = try sim.add("S", seeds: [a]) { $0.network = "another-network" }
        sim.run(10)
        XCTAssertFalse(a.isLinked(to: stranger))
        XCTAssertEqual(a.node.snapshot().peers.count, 0)
    }

    // MARK: Getting through NATs

    func testTwoHomeRoutersLinkDirectlyOnceIntroduced() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let seed = try sim.add("seed", role: .relay)
        let a = try sim.add("A", v4: .restricted, seeds: [seed])
        let b = try sim.add("B", v4: .restricted, seeds: [seed])
        for (n, pos) in [(a, Float(100)), (b, 130)] { n.node.setLocal(channel: 1, position: pos, presence: Data(n.name.utf8)) }
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 30, "both sides greeting at once should open both routers")
        sim.run(3)
        XCTAssertEqual(a.peer(b)?.viaRelay, false, "a direct link, not a relayed one")
        XCTAssertEqual(b.peer(a)?.viaRelay, false)
        XCTAssertEqual(a.peer(b)?.presence, Data("B".utf8))
        XCTAssertEqual(a.health.nat, .easy, "the seed and B both see A at the same address")
    }

    func testTwoHomeRoutersWithNothingButTheDHTStillLink() throws {
        // No seed, no relay, no mutual peer: each only learns the other's public address (as the DHT would give it),
        // ten seconds apart. The first one's greetings bounce off the other's router but open its own; the second's
        // then get through.
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A", v4: .restricted), b = try sim.add("B", v4: .restricted)
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 40, presence: Data("B".utf8))
        a.node.connect(to: [b.transport.endpoint])
        sim.run(10)
        XCTAssertFalse(a.isLinked(to: b), "one side alone can't get through the other's router")
        b.node.connect(to: [a.transport.endpoint])
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 15, "the second greeting meets an open door")
        sim.run(3)
        XCTAssertEqual(a.peer(b)?.presence, Data("B".utf8))
        XCTAssertEqual(a.peer(b)?.viaRelay, false)
        // A strict network and a home router can't do this: there's no address the first could have opened.
        let phone = try sim.add("phone", v4: .symmetric)
        phone.node.connect(to: [a.transport.endpoint])
        sim.run(5)
        a.node.connect(to: [phone.transport.endpoint])
        sim.run(20)
        XCTAssertFalse(a.isLinked(to: phone), "this pair needs a relay")
    }

    func testAStrictNetworkRidesThroughARelay() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay)
        let phone = try sim.add("phone", v4: .symmetric, seeds: [relay])
        let home = try sim.add("home", v4: .restricted, seeds: [relay])
        phone.node.setLocal(channel: 1, position: 100, presence: Data("phone".utf8))
        home.node.setLocal(channel: 1, position: 130, presence: Data("home".utf8))
        sim.run(until: { phone.isLinked(to: home) && home.isLinked(to: phone) }, limit: 40, "they can't link directly, so the relay carries them")
        sim.run(5)
        XCTAssertEqual(phone.peer(home)?.viaRelay, true)
        XCTAssertEqual(home.peer(phone)?.viaRelay, true)
        XCTAssertEqual(phone.peer(home)?.presence, Data("home".utf8), "presence crosses the relay")
        XCTAssertEqual(home.peer(phone)?.presence, Data("phone".utf8))
        XCTAssertEqual(phone.peer(relay)?.viaRelay, false)
        XCTAssertGreaterThan(relay.node.snapshot().relayedBytes, 500)
        XCTAssertEqual(phone.health.relayedLinks, 1)
        XCTAssertEqual(phone.health.anchors, 1)
        phone.node.publish(topic: 1, body: Data("finish".utf8), scope: [.durable])
        sim.run(3)
        XCTAssertEqual(home.bodies, ["finish"])
        // The link stays up for minutes, not just long enough to be counted.
        sim.run(90)
        XCTAssert(phone.isLinked(to: home) && home.isLinked(to: phone))
        XCTAssertFalse(phone.events.get.contains { $0.hasPrefix("left") }, "\(phone.events.get)")
    }

    func testTwoStrictNetworksStillMeetThroughARelay() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay)
        let a = try sim.add("A", v4: .symmetric, seeds: [relay])
        let b = try sim.add("B", v4: .symmetric, seeds: [relay])
        a.node.setLocal(channel: 2, position: 10, presence: Data("A".utf8))
        b.node.setLocal(channel: 2, position: 20, presence: Data("B".utf8))
        sim.run(until: { a.peer(b)?.presence != nil && b.peer(a)?.presence != nil }, limit: 40, "the worst case: both behind strict networks")
        XCTAssertEqual(a.peer(b)?.viaRelay, true)
    }

    func testARelayThatLeavesIsReplacedByAnother() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let r1 = try sim.add("r1", role: .relay)
        let r2 = try sim.add("r2", role: .relay, seeds: [r1])
        let a = try sim.add("A", v4: .symmetric, seeds: [r1, r2])
        let b = try sim.add("B", v4: .symmetric, seeds: [r1, r2])
        a.node.setLocal(channel: 2, position: 10, presence: Data("A".utf8))
        b.node.setLocal(channel: 2, position: 20, presence: Data("B".utf8))
        sim.run(until: { a.isLinked(to: b) && b.isLinked(to: a) }, limit: 40, "linked through one of the relays")
        sim.run(5)
        // Whichever relay is carrying them goes away without a word.
        let carrying = sim.nodes.first { $0.node.snapshot().relayedBytes > 0 && $0.node.snapshot().health.relaying } ?? r1
        sim.kill(carrying)
        let before = sim.clock.t
        sim.run(until: { (a.peer(b)?.presenceAge ?? 99) < 2 && (b.peer(a)?.presenceAge ?? 99) < 2 && sim.clock.t - before > 35 },
                limit: 90, "presence should flow again through the other relay")
        XCTAssert(a.isLinked(to: b))
    }

    // MARK: IPv6

    func testAnIPv6OnlyPhoneLinksToIPv6PeersDirectlyAndToIPv4ThroughItsGateway() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // The seed has only IPv4. The phone has no IPv4 at all, only IPv6 and its carrier's gateway.
        let seed = try sim.add("seed", role: .relay)
        let phone = try sim.add("phone", nat64: true, seeds: [seed])
        let fibre = try sim.add("fibre", v4: .restricted, v6: true, seeds: [seed])
        let old = try sim.add("old", v4: .restricted, seeds: [seed])
        for (n, pos) in [(phone, Float(10)), (fibre, 20), (old, 30)] { n.node.setLocal(channel: 1, position: pos, presence: Data(n.name.utf8)) }
        sim.run(until: { phone.isLinked(to: seed) }, limit: 15, "IPv4 through the gateway")
        sim.run(until: { phone.isLinked(to: fibre) && fibre.isLinked(to: phone) }, limit: 30, "the addresses learned through the seed")
        sim.run(until: { phone.peer(fibre)?.endpoint?.isV4 == false && fibre.peer(phone)?.endpoint?.isV4 == false }, limit: 60, "the link should settle on IPv6")
        sim.run(20)
        XCTAssertEqual(phone.peer(fibre)?.endpoint?.isV4, false, "linked over IPv6")
        XCTAssertEqual(phone.peer(fibre)?.viaRelay, false)
        sim.run(until: { phone.peer(old)?.presence != nil && old.peer(phone)?.presence != nil }, limit: 40, "an IPv4-only peer, one way or another")
        XCTAssertEqual(phone.health.gateway, true)
        XCTAssertEqual(phone.health.ipv6, true)
        XCTAssertEqual(phone.health.ipv4, false)
    }

    // MARK: When it can't work

    func testABlockedNetworkIsReportedAsBlocked() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let seed = try sim.add("seed")
        let office = try sim.add("office", v4: .blocked, seeds: [seed])
        sim.run(5)
        XCTAssertEqual(office.health.state, .starting, "too soon to say")
        sim.run(20)
        XCTAssertEqual(office.health.state, .blocked)
        XCTAssertEqual(office.node.snapshot().linked, 0)
        // A node that's simply alone (the internet answers, nobody else is there) is searching, not blocked.
        let alone = try sim.add("alone", seeds: [seed])
        sim.run(until: { alone.isLinked(to: seed) }, limit: 10, "the seed answers")
        sim.remove(seed)
        sim.run(45)
        XCTAssertEqual(alone.health.state, .searching)
    }

    func testTheKindOfRouterIsWorkedOutFromWhatPeersSee() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let s1 = try sim.add("s1", role: .relay)
        let s2 = try sim.add("s2", role: .relay, seeds: [s1])
        let easy = try sim.add("easy", v4: .restricted, seeds: [s1, s2])
        let strict = try sim.add("strict", v4: .symmetric, seeds: [s1, s2])
        sim.run(until: { easy.isLinked(to: s1) && easy.isLinked(to: s2) && strict.isLinked(to: s1) && strict.isLinked(to: s2) }, limit: 15, "both link to both seeds")
        sim.run(2)
        XCTAssertEqual(easy.health.nat, .easy, "both seeds see the same address")
        XCTAssertEqual(strict.health.nat, .strict, "each seed sees a different port")
        XCTAssertEqual(s1.health.nat, .open, "greetings arrive unasked")
        XCTAssertEqual(easy.node.snapshot().publicEndpoint, easy.transport.endpoint)
    }

    /// A peer can say its clock reads anything. One out of all reason is left out of the network's time (with one or
    /// two links its word would be the time, a clock years out included); one a little out still counts.
    func testAWildClockIsLeftOutOfTheNetworksTime() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let b = try sim.add("B", clockAhead: 20)
        let liar = try sim.add("liar", clockAhead: 1e12)
        let a = try sim.add("A", seeds: [b, liar])
        sim.run(until: { a.peer(b)?.clockOffset != nil && a.peer(liar)?.clockOffset != nil }, limit: 20, "A links to both and times them")
        sim.run(3)
        XCTAssertEqual(a.peer(b)?.clockOffset ?? 0, 20, accuracy: 0.5)
        XCTAssertGreaterThan(a.peer(liar)?.clockOffset ?? 0, 1e11, "the liar's clock is measured")
        // Were it counted, the median of two links would be half of 1e12 s, which overflows the app's millisecond stamps.
        XCTAssertEqual(a.node.snapshot().clockOffset, 10, accuracy: 0.5, "but only B's counts: half of 20 s, each side meeting the other halfway")
    }

    func testTheNetworksTimeIsTheMedianOfEveryonesClocks() {
        XCTAssertEqual(MeshNode.networkOffset([]), 0)
        XCTAssertEqual(MeshNode.networkOffset([20]), 10, "two alone meet halfway")
        XCTAssertEqual(MeshNode.networkOffset([4, 4, 4, 4]), 4, "one wrong clock among five comes all the way")
        XCTAssertEqual(MeshNode.networkOffset([-4, 0, 0, 0]), 0, "and the others don't move for it")
        XCTAssertEqual(MeshNode.networkOffset([0, 6, 2]), 1, "an even number: halfway between the middle two")
    }

    /// Everyone rides, so nobody has a quiet link to ping: each still times every other's clock as they link.
    func testOneWrongClockIsPutRightAndNobodyElsesMoves() throws {
        for old in [false, true] {
            let sim = SimNet()
            defer { sim.stop() }
            let ahead = [0, 0, 20.0, 0, 0]
            var riders: [SimNet.SimNode] = []
            for (i, a) in ahead.enumerated() {
                let n = try sim.add("r\(i)", seeds: riders, clockAhead: a)
                n.node.setLocal(channel: 1, position: Float(i * 10), presence: Data("r".utf8))
                riders.append(n)
            }
            // A link made as versions before 2.8 make it is timed no less.
            sim.queue.sync { riders[4].node.movesUnproved = old }
            sim.run(until: { riders.allSatisfy { a in riders.allSatisfy { b in a === b || a.isLinked(to: b) } } }, limit: 20, "everyone is linked")
            sim.run(5)
            for (n, a) in zip(riders, ahead) {
                XCTAssertEqual(a + n.node.snapshot().clockOffset, 0, accuracy: 0.1, "\(n.name) has the time the right clocks have (old: \(old))")
            }
        }
    }
}
