import Foundation
import XCTest
@_spi(Simulation) @testable import BikarNet

/// Each test is something a stranger or a misbehaving peer might try to make a node do, and can't.
final class HardeningTests: XCTestCase {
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

    /// Records every packet a node receives, and hands it on to the node as usual.
    private func tap(_ n: SimNet.SimNode) -> Box<[Data]> {
        let got = Box<[Data]>([])
        let node = n.node
        n.transport.setHandler { [got] data, ep in
            got.with { $0.append(data) }
            if Wire.isCookie(data) { node.receiveCookie(data, from: ep) } else { node.dispatch(data, from: ep, relayedBy: nil) }
        }
        return got
    }

    private func linkedPair(_ sim: SimNet, jitter: Bool = true) throws -> (SimNet.SimNode, SimNet.SimNode) {
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) && m.isLinked(to: v) }, limit: 5, "linked")
        return (v, m)
    }

    private func randomKey() -> Data {
        var key = Data(count: 32)
        for i in 0..<32 { key[i] = UInt8.random(in: 0...255) }
        return key
    }

    // MARK: The simulation's switch

    /// Skipping signatures (`bikar scale`) and real sockets never go together, whichever a process asks for first.
    func testAProcessWithASocketCantSkipItsChecksNorTheOtherWayRound() throws {
        var app = NetSimulation.Choice()
        XCTAssert(app.openSocket() && app.openSocket())
        XCTAssertFalse(app.simulate())
        XCTAssert(app.openSocket())
        var scale = NetSimulation.Choice()
        XCTAssert(scale.simulate())
        XCTAssertFalse(scale.openSocket())
        // And the real thing, in this process: a socket, then the switch.
        let queue = DispatchQueue(label: "socket")
        let socket = try UDPSocket(queue: queue)
        defer { socket.close() }
        XCTAssertFalse(NetSimulation.skipCrypto())
        XCTAssertFalse(NetSimulation.skipsCrypto)
    }

    // MARK: Cookies

    func testACookieForgedFromSomeoneElsesAddressGetsThemNothing() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // V greets a host (as it would a seed). The host sees the time on the greeting; so could anyone on the path.
        let seed = Listener(sim)
        let v = try sim.add("V") { $0.seeds = [seed.endpoint] }
        sim.run(1.5)
        let hello = try XCTUnwrap(seed.got.get.first { Wire.isSigned($0) })
        let time = hello.readBE(UInt64.self, at: 36)
        // A cookie "answering" that greeting, forged from a victim's address, many times.
        let victim = Listener(sim)
        for _ in 0..<20 {
            sim.queue.sync { sim.net.forge(Wire.cookie(Data(count: 16), echo: time), from: victim.endpoint, to: v.transport.endpoint, now: sim.clock.t) }
            sim.run(1.2)
        }
        XCTAssertEqual(victim.got.get.count, 0, "an address V never greeted gets nothing back")
        // The host V did greet gets its answer, once for each greeting.
        let before = seed.got.get.count
        for _ in 0..<3 {
            sim.queue.sync { sim.net.forge(Wire.cookie(Data(count: 16), echo: time), from: seed.endpoint, to: v.transport.endpoint, now: sim.clock.t) }
            sim.run(1.2)
        }
        let answers = seed.got.get.dropFirst(before).filter { Wire.isSigned($0) && Wire.peek($0).flatMap { Handshake($0.payload) }?.cookie != nil }
        XCTAssertEqual(answers.count, 1, "one answer per greeting, however often the cookie comes")
    }

    // MARK: Gossip

    func testAnItemTravelsNoMoreHopsThanTheNetworkGivesIt() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let o = try sim.add("O", seeds: [v])
        o.node.setLocal(channel: 1, position: 20, presence: Data("O".utf8))
        sim.run(until: { v.isLinked(to: o) }, limit: 5, "linked")
        let atO = tap(o)
        sim.queue.sync {
            let raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data("far".utf8)), identity: m.node.identity, time: UInt64(sim.clock.t * 1000))
            var frame = Data([200])
            frame.append(raw)
            m.node.sendLink(.gossip, frame, to: v.key)
        }
        sim.run(1)
        let hops = atO.get.compactMap(Wire.frame).filter { $0.kind == .gossip }.compactMap(\.payload.first)
        XCTAssertFalse(hops.isEmpty, "O hears it")
        XCTAssertLessThanOrEqual(hops.max() ?? 0, MeshNode.floodHops - 1, "passed on with the hops a new item has, not the 200 it claimed")
    }

    func testAnOversizedItemIsDroppedAndTheLinkIsntBlamed() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        sim.queue.sync {
            let raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data(repeating: 0x41, count: 5000)), identity: m.node.identity,
                                    time: UInt64(sim.clock.t * 1000))
            var frame = Data([3])
            frame.append(raw)
            m.node.sendLink(.gossip, frame, to: v.key)
        }
        sim.run(1)
        XCTAssert(v.items.get.isEmpty, "a 5 KB body is more than the topic allows")
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 0)
        XCTAssert(v.isLinked(to: m))
        // The node won't send one either.
        m.node.publish(topic: 1, body: Data(repeating: 0x42, count: 5000))
        m.node.publish(topic: 1, body: Data("small".utf8))
        sim.run(1)
        XCTAssertEqual(v.bodies, ["small"])
    }

    func testAnItemIsKeptAndSpreadOnlyAsFarAsItsTopicAllows() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // Topic 1 is passed on once on its own channel; topic 2 may be kept.
        let rule: @Sendable (UInt8) -> TopicRule = { $0 == 2 ? TopicRule(scope: [.durable]) : TopicRule(scope: []) }
        let v = try sim.add("V") { $0.topicRule = rule }
        let m = try sim.add("M", seeds: [v]) { $0.topicRule = rule }
        let elsewhere = try sim.add("E", seeds: [v]) { $0.topicRule = rule }
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        elsewhere.node.setLocal(channel: 2, position: 0, presence: Data("E".utf8))
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: elsewhere) }, limit: 5, "linked")
        sim.queue.sync {
            for (topic, body) in [(UInt8(1), "claims everything"), (2, "may be kept")] {
                let raw = MeshNode.sign(GossipItem(topic: topic, scope: [.durable, .everywhere], channel: 1, body: Data(body.utf8)),
                                        identity: m.node.identity, time: UInt64(sim.clock.t * 1000))
                var frame = Data([0])
                frame.append(raw)
                m.node.sendLink(.gossip, frame, to: v.key)
            }
        }
        sim.run(1)
        XCTAssertEqual(Set(v.bodies), ["claims everything", "may be kept"], "both are delivered")
        XCTAssertEqual(v.node.snapshot().itemsHeld, 1, "but only the topic that may be kept is kept")
        XCTAssertFalse(elsewhere.bodies.contains("claims everything"), "and neither goes to another channel")
    }

    func testALinkPassingOnDuplicatesIsntCutOff() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        sim.queue.sync {
            let raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data("again".utf8)), identity: m.node.identity, time: UInt64(sim.clock.t * 1000))
            var frame = Data([0])
            frame.append(raw)
            for _ in 0..<2000 { m.node.sendLink(.gossip, frame, to: v.key) }
        }
        sim.run(1)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 0, "repeats cost a hash each and are dropped, not held against the link")
        XCTAssert(v.isLinked(to: m))
        XCTAssertEqual(v.bodies, ["again"])
    }

    // MARK: Peer exchange

    func testOnePeerCantFillANodeWithNames() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let before = sim.queue.sync { v.node.peers.count }
        sim.queue.sync {
            for _ in 0..<100 {
                let list = (0..<24).map { i in
                    PeerEntry(key: randomKey(), channel: 1, position: Float(i), endpoints: [Endpoint(v4: 0x2D7F_0000 | UInt32.random(in: 0...0xFFFF), port: 6881)])
                }
                m.node.sendLink(.peers, PeerEntry.encode(list).data, to: v.key)
            }
        }
        sim.run(0.5)
        let learned = sim.queue.sync { v.node.peers.count } - before
        XCTAssertLessThanOrEqual(learned, v.node.learnedCap.each, "2,400 names offered, \(learned) kept")
        XCTAssertGreaterThan(learned, 100)
    }

    func testPrivateAndLoopbackAddressesFromTheInternetAreIgnored() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (v, m) = try linkedPair(sim)
        let key = randomKey()
        let lan = Endpoint("192.168.1.1:80")!, loop = Endpoint("127.0.0.1:22")!, real = Endpoint(v4: 0x2D7E_0001, port: 6881)
        sim.queue.sync {
            m.node.sendLink(.peers, PeerEntry.encode([PeerEntry(key: key, channel: 1, position: 5, endpoints: [lan, loop, real])]).data, to: v.key)
        }
        sim.run(0.5)
        let candidates = sim.queue.sync { v.node.peers[key]?.candidates }
        XCTAssertEqual(candidates, [real], "only the address the internet can use")
    }

    func testNothingIsSignedForAGreetingThatsHeldBack() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        let key = randomKey()
        sim.queue.sync {
            var p = MeshNode.Peer(key: key, source: "test", firstSeen: sim.clock.t)
            p.candidates = [Endpoint(v4: 0x2D7D_0001, port: 6881)]
            v.node.peers[key] = p
            // Spend the greetings that address may have, then ask for many more.
            for _ in 0..<200 { v.node.sendHello(toPeer: key) }
        }
        let logged = sim.queue.sync { v.node.hellos.count }
        XCTAssertLessThanOrEqual(logged, 5, "only the greetings actually sent were made")
        sim.run(0.3)
        XCTAssertGreaterThan(v.node.snapshot().defence.greetingsHeld, 100)
    }

    func testDecidingWhoToRelayIsntQuadratic() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        sim.queue.sync {
            for i in 0..<6000 {
                var p = MeshNode.Peer(key: randomKey(), source: "test", firstSeen: sim.clock.t)
                p.wanted = true
                p.via = [v.key]
                p.attempts = 3
                p.channel = 1
                p.position = Float(i % 500)
                v.node.peers[p.key] = p
            }
        }
        // Counted rather than timed, so that a busy machine can't fail it.
        let work = sim.queue.sync {
            v.node.work = (0, 0)
            v.node.maintain(sim.clock.t + 10)
            return v.node.work
        }
        XCTAssertEqual(work.peers, 6000, "each is looked at once")
        XCTAssertEqual(work.relayedScans, 1, "and the links we relay are worked out once for all 6,000, not once for each")
    }

    // MARK: Observers

    func testObserversHaveACapOfTheirOwnAndDontSetTheClock() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // V sends nothing of its own, so it pings its links, and so times their clocks.
        let v = try sim.add("V")
        var watchers: [SimNet.SimNode] = []
        for i in 0..<8 { watchers.append(try sim.add("W\(i)", role: .observer, seeds: [v], clockAhead: 300)) }
        let b = try sim.add("B", seeds: [v], clockAhead: 20)
        sim.run(25)
        let linkedObservers = watchers.filter { v.isLinked(to: $0) }.count
        XCTAssertEqual(linkedObservers, 4, "four monitors, not eight")
        XCTAssert(v.isLinked(to: b))
        XCTAssertEqual(v.node.snapshot().clockOffset, 10, accuracy: 0.5, "only the rider's clock counts, not the monitors' 300 s")
    }

    func testACardBiggerThanAnyRealOneIsRefused() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        let big = try sim.add("Big" + String(repeating: "x", count: 2000), seeds: [v])
        let small = try sim.add("Small", seeds: [v])
        sim.run(until: { v.peer(small)?.card?.profile == Data("Small".utf8) }, limit: 5, "an ordinary card arrives")
        sim.run(2)
        XCTAssertLessThanOrEqual(v.peer(big)?.card?.profile.count ?? 0, Handshake.maxProfile, "a 2 KB card isn't taken")
    }

    // MARK: The DHT

    func testDHTAnswersCountOnlyFromTheNodeAskedWithLongRandomIDs() throws {
        var sent: [(Data, Endpoint)] = []
        let dht = MainlineDHT(family: .v4, clock: { 0 }, send: { sent.append(($0, $1)) })
        let router = Endpoint(v4: 0x2D10_0001, port: 6881)
        dht.bootstrap(routers: [router], cached: [])
        let query = try XCTUnwrap(sent.first.flatMap { Bencode.decode($0.0) })
        let tid = try XCTUnwrap(query["t"]?.data)
        XCTAssertGreaterThanOrEqual(tid.count, 4)
        func reply(from ep: Endpoint) {
            let r = Bencode.encode(.dict(["t": .bytes(tid), "y": BValue("r"), "r": .dict(["id": .bytes(Data(repeating: 7, count: 20))])]))
            _ = dht.handle(r, from: ep)
        }
        reply(from: Endpoint(v4: 0x2D99_0001, port: 6881))
        XCTAssertEqual(dht.stats.responses, 0, "an answer from somewhere else is ignored")
        reply(from: router)
        XCTAssertEqual(dht.stats.responses, 1)
    }

    // MARK: Relay seats

    func testAStrangerCantSpendSomeoneElsesSeat() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 16_000 }
        let phone = try sim.add("phone", seeds: [relay]), stranger = try sim.add("stranger", seeds: [relay])
        sim.run(until: { relay.isLinked(to: phone) && relay.isLinked(to: stranger) }, limit: 10, "linked")
        sim.queue.sync { phone.node.sendLink(.relayRequest, Data(), to: relay.key) }
        sim.run(1)
        XCTAssertNotNil(sim.queue.sync { relay.node.seats[phone.key] }, "the phone has a seat")
        // The stranger sends the phone a stream of packets through the relay, without a seat of its own.
        let secret = try XCTUnwrap(LinkSecret(mine: LinkExchange(), theirExchange: LinkExchange().publicKey, myID: stranger.key, theirID: phone.key))
        sim.queue.sync {
            for i in 0..<100 {
                let inner = Wire.seal(.presence, payload: Data(count: 60), link: 9, counter: UInt32(i), secret: secret)
                stranger.node.sendLink(.relay, phone.key + inner, to: relay.key)
            }
        }
        sim.run(1)
        XCTAssertEqual(sim.queue.sync { relay.node.seats[phone.key]?.carried }, 0, "nothing the phone never asked for rides on its seat")
    }

    func testASeatCountsPacketsAsWellAsBytes() {
        var seat = RelaySeat(allowance: 1000, now: 0)
        var carried = 0
        for _ in 0..<1000 where seat.admit(bytes: 1, important: true, now: 0) { carried += 1 }
        XCTAssertLessThanOrEqual(carried, Int(2000 / RelaySeat.bytesPerPacket), "a thousand one-byte packets don't ride for a thousand bytes")
    }

    func testARelayCarryingAFloodIsntBlamedForIt() throws {
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let (v, r) = try linkedPair(sim)
        let source = randomKey()
        sim.queue.sync {
            for i in 0..<3000 { r.node.sendLink(.relayed, source + Data(repeating: UInt8(i & 0xFF), count: 40), to: v.key) }
        }
        sim.run(1)
        XCTAssertEqual(v.node.snapshot().defence.peersBanned, 0, "what a relay carries counts against who sent it")
        XCTAssert(v.isLinked(to: r))
    }

    // MARK: A fresh key for each link session

    func testAPeerThatForgotUsCantBeFooledByARecording() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (a, b) = try linkedPair(sim)
        // What someone listening between them could record: B's greeting, and one of B's link packets to A.
        let (hello, packet): (Data, Data) = sim.queue.sync {
            let p = b.node.peers[a.key]!
            var w = ByteWriter()
            w.u8(1); w.float(10); w.bytes(Data("recorded".utf8))
            return (b.node.makeHello(padded: true, exchange: p.exchange), Wire.seal(.presence, payload: w.data, link: p.theirLink, counter: p.counter &+ 1000, secret: p.secret!))
        }
        // B goes, and A lets the link go (and so begins a new session the next time).
        sim.remove(b)
        sim.run(5)
        XCTAssertFalse(a.isLinked(to: b))
        // The recording, played back to A.
        let attacker = Listener(sim)
        attacker.transport.send(hello, to: a.transport.endpoint)
        sim.run(0.5)
        attacker.transport.send(packet, to: a.transport.endpoint)
        sim.run(0.5)
        XCTAssertFalse(a.isLinked(to: b), "a new session has a new secret, which the recording doesn't match")
        XCTAssertNotEqual(a.peer(b)?.presence, Data("recorded".utf8))
    }

    func testARecordedWelcomeDoesntMoveAPeer() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let (a, b) = try linkedPair(sim)
        // Quiet: B sends nothing that would move the link back by itself.
        b.node.setLocal(channel: 0, position: 0, presence: nil)
        sim.run(1)
        let atA = tap(a)
        sim.queue.sync { a.node.sendHello(toPeer: b.key) }
        sim.run(0.5)
        let welcome = try XCTUnwrap(atA.get.first { Wire.peek($0)?.kind == .welcome })
        let attacker = Listener(sim)
        attacker.transport.send(welcome, to: a.transport.endpoint)
        sim.run(0.5)
        XCTAssertEqual(a.peer(b)?.endpoint, b.transport.endpoint, "a WELCOME counts only from where the greeting went, once")
    }

    // MARK: The card only once a link is proved

    func testGreetingsToUnprovedAddressesCarryNoCard() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let host = Listener(sim)
        let v = try sim.add("Valerie") { $0.seeds = [host.endpoint] }
        sim.run(1.5)
        let hello = try XCTUnwrap(host.got.get.compactMap(Wire.peek).first { $0.kind == .hello })
        let h = try XCTUnwrap(Handshake(hello.payload))
        XCTAssert(h.card.profile.isEmpty, "no card for an address that hasn't proved itself")
        XCTAssert(h.withheld)
        // Nor in the answer to a greeting from one.
        let id = Identity.generate(bits: 8)
        var g = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce), exchange: LinkExchange().publicKey,
                          linkSalt: 7, channel: 1, position: 0, relays: false, addresses: [])
        g.withheld = false
        var payload = g.encoded()
        payload.append(Data(count: 600))
        sim.queue.sync { sim.net.forge(Wire.seal(.hello, payload: payload, identity: id, time: 5), from: host.endpoint, to: v.transport.endpoint, now: sim.clock.t) }
        sim.run(0.5)
        let welcome = try XCTUnwrap(host.got.get.compactMap(Wire.peek).first { $0.kind == .welcome })
        XCTAssertEqual(Handshake(welcome.payload)?.card.profile, Data())
    }

    func testCardsArriveOnceLinkedWithEitherVersion() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let new = try sim.add("New")
        let old = try sim.add("Old", seeds: [new])
        sim.queue.sync { old.node.actAsVersion09 = true }
        let old2 = try sim.add("Old2")
        sim.queue.sync { old2.node.actAsVersion09 = true }
        let new2 = try sim.add("New2", seeds: [old2, new])
        for n in [new, old, old2, new2] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { [old, old2, new2].allSatisfy { new.isLinked(to: $0) } && new2.isLinked(to: old2) }, limit: 10, "linked")
        sim.run(3)
        for (a, b) in [(new, old), (old, new), (old2, new2), (new2, old2), (new, new2), (new2, new)] {
            XCTAssertEqual(a.peer(b)?.card?.profile, Data(b.name.utf8), "\(a.name) has \(b.name)'s card")
        }
        // A new session after a goodbye: still linked, still carded.
        sim.queue.sync {
            new.node.sendLink(.bye, Data(), to: old.key)
            new.node.unlink(old.key, wanted: true)
        }
        sim.run(until: { new.isLinked(to: old) && old.isLinked(to: new) }, limit: 15, "linked again")
        sim.run(3)
        XCTAssertEqual(old.peer(new)?.card?.profile, Data("New".utf8))
        XCTAssertEqual(new.peer(old)?.card?.profile, Data("Old".utf8))
        XCTAssert((old.peer(new)?.presenceAge ?? 99) < 1.5 && (new.peer(old)?.presenceAge ?? 99) < 1.5)
    }
}
