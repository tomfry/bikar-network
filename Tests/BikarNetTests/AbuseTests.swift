import Foundation
import XCTest
@testable import BikarNet

/// What a node can't be used for, or worn out by, when somebody tries: each is a whole attack, played out in the
/// simulated network and measured.
final class AbuseTests: XCTestCase {
    /// A greeting from a node that's anywhere, saying it's also at `addresses`.
    private func hello(_ id: Identity, time: UInt64, addresses: [Endpoint]) -> Data {
        var h = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce, profile: Data()),
                          exchange: LinkExchange().publicKey, linkSalt: 7, channel: 1, position: 0, relays: false, addresses: addresses)
        h.withheld = true
        return Wire.seal(.hello, payload: h.encoded() + Data(count: 128), identity: id, time: time)
    }

    /// A host that isn't a node: it records what arrives.
    private func bystander(_ sim: SimNet) -> (at: Endpoint, got: Box<[Data]>) {
        let t = sim.net.makeTransport(), clock = sim.clock, got = Box<[Data]>([])
        t.now = { clock.t }
        t.setHandler { d, _ in got.with { $0.append(d) } }
        bystanders.append(t)
        return (t.endpoint, got)
    }
    private var bystanders: [MemoryTransport] = []

    private func randomKey() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

    // MARK: Sending traffic at others

    func testAStrangersGreetingSendsNothingToTheAddressesItNames() throws {
        for role in [NodeRole.relay, .peer] {
            let sim = SimNet()
            defer { sim.stop() }
            let v = try sim.add("V", role: role)
            if role == .peer { v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8)) }
            sim.run(1)
            let named = (0..<4).map { _ in bystander(sim) }, source = bystander(sim)
            let greeting = hello(Identity.generate(bits: 8), time: UInt64(sim.clock.t * 1000), addresses: named.map(\.at))
            sim.queue.sync { sim.net.forge(greeting, from: source.at, to: v.transport.endpoint, now: sim.clock.t) }
            sim.run(90)
            XCTAssertEqual(named.map { $0.got.get.count }, [0, 0, 0, 0], "\(role)")
            XCTAssertEqual(source.got.get.count, 1, "one answer, to where it came from (\(role))")
            XCTAssertLessThanOrEqual(source.got.get.reduce(0) { $0 + $1.count }, greeting.count)
        }
    }

    func testMadeUpPeerListsGetOnlyATrickleOfGreetings() throws {
        for role in [NodeRole.relay, .peer] {
            let sim = SimNet()
            defer { sim.stop() }
            let v = try sim.add("V", role: role), m = try sim.add("M", seeds: [v])
            if role == .peer { v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8)) }
            m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
            sim.run(until: { v.isLinked(to: m) }, limit: 5, "linked")
            // What V sends anyone but M goes to addresses M made up.
            func toOthers() -> Int { v.transport.sentBytes - m.transport.receivedBytes }
            let before = toOthers()
            for round in 0..<40 {
                sim.queue.sync {
                    let list = (0..<18).map { i in
                        PeerEntry(key: randomKey(), channel: 1, position: 5, endpoints: (0..<3).map { Endpoint(v4: 0x5000_0000 + UInt32((round * 18 + i) * 3 + $0) << 8, port: 6881) })
                    }
                    m.node.sendLink(.peers, PeerEntry.encode(list).data, to: v.key)
                }
                sim.run(0.05)
            }
            sim.run(60)
            let minute = toOthers() - before
            print("made-up peer lists: \(role) sent \(minute) bytes in a minute")
            XCTAssertLessThan(minute, 150_000, "\(role)")
            sim.run(120)
            XCTAssertLessThan(toOthers() - before - minute, 120 * 1200, "and under 10 kbit/s from then on (\(role))")
            XCTAssert(v.isLinked(to: m))
        }
    }

    // MARK: A relay's seats

    func testARelayCarriesOnlyBikarsPackets() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 128 * 1024 }
        let a = try sim.add("A", seeds: [relay]), b = try sim.add("B", seeds: [relay])
        a.node.setLocal(channel: 1, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 2, position: 0, presence: Data("B".utf8))
        sim.run(until: { relay.isLinked(to: a) && relay.isLinked(to: b) }, limit: 5, "linked")
        sim.queue.sync { a.node.askForSeat(relay.key, now: sim.clock.t) }
        sim.run(1)
        func carried(_ inner: Data) -> Int {
            let before = sim.queue.sync { relay.node.counters.relayed }
            for _ in 0..<10 {
                sim.queue.sync { a.node.sendLink(.relay, b.key + inner, to: relay.key) }
                sim.run(0.2)
            }
            return sim.queue.sync { relay.node.counters.relayed } - before
        }
        let secret = try XCTUnwrap(LinkSecret(mine: LinkExchange(), theirExchange: LinkExchange().publicKey, myID: a.key, theirID: b.key))
        let time = UInt64(sim.clock.t * 1000)
        XCTAssertEqual(carried(Data(repeating: 0x47, count: 700)), 0, "bytes of no kind")
        XCTAssertEqual(carried(hello(Identity.generate(bits: 8), time: time, addresses: [])), 0, "someone else's greeting")
        XCTAssertEqual(carried(MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data(count: 100)), identity: a.node.identity, time: time)), 0, "an item, which goes by link")
        XCTAssertGreaterThan(carried(Wire.seal(.presence, payload: Data(count: 60), link: 9, counter: 1, secret: secret)), 0)
        XCTAssertGreaterThan(carried(hello(a.node.identity, time: time, addresses: [])), 0)
    }

    // MARK: The ledger

    private func ledger(_ change: (inout ArchivePolicy) -> Void = { _ in }) -> ArchivePolicy {
        var p = ArchivePolicy(topics: [5]) { _, body, _ in body }
        p.budgets.offerWait = 1...2
        change(&p)
        return p
    }

    func testSayingItsAnArchiveServerGetsAPeerNoMoreOfTheLedger() throws {
        for named in [false, true] {
            let sim = SimNet()
            defer { sim.stop() }
            let id = Identity.generate(bits: 8)
            let s = try sim.add("S", role: .relay) {
                $0.archive = ledger { $0.limits.newPerSiteDay = 50; $0.limits.newPerServerDay = 2500 }
                $0.archives = true
                if named { $0.archivePeers = [id.publicKey] }
            }
            let m = try sim.add("M", seeds: [s], identity: id) { $0.archive = ledger(); $0.archives = true }
            sim.run(until: { s.isLinked(to: m) }, limit: 5, "linked")
            sim.queue.sync {
                _ = m.node.archiveImport((0..<300).map {
                    MeshNode.sign(GossipItem(topic: 5, channel: 0, body: Data("r\($0)".utf8)), identity: Identity(privateKey: .init(), nonce: 0), time: UInt64(sim.clock.t * 1000))
                })
            }
            sim.run(200)
            print("records from a self-styled archive server (named by the operator: \(named)): \(s.node.snapshot().archive.stored)")
            XCTAssertEqual(s.node.snapshot().archive.stored, named ? 300 : 50, "named by the operator: \(named)")
        }
    }

    func testOffersThatComeToNothingDontKeepRealRecordsOut() throws {
        for (attack, samePlace) in [(false, false), (true, false), (true, true)] {
            let sim = SimNet()
            defer { sim.stop() }
            let s = try sim.add("S", role: .relay) { $0.archive = ledger(); $0.archives = true; $0.maxLinks = 1000 }
            let bad = try (0..<64).map { i in try sim.add("M\(i)", seeds: [s]) { $0.archive = ledger() } }
            sim.run(5)
            if samePlace {
                let home = Endpoint(v4: 0x2D66_0001, port: 0)
                sim.queue.sync { for (i, b) in bad.enumerated() { s.node.peers[b.key]?.endpoint = Endpoint(high: home.high, low: home.low, port: UInt16(1000 + i)) } }
            }
            let honest = try sim.add("H", seeds: [s]) { $0.archive = ledger() }
            for i in 0..<100 { XCTAssertNotNil(honest.node.record(GossipItem(topic: 5, channel: 0, body: Data("r\(i)".utf8)))) }
            var rng = SplitMix64(seed: 1)
            var done: Int?
            for second in 1...150 where done == nil {
                if attack {
                    sim.queue.sync {
                        for b in bad { for _ in 0..<2 {
                            let list = (0..<40).map { _ in ArchiveStore.Entry(slot: ArchiveSlot(hi: rng.next(), lo: rng.next()), version: 5) }
                            b.node.sendLink(.ledgerOffer, ArchiveWire.offer(list), to: s.key)
                        } }
                    }
                }
                sim.run(1)
                if s.node.snapshot().archive.stored == 100 { done = second }
            }
            let a = s.node.snapshot().archive
            print("empty offers from 64 links: \(attack) (one place: \(samePlace)); an honest device's 100 records kept: \(a.stored), all by \(done.map(String.init) ?? "never") s")
            XCTAssertEqual(a.stored, 100, "attack \(attack), from one place \(samePlace)")
            XCTAssertEqual(s.node.snapshot().defence.peersBanned, 0)
        }
    }

    // MARK: Messages

    private func item(_ i: Int, by id: Identity, _ sim: SimNet, body: Int = 200) -> Data {
        MeshNode.sign(GossipItem(topic: 5, scope: [.durable], channel: 1, body: Data("item \(i)".utf8) + Data(count: body)), identity: id, time: UInt64(sim.clock.t * 1000) + UInt64(i % 1000))
    }

    func testANewWriterForEveryMessageGetsALinkNoFurther() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V"), w = try sim.add("W", seeds: [v]), m = try sim.add("M", seeds: [v])
        for (i, n) in [v, w].enumerated() { n.node.setLocal(channel: 1, position: Float(i * 10), presence: Data(n.name.utf8)) }
        m.node.setLocal(channel: 1, position: 3000, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: w) }, limit: 10, "linked")
        for second in 0..<30 {
            sim.queue.sync {
                for i in 0..<40 { m.node.sendLink(.gossip, Data([3]) + item(second * 40 + i, by: Identity(privateKey: .init(), nonce: 0), sim), to: v.key) }
            }
            // A rider they know goes on being heard.
            if second % 5 == 0 { w.node.publish(topic: 5, body: Data("W \(second)".utf8), scope: [.durable]) }
            sim.run(1)
        }
        print("1200 messages by 1200 made-up writers: V took \(v.items.get.count), W took \(w.items.get.count)")
        XCTAssertLessThan(v.items.get.count, 400)
        XCTAssertLessThan(w.items.get.count, 400)
        sim.run(5)
        XCTAssertEqual(v.items.get.filter { $0.from == w.key }.count, 6)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 0, "whoever passes on strangers' items isn't cut off for it")
    }

    func testALateJoinerStillCatchesUpOnAHundredsStrongRace() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay)
        sim.queue.sync {
            for i in 0..<300 {
                let raw = item(i, by: Identity(privateKey: .init(), nonce: 0), sim)
                guard let env = Wire.peek(raw) else { return XCTFail() }
                _ = relay.node.store.insert(id: GossipStore.id(of: raw), raw: raw, channel: 1, everywhere: false, durable: true, time: env.time, now: sim.clock.t, writer: env.sender, copyOf: nil)
            }
        }
        let late = try sim.add("late", seeds: [relay])
        late.node.setLocal(channel: 1, position: 50, presence: Data("late".utf8))
        let took = sim.run(until: { late.items.get.count == 300 }, limit: 120, "every message, though it has met none of their writers")
        print("a late joiner with one link had 300 messages by 300 writers in \(took) s")
    }

    // MARK: One customer's addresses

    func testOneIPv6NetworkIsOnePlaceHoweverManyAddressesItUses() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.maxLinks = 1000; $0.relayBudget = 16 * 8000 }
        let n = relay.node, now = sim.clock.t
        // Each at a /64 of its own, all in one /48.
        func theirs(_ i: Int) -> Endpoint { Endpoint(high: 0x2001_0DB8_0007_0000 | UInt64(i), low: 1, port: 6881) }
        func link(_ ep: Endpoint) -> Data {
            var p = MeshNode.Peer(key: randomKey(), source: "test", firstSeen: now)
            p.linked = true
            p.endpoint = ep
            p.endpointProved = true
            p.lastHeard = now
            n.peers[p.key] = p
            n.setLinked(p.key, true)
            return p.key
        }
        sim.queue.sync {
            let held = (0..<750).map { link(theirs($0)) }
            XCTAssertFalse(n.hasRoom(for: theirs(5000)), "three quarters full, a network with a quarter of the links gets no more")
            XCTAssert(n.hasRoom(for: Endpoint(high: 0x2001_0DB8_0008_0000, low: 1, port: 6881)), "and there's room for its neighbour")
            XCTAssert(n.hasRoom(for: Endpoint(v4: 0x2D43_0000, port: 1)))
            for k in held.prefix(16) { n.seats[k] = RelaySeat(allowance: 8000, now: now) }
            for i in 0..<20 { n.receiveRelayRequest(from: link(Endpoint(v4: 0x2D41_0000 + UInt32(i), port: 6881))) }
            XCTAssertEqual(n.seats.keys.filter { n.peers[$0]?.endpoint?.isV4 == true }.count, 8, "half the seats go to riders from elsewhere")
        }
    }
}
