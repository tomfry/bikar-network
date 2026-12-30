import Foundation
import XCTest
@testable import BikarNet

/// Where a link's packets go: only to an address the peer has shown it's at (protocol 2.8), so nobody, linked or not, can
/// point a node's traffic at someone else. Versions before that move a link at once: both kinds ride together.
final class AddressTests: XCTestCase {
    /// A host that isn't a node: it records what arrives, and can send anything from its own address.
    private final class Listener: @unchecked Sendable {
        let transport: MemoryTransport
        let got = Box<[Data]>([])
        init(_ sim: SimNet) {
            transport = sim.net.makeTransport()
            let clock = sim.clock
            transport.now = { clock.t }
            transport.setHandler { [got] data, _ in got.with { $0.append(data) } }
        }
        var endpoint: Endpoint { transport.endpoint }
    }

    private func linkedPair(_ sim: SimNet) throws -> (SimNet.SimNode, SimNet.SimNode) {
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) && m.isLinked(to: v) }, limit: 5, "linked")
        sim.run(1)
        return (v, m)
    }

    /// A genuine link packet of `from`'s to `to`, as `from` would seal it, for sending from an address that isn't its own.
    private func genuine(_ sim: SimNet, _ kind: Wire.LinkKind, _ payload: Data = Data(), from: SimNet.SimNode, to: SimNet.SimNode) -> Data {
        sim.queue.sync {
            from.node.peers[to.key]!.counter &+= 1
            let p = from.node.peers[to.key]!
            return Wire.seal(kind, payload: payload, link: p.theirLink, counter: p.counter, secret: p.secret!)
        }
    }

    // MARK: Pointing a link at someone else

    func testALinkedPeerCantPointItsLinkAtSomeoneElse() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (a, b) = try linkedPair(sim)
        for i in 0..<20 { a.node.publish(topic: 1, body: Data("item \(i)".utf8), scope: [.durable]) }
        sim.run(1)
        let victim = Listener(sim)
        let before = a.peer(b)?.endpoint
        let packet = genuine(sim, .getPeers, from: b, to: a)
        sim.queue.sync { sim.net.forge(packet, from: victim.endpoint, to: a.transport.endpoint, now: sim.clock.t) }
        sim.run(0.5)
        XCTAssertEqual(victim.got.get.count, 1, "one small packet asks the address to prove itself")
        XCTAssertLessThanOrEqual(victim.got.get.map(\.count).max() ?? 0, 31)
        XCTAssertEqual(a.peer(b)?.endpoint, before, "and the link stays where it was")
        // Ten seconds of every kind of request that has a bigger answer.
        var sent = 0
        for i in 0..<200 {
            let kinds: [(Wire.LinkKind, Data)] = [(.getPeers, Data()), (.summary, GossipStore.encode(summary: [], channel: 1)), (.ping, Data(count: 8))]
            let p = genuine(sim, kinds[i % 3].0, kinds[i % 3].1, from: b, to: a)
            sent += p.count
            sim.queue.sync { sim.net.forge(p, from: victim.endpoint, to: a.transport.endpoint, now: sim.clock.t) }
            sim.run(0.05)
        }
        let got = victim.got.get
        XCTAssert(got.allSatisfy { Wire.frame($0).map { $0.kind == .ping || $0.kind == .pong } ?? false }, "nothing but pings and their answers")
        XCTAssertLessThan(got.reduce(0) { $0 + $1.count }, sent / 2, "far less than was sent in its name")
        XCTAssertEqual(a.peer(b)?.endpoint, before)
        XCTAssert(a.isLinked(to: b) && (b.peer(a)?.presenceAge ?? 99) < 1, "the real link carries on")
    }

    func testANewLinksAddressIsProvedToo() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let a = try sim.add("A"), other = try sim.add("Other", seeds: [a])
        for n in [a, other] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { a.isLinked(to: other) }, limit: 5, "linked")
        for i in 0..<20 { a.node.publish(topic: 1, body: Data("item \(i)".utf8), scope: [.durable]) }
        sim.queue.sync {}  // (Published on the queue: done before the network's touched from here.)
        // An identity greets from its own address, and makes the link's first packet come from a victim's.
        let own = Listener(sim), victim = Listener(sim)
        let id = Identity.generate(bits: 8), x = LinkExchange()
        var hello = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce), exchange: x.publicKey,
                              linkSalt: 7, channel: 1, position: 0, relays: false, addresses: [])
        hello.withheld = true
        let greeting = Wire.seal(.hello, payload: hello.encoded() + Data(count: 600), identity: id, time: 5)
        sim.queue.sync { own.transport.send(greeting, to: a.transport.endpoint) }
        sim.run(0.5)
        let welcome = try XCTUnwrap(own.got.get.compactMap(Wire.peek).first { $0.kind == .welcome }.flatMap { Handshake($0.payload) })
        let secret = try XCTUnwrap(LinkSecret(mine: x, theirExchange: welcome.exchange, myID: id.publicKey, theirID: a.key))
        let link = Handshake.linkID(salt: welcome.linkSalt, receiver: a.key, sender: id.publicKey)
        for i in 1...200 {
            let p = Wire.seal(.summary, payload: GossipStore.encode(summary: [], channel: 1), link: link, counter: UInt32(i), secret: secret)
            sim.queue.sync { sim.net.forge(p, from: victim.endpoint, to: a.transport.endpoint, now: sim.clock.t) }
            sim.run(0.1)
        }
        XCTAssertFalse(victim.got.get.isEmpty)
        XCTAssert(victim.got.get.allSatisfy(Wire.isLink), "no greetings either")
        let kinds = Set(victim.got.get.compactMap { Wire.frame($0)?.kind })
        XCTAssert(kinds.isSubset(of: [.ping, .bye]), "no presence, card, peers or messages: \(kinds)")
        XCTAssertLessThan(victim.got.get.reduce(0) { $0 + $1.count }, 31 * 25)
        XCTAssertFalse(sim.queue.sync { a.node.linkedPeers.contains { $0.key == id.publicKey && $0.isReached } })
        sim.run(20)
        XCTAssertFalse(sim.queue.sync { a.node.linkedKeys.contains(id.publicKey) }, "a link nobody answers at is let go")
        XCTAssert(a.isLinked(to: other))
    }

    // MARK: Both kinds of version together

    /// Riders on 2.8 and on the versions before it, in both directions, on home routers and through a relay of either:
    /// they link, see each other and hear each other's messages; and keep the link when either changes network.
    func testBothVersionsLinkRideAndChangeNetworkTogether() throws {
        for oldRelay in [false, true] {
            // (Nothing lost: in every version a card lost on the way may not go again while the link lasts.)
            let sim = SimNet()
            defer { sim.stop() }
            func add(_ name: String, old: Bool, v4: MemorySwitch.NAT = .restricted, role: NodeRole = .peer, seeds: [SimNet.SimNode] = []) throws -> SimNet.SimNode {
                // (Seats for everyone: who gets one is RelayTests' business.)
                let n = try sim.add(name, v4: v4, role: role, seeds: seeds) { $0.relayBudget = role == .relay ? 128_000 : 0 }
                sim.queue.sync { n.node.movesUnproved = old }
                return n
            }
            let relay = try add("relay", old: oldRelay, v4: .open, role: .relay)
            // A second place to see their own address from, which is how the two on strict networks learn that they are.
            let relays = [relay, try add("witness", old: !oldRelay, v4: .open, role: .relay, seeds: [relay])]
            let new1 = try add("new1", old: false, seeds: relays), new2 = try add("new2", old: false, seeds: relays)
            let old1 = try add("old1", old: true, seeds: relays), old2 = try add("old2", old: true, seeds: relays)
            let newStrict = try add("newStrict", old: false, v4: .symmetric, seeds: relays), oldStrict = try add("oldStrict", old: true, v4: .symmetric, seeds: relays)
            let all = [new1, new2, old1, old2, newStrict, oldStrict]
            for (i, n) in all.enumerated() { n.node.setLocal(channel: 1, position: Float(i * 10), presence: Data(n.name.utf8)) }
            func everyoneSees(_ within: Double) -> Bool {
                all.allSatisfy { a in all.allSatisfy { b in a === b || (a.peer(b)?.presence == Data(b.name.utf8) && a.peer(b)!.presenceAge < within) } }
            }
            sim.run(until: { everyoneSees(3) }, limit: 90, "everyone sees everyone (old relay: \(oldRelay))")
            XCTAssertEqual(new1.peer(old1)?.viaRelay, false)
            // (A card can come some ten seconds after the first position update, in every version.)
            sim.run(until: { all.allSatisfy { a in all.allSatisfy { b in a === b || a.peer(b)?.card?.profile == Data(b.name.utf8) } } }, limit: 25,
                    "everyone has everyone's card (old relay: \(oldRelay))")
            for n in all { n.node.publish(topic: 1, body: Data("finish \(n.name)".utf8), scope: [.durable]) }
            sim.run(until: { all.allSatisfy { a in all.allSatisfy { b in a === b || a.bodies.contains("finish \(b.name)") } } }, limit: 20, "every message reaches everyone")
            // One of each leaves its Wi-Fi.
            for mover in [new1, old1] {
                sim.queue.sync { sim.net.move(mover.transport) }
                sim.run(until: { [new2, old2].allSatisfy { $0.peer(mover)?.endpoint == mover.transport.endpoint } && everyoneSees(3) }, limit: 45,
                        "\(mover.name) is seen again, at its new address (old relay: \(oldRelay))")
            }
            for n in all { XCTAssertEqual(n.node.snapshot().defence.peersBanned, 0) }
        }
    }

    func testIPv6IsStillPreferredAndIPv4TakesOver() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", v4: .open, v6: true, role: .relay)
        let a = try sim.add("A", v4: .restricted, v6: true, seeds: [relay]), b = try sim.add("B", v4: .restricted, v6: true, seeds: [relay])
        for n in [a, b] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { a.peer(b)?.endpoint?.isV4 == false && b.peer(a)?.endpoint?.isV4 == false }, limit: 60, "the link moves to IPv6")
        sim.run(30)
        XCTAssertEqual(a.peer(b)?.endpoint?.isV4, false)
        XCTAssertLessThan(a.peer(b)?.presenceAge ?? 99, 1)
    }

    // MARK: The bookkeeping

    func testAPingDoesntSpendTheNextPacketsCounter() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (a, b) = try linkedPair(sim)
        sim.queue.sync {
            // Nothing sent for ten seconds, nothing heard for thirteen: a ping and a repair are both due.
            a.node.peers[b.key]!.lastSent = sim.clock.t - 10
            a.node.peers[b.key]!.lastHeard = sim.clock.t - 13
            let before = a.node.peers[b.key]!.counter
            a.node.maintain(sim.clock.t)
            XCTAssertEqual(a.node.peers[b.key]!.counter, before + 1, "the ping's number is used, and stays used")
        }
    }

    func testALinksIDCantBeTakenByAnotherKey() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (a, b) = try linkedPair(sim)
        let c = try sim.add("C", seeds: [a])
        let slot = sim.queue.sync { () -> UInt32 in
            // As if C's key came to the same four bytes as B's.
            let id = a.node.linkID(from: c.key)
            a.node.linkIndex[id] = b.key
            return id
        }
        sim.run(5)
        XCTAssertFalse(a.isLinked(to: c))
        XCTAssertEqual(sim.queue.sync { a.node.linkIndex[slot] }, b.key, "it's still B's")
        XCTAssert(a.isLinked(to: b))
    }

    func testTheLinkedPeersAreKeptRight() throws {
        let sim = SimNet(loss: 0.05)
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay)
        var nodes = [relay]
        for i in 0..<12 {
            let n = try sim.add("n\(i)", v4: i % 4 == 0 ? .symmetric : .restricted, seeds: [relay])
            n.node.setLocal(channel: UInt8(1 + i % 2), position: Float(i * 20), presence: Data("n".utf8))
            nodes.append(n)
        }
        func check() {
            sim.queue.sync {
                for n in nodes { XCTAssertEqual(n.node.linkedKeys, Set(n.node.peers.values.filter(\.linked).map(\.key)), n.name) }
            }
        }
        for _ in 0..<10 { sim.run(3); check() }
        sim.remove(nodes.removeLast())
        sim.kill(nodes.removeLast())
        for _ in 0..<12 { sim.run(4); check() }
    }

    // MARK: Our own address

    func testAnAddressWeNoLongerHaveIsForgotten() {
        var seen = SeenAddresses()
        let x = Endpoint(v4: 0x2D00_0001, port: 6881), y = Endpoint(v4: 0x2D00_0002, port: 6881)
        for i in 0..<50 { seen.note(x, by: Data("r\(i)".utf8), now: Double(i)) }
        XCTAssertEqual(seen.counts, [x: 50])
        for i in 0..<3 { seen.note(y, by: Data("s\(i)".utf8), now: 1200 + Double(i)) }
        XCTAssertEqual(seen.counts, [y: 3], "twenty minutes on, only the new one")
        // Each reporter has one say, its latest.
        var again = SeenAddresses()
        for i in 0..<5 { again.note(x, by: Data("r\(i)".utf8), now: 0) }
        for i in 0..<5 { again.note(y, by: Data("r\(i)".utf8), now: 60) }
        XCTAssertEqual(again.counts, [y: 5])
        for i in 0..<1000 { again.note(y, by: Data("t\(i)".utf8), now: 61) }
        XCTAssertEqual(again.counts, [y: SeenAddresses.most], "bounded")
    }

    func testALongRunningNodeFollowsItsNewAddress() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A", v4: .restricted)
        let old = Endpoint(v4: 0x2D50_0001, port: 6881), new = Endpoint(v4: 0x2D50_0002, port: 6881)
        sim.queue.sync { for i in 0..<50 { a.node.noteSeen(old, by: Data("r\(i)".utf8)) } }
        sim.run(1)
        XCTAssertEqual(a.node.snapshot().publicEndpoint, old)
        sim.run(20 * 60)
        XCTAssertEqual(a.node.snapshot().publicEndpoint, old, "with no other word, the last one stands")
        sim.queue.sync { for i in 0..<3 { a.node.noteSeen(new, by: Data("s\(i)".utf8)) } }
        sim.run(1)
        XCTAssertEqual(a.node.snapshot().publicEndpoints, [new])
        XCTAssertEqual(a.health.nat, .easy)
    }

    func testALocalNetworkAddressIsntToldToTheInternet() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let host = Listener(sim)
        let a = try sim.add("A") { $0.seeds = [host.endpoint] }
        let lan = Endpoint("192.168.1.20:6881")!
        sim.queue.sync { a.node.localCache = (sim.clock.t + 1e6, [lan, a.transport.endpoint]) }
        sim.run(1.5)
        let hello = try XCTUnwrap(host.got.get.compactMap(Wire.peek).first { $0.kind == .hello }.flatMap { Handshake($0.payload) })
        XCTAssertFalse(hello.addresses.contains(lan))
        XCTAssert(hello.addresses.contains(a.transport.endpoint))
        sim.queue.sync {
            XCTAssert(a.node.ownAddresses(for: Endpoint("192.168.1.30:6881")!).contains(lan), "a device on the same network is told")
            XCTAssertFalse(a.node.ownAddresses(for: nil).contains(lan), "nor through a relay")
        }
    }

    func testAnAddressGreetedTooOftenDoesntHoldUpTheRest() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let busy = Listener(sim), fresh = Listener(sim)
        let a = try sim.add("A")
        sim.queue.sync {
            while a.node.defences.greetTo.take(busy.endpoint, now: sim.clock.t) {}
            a.node.probes[busy.endpoint] = MeshNode.Probe(attempts: 0, next: -1, source: "dht")
            a.node.probes[fresh.endpoint] = MeshNode.Probe(attempts: 0, next: 0, source: "dht")
            a.node.tryProbes(sim.clock.t)
            XCTAssertEqual(a.node.probes[fresh.endpoint]?.attempts, 1)
            XCTAssertEqual(a.node.probes[busy.endpoint]?.attempts, 0)
        }
    }
}
