import Foundation
import XCTest
@testable import BikarNet

/// What one peer, or one place, can use up of a node: its links, memory, relay seats, upload and store, and other
/// riders' good name.
final class LimitsTests: XCTestCase {
    private func linkedPair(_ sim: SimNet) throws -> (SimNet.SimNode, SimNet.SimNode) {
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) && m.isLinked(to: v) }, limit: 5, "linked")
        sim.run(1)
        return (v, m)
    }

    private func randomKey() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

    /// A linked, proved peer of `n`'s, made up.
    private func addLink(_ n: MeshNode, site: UInt32, port: UInt16, now: Double) -> Data {
        var p = MeshNode.Peer(key: randomKey(), source: "test", firstSeen: now)
        p.linked = true
        p.endpoint = Endpoint(v4: site, port: port)
        p.endpointProved = true
        p.lastHeard = now
        n.peers[p.key] = p
        n.setLinked(p.key, true)
        return p.key
    }

    // MARK: Links

    func testARelayHoldsNoMoreLinksThanItsLimit() throws {
        for old in [false, true] {
            let sim = SimNet()
            defer { sim.stop() }
            let relay = try sim.add("relay", role: .relay) { $0.maxLinks = 5 }
            var peers: [SimNet.SimNode] = []
            for i in 0..<10 {
                let p = try sim.add("p\(i)", seeds: [relay])
                sim.queue.sync { p.node.movesUnproved = old }
                peers.append(p)
            }
            sim.run(20)
            XCTAssertEqual(relay.node.snapshot().linked, 5)
            XCTAssertEqual(peers.filter { $0.isLinked(to: relay) }.count, 5, "and those turned away know it (old: \(old))")
            XCTAssert(peers.allSatisfy { $0.node.snapshot().defence.peersBanned == 0 })
            // One leaves, and there's room for another.
            sim.remove(try XCTUnwrap(peers.first { relay.isLinked(to: $0) }))
            let late = try sim.add("late", seeds: [relay])
            sim.run(until: { late.isLinked(to: relay) || relay.node.snapshot().linked == 5 }, limit: 20, "the place is taken")
        }
    }

    func testOnePlaceCantFillARelayButAFleetFits() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.maxLinks = 1000 }
        let n = relay.node, home: UInt32 = 0x2D40_0001
        sim.queue.sync {
            let here = Endpoint(v4: home, port: 9), elsewhere = Endpoint(v4: 0x2D40_0002, port: 9)
            for i in 0..<400 { _ = addLink(n, site: home, port: UInt16(1000 + i), now: sim.clock.t) }
            XCTAssert(n.hasRoom(for: here), "400 bots on one Mac are welcome while there's plenty of room")
            for i in 0..<350 { _ = addLink(n, site: 0x2D41_0000 + UInt32(i), port: 6881, now: sim.clock.t) }
            XCTAssertFalse(n.hasRoom(for: here), "three quarters full, a place with a quarter of the links gets no more")
            XCTAssert(n.hasRoom(for: elsewhere))
            for i in 0..<200 { _ = addLink(n, site: 0x2D40_0002, port: UInt16(1000 + i), now: sim.clock.t) }
            XCTAssert(n.hasRoom(for: elsewhere), "200 riders behind one mobile network's address are under that")
            for i in 0..<50 { _ = addLink(n, site: 0x2D42_0000 + UInt32(i), port: 6881, now: sim.clock.t) }
            XCTAssertFalse(n.hasRoom(for: Endpoint(v4: 0x2D43_0000, port: 1)), "a thousand is a thousand")
            XCTAssertFalse(n.hasRoom(for: nil))
        }
    }

    // MARK: Introductions, summaries and greetings

    func testPeersCantHaveARelayFloodSomeoneWithIntroductions() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay)
        let v = try sim.add("V", seeds: [relay])
        let attackers = try (0..<4).map { try sim.add("a\($0)", seeds: [relay]) }
        sim.run(until: { v.isLinked(to: relay) && attackers.allSatisfy { $0.isLinked(to: relay) } }, limit: 10, "linked")
        for _ in 0..<200 {
            sim.queue.sync { for a in attackers { for _ in 0..<8 { _ = a.node.sendLink(.introduce, v.key, to: relay.key) } } }
            sim.run(0.05)
        }
        sim.run(1)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 0, "the relay isn't cut off for what others asked of it")
        XCTAssert(v.isLinked(to: relay))
    }

    func testIntroductionsOverTheLimitAreDroppedAndNotHeldAgainstTheRelay() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, r) = try linkedPair(sim)
        // A relay before the limits passes on whatever it's asked to.
        sim.queue.sync {
            var admitted = 0
            for _ in 0..<2000 where v.node.admitLinkPacket(from: r.key, kind: .introduced, now: sim.clock.t) { admitted += 1 }
            XCTAssertLessThanOrEqual(admitted, 100)
            XCTAssertNil(v.node.defences.scores[r.key])
            XCTAssert(v.node.admitLinkPacket(from: r.key, now: sim.clock.t), "its other packets are untouched")
        }
        // The same peer introduced again and again is greeted only a few times.
        let to = Endpoint(v4: 0x2D77_0001, port: 6881), key = randomKey()
        let entry = PeerEntry(key: key, role: .peer, relays: false, channel: 1, position: 0, endpoints: [to])
        sim.queue.sync {
            let before = v.node.defences.introducedKey.peek(key, now: sim.clock.t)
            for _ in 0..<10 { v.node.receiveIntroduced(PeerEntry.encode([entry]).data, from: r.key) }
            XCTAssert(before && !v.node.defences.introducedKey.peek(key, now: sim.clock.t))
        }
    }

    func testARelayCantUseUpWhatAPeerSendsThroughAnother() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, bad) = try linkedPair(sim)
        let rider = randomKey(), good = randomKey(), packet = rider + Data(count: 40)
        sim.queue.sync {
            for _ in 0..<1000 { _ = v.node.admitLinkPacket(from: bad.key, kind: .relayed, payload: packet, now: sim.clock.t) }
            XCTAssertFalse(v.node.admitLinkPacket(from: bad.key, kind: .relayed, payload: packet, now: sim.clock.t))
            XCTAssert(v.node.admitLinkPacket(from: good, kind: .relayed, payload: packet, now: sim.clock.t))
        }
    }

    func testARelayCantUseUpTheGreetingsWeAnswer() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, bad) = try linkedPair(sim)
        sim.queue.sync {
            let ids = (0..<60).map { _ in Identity.generate(bits: 8) }
            var answered = 0
            for id in ids {
                let h = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce, profile: Data()),
                                  exchange: LinkExchange().publicKey, linkSalt: 7, channel: 1, position: 0, relays: false, addresses: [])
                let packet = Wire.seal(.hello, payload: h.encoded(), identity: id, time: UInt64(sim.clock.t * 1000))
                if v.node.admitGreeting(Wire.peek(packet)!, h, from: bad.transport.endpoint, relayedBy: bad.key, size: packet.count) { answered += 1 }
            }
            XCTAssertLessThanOrEqual(answered, 30)
            XCTAssertGreaterThan(v.node.defences.greetBudget.available(now: sim.clock.t), 5, "there's room left for others")
        }
    }

    func testAListOfOneHostsPortsDoesntMakeUsFloodIt() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        sim.run(0.5)
        let host: UInt32 = 0x2D66_0001
        sim.queue.sync {
            v.node.found((0..<1000).map { Endpoint(v4: host, port: UInt16(2000 + $0)) }, source: "dht")
            XCTAssertLessThanOrEqual(v.node.probes.count, MeshNode.probesPerSite)
            v.node.found([Endpoint(v4: 0x2D66_0002, port: 6881)], source: "dht")
            XCTAssertNotNil(v.node.probes[Endpoint(v4: 0x2D66_0002, port: 6881)], "and there's room for others")
            var greeted = 0
            for i in 0..<100 where v.node.mayGreet(Endpoint(v4: 0x2D66_0003, port: UInt16(2000 + i))) { greeted += 1 }
            XCTAssertLessThanOrEqual(greeted, 40)
            XCTAssert(v.node.mayGreet(Endpoint(v4: 0x2D66_0004, port: 6881)))
        }
    }

    func testSummariesOverTheLimitAreDropped() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        sim.queue.sync {
            for (kind, most) in [(Wire.LinkKind.summary, 8), (.ids, 60)] {
                var admitted = 0
                for _ in 0..<300 where v.node.admitLinkPacket(from: m.key, kind: kind, now: sim.clock.t) { admitted += 1 }
                XCTAssertLessThanOrEqual(admitted, most)
            }
            XCTAssertNil(v.node.defences.scores[m.key])
        }
    }

    func testAPresenceBiggerThanAnyRealOneIsDropped() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        m.node.setLocal(channel: 1, position: 20, presence: Data(count: 2000))
        sim.run(2)
        XCTAssertEqual(v.peer(m)?.presence, Data("M".utf8))
        XCTAssert(v.isLinked(to: m))
        m.node.setLocal(channel: 1, position: 20, presence: Data(count: 200))
        sim.run(2)
        XCTAssertEqual(v.peer(m)?.presence?.count, 200)
    }

    // MARK: Relay seats

    func testAnIdleSeatGoesToAPeerThatAsks() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 32_000 }
        var holders: [SimNet.SimNode] = []
        for i in 0..<5 { holders.append(try sim.add("h\(i)", seeds: [relay])) }
        sim.run(until: { holders.allSatisfy { $0.isLinked(to: relay) } }, limit: 10, "linked")
        sim.run(1)
        func ask(_ n: SimNet.SimNode) { sim.queue.sync { _ = n.node.sendLink(.relayRequest, Data(), to: relay.key) } }
        func held() -> Set<Data> { sim.queue.sync { Set(relay.node.seats.keys) } }
        for h in holders.prefix(4) { ask(h) }
        sim.run(1)
        XCTAssertEqual(held(), Set(holders.prefix(4).map(\.key)))
        ask(holders[4])
        sim.run(1)
        XCTAssertFalse(held().contains(holders[4].key), "nobody's seat is taken in its first minute")
        for _ in 0..<2 {
            sim.run(35)
            for h in holders.prefix(4) { ask(h) }
            // One of them is riding: its seat carries.
            sim.queue.sync { _ = relay.node.seats[holders[0].key]?.admit(bytes: 100, important: true, now: sim.clock.t) }
            sim.run(0.5)
        }
        ask(holders[4])
        sim.run(1)
        XCTAssert(held().contains(holders[4].key), "renewing a seat that carries nothing doesn't keep it from someone who asks")
        XCTAssert(held().contains(holders[0].key), "one in use is kept")
        XCTAssertEqual(held().count, 4)
        let loser = try XCTUnwrap(holders.prefix(4).first { !held().contains($0.key) })
        XCTAssertEqual(sim.queue.sync { loser.node.leases[relay.key]?.isRefused(sim.clock.t) }, true, "and whoever lost it is told")
    }

    func testOneAddressHoldingMostSeatsGivesWayToAnother() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 16 * 8000 }
        let n = relay.node, now = sim.clock.t, crowd: UInt32 = 0x2D40_0001
        sim.queue.sync {
            XCTAssertEqual(n.seatCount, 16)
            // Sixteen at one address, all in use. Riders from elsewhere get half of them, one at a time.
            for i in 0..<16 { n.seats[addLink(n, site: crowd, port: UInt16(1000 + i), now: now)] = RelaySeat(allowance: 8000, now: now) }
            for i in 0..<20 { n.receiveRelayRequest(from: addLink(n, site: 0x2D41_0000 + UInt32(i), port: 6881, now: now)) }
            XCTAssertEqual(n.seats.count, 16)
            XCTAssertEqual(n.seats.keys.filter { n.peers[$0]?.endpoint?.v4 == crowd }.count, 8, "an address is never brought below half")
            // One more at the crowd's address asks, and nobody loses a seat for it.
            let before = Set(n.seats.keys)
            n.receiveRelayRequest(from: addLink(n, site: crowd, port: 5000, now: now))
            XCTAssertEqual(Set(n.seats.keys), before)
        }
    }

    // MARK: Upload

    func testAnswersToOneLinkAreBounded() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let ids: [Data] = sim.queue.sync {
            (0..<40).map { i in
                let raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data(repeating: UInt8(i), count: 900)), identity: v.node.identity, time: UInt64(sim.clock.t * 1000) + UInt64(i))
                let id = GossipStore.id(of: raw)
                _ = v.node.store.insert(id: id, raw: raw, channel: 1, everywhere: false, durable: true, time: UInt64(sim.clock.t * 1000), now: sim.clock.t, writer: v.key)
                return id
            }
        }
        // The same message named forty times is sent once.
        let got = Box<[Data]>([])
        m.transport.setHandler { data, _ in if let f = Wire.frame(data), [.gossip, .peers].contains(f.kind) { got.with { $0.append(data) } } }
        sim.queue.sync { _ = m.node.sendLink(.want, GossipStore.encode(wanted: Array(repeating: ids[0], count: 40)), to: v.key) }
        sim.run(0.5)
        XCTAssertEqual(got.get.count, 1)
        // A flood of wants gets what the link's budget allows, not forty kilobytes each.
        got.with { $0 = [] }
        for _ in 0..<100 {
            sim.queue.sync { _ = m.node.sendLink(.want, GossipStore.encode(wanted: ids), to: v.key) }
            sim.run(0.05)
        }
        let bytes = got.get.reduce(0) { $0 + $1.count }
        XCTAssertGreaterThan(bytes, 100_000)
        XCTAssertLessThan(bytes, 340_000, "128 KB at once and 32 KB a second, where 4 MB was asked for")
    }

    func testPeerListsAreAnsweredNowAndThen() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let third = try sim.add("T", seeds: [v])
        // (Elsewhere, and quiet: V has no reason of its own to send M a list.)
        sim.run(until: { v.isLinked(to: third) }, limit: 5, "linked")
        sim.run(5)
        let before = sim.queue.sync { v.node.peers[m.key]!.counter }
        sim.queue.sync { for _ in 0..<100 { v.node.answerGetPeers(m.key) } }
        XCTAssertLessThanOrEqual(sim.queue.sync { v.node.peers[m.key]!.counter } - before, 3)
    }

    // MARK: Other riders' good name

    /// A frame of gossip holding an item by `writer`, passed on by `from`.
    private func pass(_ raws: [Data], from: SimNet.SimNode, to: SimNet.SimNode, _ sim: SimNet) {
        sim.queue.sync {
            for raw in raws {
                var frame = Data([0])
                frame.append(raw)
                from.node.sendLink(.gossip, frame, to: to.key)
            }
        }
        sim.run(0.5)
    }

    func testForgedItemsArentHeldAgainstWhoeverTheyName() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let rider = try sim.add("Rider", seeds: [v])
        rider.node.setLocal(channel: 1, position: 20, presence: Data("Rider".utf8))
        sim.run(until: { v.isLinked(to: rider) }, limit: 5, "linked")
        let now = UInt64(sim.clock.t * 1000)
        let forged = (0..<40).map { i -> Data in
            var raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data("x\(i)".utf8)), identity: rider.node.identity, time: now)
            raw[raw.count - 1] ^= 1
            return raw
        }
        sim.queue.sync { while v.node.defences.writers.take(rider.key, now: sim.clock.t) {} }
        pass(forged, from: m, to: v, sim)
        XCTAssertEqual(v.node.snapshot().defence.writersMuted, 0)
        XCTAssert(v.isLinked(to: rider), "the rider named on them is left alone")
        XCTAssertFalse(v.isLinked(to: m), "and whoever sent them is cut off")
    }

    func testOldItemsPlayedBackDontUseUpTheWritersAllowance() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let rule: @Sendable (UInt8) -> TopicRule = { $0 == 1 ? TopicRule(scope: [.durable]) { _, age in age < 1260 } : TopicRule(scope: []) }
        let v = try sim.add("V") { $0.topicRule = rule }, m = try sim.add("M", seeds: [v]) { $0.topicRule = rule }
        let rider = try sim.add("Rider", seeds: [v]) { $0.topicRule = rule }
        for n in [v, m, rider] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: rider) }, limit: 5, "linked")
        func item(_ topic: UInt8, _ i: Int, secondsAgo: Double) -> Data {
            MeshNode.sign(GossipItem(topic: topic, channel: 1, body: Data("\(topic) \(i)".utf8)), identity: rider.node.identity, time: UInt64((sim.clock.t - secondsAgo) * 1000))
        }
        // Yesterday's crossings (too old to count at all) and laps (kept and handed on for good).
        for batch in 0..<3 {
            pass((0..<50).map { item(1, batch * 100 + $0, secondsAgo: 86_400) } + (0..<50).map { item(2, batch * 100 + $0, secondsAgo: 86_400) }, from: m, to: v, sim)
        }
        XCTAssertFalse(v.bodies.contains { $0.hasPrefix("1 ") }, "what's too old isn't delivered")
        XCTAssertLessThanOrEqual(v.bodies.filter { $0.hasPrefix("2 ") }.count, 102, "old laps have an allowance of their own")
        // The rider's race goes on.
        for i in 0..<30 { rider.node.publish(topic: 1, body: Data("live \(i)".utf8), scope: [.durable]) }
        sim.run(1)
        XCTAssertEqual(v.bodies.filter { $0.hasPrefix("live") }.count, 30)
        XCTAssertEqual(v.node.snapshot().defence.writersMuted, 0)
        XCTAssert(v.isLinked(to: rider))
    }

    // MARK: Greetings in someone's name

    func testUnsignedGreetingsInARidersNameDontShutThemOut() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        let id = Identity.generate(bits: 8)
        let elsewhere = sim.net.makeTransport()
        var h = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce), exchange: LinkExchange().publicKey,
                          linkSalt: 7, channel: 1, position: 0, relays: false, addresses: [])
        h.withheld = true
        for i in 0..<50 {
            var hello = Wire.seal(.hello, payload: h.encoded() + Data(count: 600), identity: id, time: UInt64(i + 1))
            hello[hello.count - 1] ^= 1
            // (From many addresses, so that no address's limit stops them first.)
            let from = Endpoint(v4: 0x2D60_0000 + UInt32(i), port: 6881)
            sim.queue.sync { sim.net.forge(hello, from: from, to: v.transport.endpoint, now: sim.clock.t) }
        }
        _ = elsewhere
        sim.run(0.5)
        let b = try sim.add("B", seeds: [v], identity: id)
        sim.run(until: { v.isLinked(to: b) && b.isLinked(to: v) }, limit: 2, "the real rider links at once")
    }

    func testARecordedGreetingPlayedBackChangesNothing() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let recorded = sim.queue.sync { m.node.makeHello(padded: true, full: true) }
        sim.run(1)
        m.node.updateCard(NodeCard(role: .peer, network: SimNet.network, app: "test/1", pow: m.node.identity.nonce, profile: Data("Renamed".utf8)))
        sim.run(until: { v.peer(m)?.card?.profile == Data("Renamed".utf8) }, limit: 5, "renamed")
        m.node.setLocal(channel: 3, position: 0, presence: nil)
        sim.queue.sync {
            // A restart's new secret is waiting to be proved.
            let x = LinkExchange()
            v.node.peers[m.key]!.pending = (LinkSecret(mine: x, theirExchange: LinkExchange().publicKey, myID: v.key, theirID: m.key)!, Data(count: 32), 9, x.publicKey)
            v.node.peers[m.key]!.pendingAt = sim.clock.t
        }
        for i in 0..<20 {
            let from = Endpoint(v4: 0x2D61_0000 + UInt32(i), port: 6881)
            sim.queue.sync { sim.net.forge(recorded, from: from, to: v.transport.endpoint, now: sim.clock.t) }
            sim.run(0.2)
        }
        XCTAssertEqual(v.peer(m)?.card?.profile, Data("Renamed".utf8), "the old name doesn't come back")
        XCTAssertEqual(sim.queue.sync { v.node.peers[m.key]?.pending?.link }, 9, "nor is the new secret pushed out")
        XCTAssert(v.isLinked(to: m))
        // The recordings used up only the allowance for old greetings: the rider can still greet.
        XCTAssert(sim.queue.sync { v.node.defences.greetFromKey.peek(m.key, now: sim.clock.t) })
    }

    // MARK: Cost

    func testKnowingThousandsOfPeersCostsLittleEachTick() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V", configure: { $0.maxLinks = 100 })
        v.node.setLocal(channel: 1, position: 0, presence: Data(count: 40))
        sim.queue.sync {
            let now = sim.clock.t
            for i in 0..<4096 {
                var p = MeshNode.Peer(key: randomKey(), source: "test", firstSeen: now)
                p.channel = 2
                p.candidates = [Endpoint(v4: 0x2D70_0000 + UInt32(i), port: 6881)]
                v.node.peers[p.key] = p
            }
            for i in 0..<40 { _ = addLink(v.node, site: 0x2D71_0000 + UInt32(i), port: 6881, now: now) }
        }
        sim.queue.sync { v.node.work = (0, 0) }
        let start = Date()
        for _ in 0..<200 {
            sim.clock.t += 0.05
            sim.queue.sync { v.node.tick() }
        }
        print("200 ticks with 4,096 known peers and 40 links: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        // Every peer four times a second, and the links every tick: not every peer every tick (827,200).
        let looked = sim.queue.sync { v.node.work.peers }
        XCTAssertGreaterThan(looked, 40 * 200)
        XCTAssertLessThan(looked, 4136 * 45 + 40 * 200)
    }

    /// The limit on relayed links holds all the time, not only just after the farthest have been let go: riders past it
    /// aren't linked and dropped over and over.
    func testTheRelayedLimitHoldsAtEveryMoment() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 64_000 }
        let phone = try sim.add("phone", v4: .symmetric, seeds: [relay]) { $0.maxRelayedLinks = 6 }
        phone.node.setLocal(channel: 1, position: 500, presence: Data("phone".utf8))
        // (With a second place to see its own address from, the phone learns that its network is strict and takes a seat.)
        let direct = try sim.add("direct", v4: .open, seeds: [relay])
        direct.node.setLocal(channel: 1, position: 505, presence: Data("direct".utf8))
        var others: [SimNet.SimNode] = []
        for i in 0..<12 {
            let r = try sim.add("r\(i)", v4: .restricted, seeds: [relay])
            r.node.setLocal(channel: 1, position: 510 + Float(i) * 15, presence: Data("r\(i)".utf8))
            others.append(r)
        }
        sim.run(30)
        let nearest = Set(others.prefix(6).map(\.name))
        var wrong = 0
        for _ in 0..<240 {
            sim.run(0.25)
            let relayed = others.filter { phone.peer($0)?.linked == true && phone.peer($0)?.viaRelay == true }
            if Set(relayed.map(\.name)) != nearest { wrong += 1 }
        }
        XCTAssertEqual(wrong, 0, "always the nearest six, and no others")
        // One that comes nearer takes the place of the farthest.
        others[11].node.setLocal(channel: 1, position: 502, presence: Data("r11".utf8))
        sim.run(until: { phone.isLinked(to: others[11]) && !phone.isLinked(to: others[5]) }, limit: 60, "the nearer one is linked")
    }
}
