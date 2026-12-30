import Foundation
import XCTest
@testable import BikarNet

/// What strangers and misbehaving peers can't do: use up a node's processor or memory with greetings, use it to
/// flood someone else, or fill the network with messages (`MeshNode+Guard`).
final class DefenceTests: XCTestCase {
    /// A HELLO from `id`, as an attacker would build it: `padded` like an honest node's, or as small as possible.
    private func hello(_ id: Identity, time: UInt64, padded: Bool = true, profile: Data = Data()) -> Data {
        let h = Handshake(card: NodeCard(role: .peer, network: SimNet.network, app: "x", pow: id.nonce, profile: profile),
                          exchange: LinkExchange().publicKey, linkSalt: 7, channel: 1, position: 0, relays: false, addresses: [])
        var payload = h.encoded()
        if padded { payload.append(Data(count: Wire.maxPacket - Wire.signedHeader - Wire.signatureSize - payload.count)) }
        return Wire.seal(.hello, payload: payload, identity: id, time: time)
    }

    /// A host that isn't a node: it records what arrives.
    private final class Listener: @unchecked Sendable {
        let transport: MemoryTransport
        let got = Box<[Data]>([])
        init(_ sim: SimNet) {
            transport = sim.net.makeTransport()
            let clock = sim.clock
            transport.now = { clock.t }
            transport.setHandler { [got] data, _ in got.with { $0.append(data) } }
        }
    }

    private func stats(_ n: SimNet.SimNode) -> DefenceStats { n.node.snapshot().defence }

    // MARK: Greetings

    func testAFloodOfForgedGreetingsCostsLittleAndARealRiderStillGetsIn() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V")
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        let ids = (0..<50).map { _ in Identity.generate(bits: 8) }
        var rng = SplitMix64(seed: 7)
        var sent = 0
        // 500 greetings a second, each from a different forged address.
        func flood(_ seconds: Int) {
            for _ in 0..<seconds * 20 {
                sim.queue.sync {
                    for i in 0..<25 {
                        let from = Endpoint(v4: 0x2D00_0000 | UInt32(truncatingIfNeeded: rng.next() & 0xFF_FFFF),
                                            port: 1024 + UInt16(truncatingIfNeeded: rng.next() % 60_000))
                        let packet = hello(ids[Int(rng.next() % 50)], time: UInt64(sim.clock.t * 1000) + UInt64(i))
                        sim.net.forge(packet, from: from, to: v.transport.endpoint, now: sim.clock.t)
                        sent += 1
                    }
                }
                sim.run(0.05)
            }
        }
        flood(1)
        let r = try sim.add("R", seeds: [v])
        r.node.setLocal(channel: 1, position: 20, presence: Data("R".utf8))
        flood(4)
        XCTAssert(v.isLinked(to: r) && r.isLinked(to: v), "a real rider gets in during the flood (with a cookie)")
        let s = stats(v)
        XCTAssertLessThanOrEqual(s.greetingsAnswered, 40 + 20 * 5 + 5, "key exchanges for strangers are budgeted: \(s)")
        XCTAssertGreaterThan(s.cookiesSent, 200, "the rest were asked to prove their address: \(s)")
        XCTAssertEqual(sent, 2500)
        // A minute on, the strangers that never linked are forgotten.
        sim.run(70)
        let held = sim.queue.sync { v.node.peers.count }
        XCTAssertLessThanOrEqual(held, 3, "peers known only from a greeting don't pile up")
        XCTAssert(v.isLinked(to: r))
    }

    func testNoReplyToAnUnprovedAddressIsBiggerThanTheGreeting() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V", configure: { _ in })
        sim.run(0.5)
        let victim = Listener(sim)
        // As small a greeting as can be built, forged from the victim's address.
        let id = Identity.generate(bits: 8)
        let small = hello(id, time: 1, padded: false)
        for i in 0..<20 {
            sim.queue.sync { sim.net.forge(hello(id, time: UInt64(100 + i), padded: false), from: victim.transport.endpoint, to: v.transport.endpoint, now: sim.clock.t) }
        }
        sim.run(1)
        let replies = victim.got.get
        XCTAssertFalse(replies.isEmpty)
        XCTAssertLessThanOrEqual(replies.count, 6, "one address gets only so many answers")
        for r in replies {
            XCTAssert(Wire.isCookie(r), "a greeting smaller than our WELCOME gets a cookie")
            XCTAssertLessThan(r.count, small.count)
        }
        // A full-size greeting gets a WELCOME, still no bigger.
        let other = Listener(sim)
        let padded = hello(Identity.generate(bits: 8), time: 500)
        sim.queue.sync { sim.net.forge(padded, from: other.transport.endpoint, to: v.transport.endpoint, now: sim.clock.t) }
        sim.run(1)
        let welcome = try XCTUnwrap(other.got.get.first)
        XCTAssert(Wire.isSigned(welcome))
        XCTAssertLessThanOrEqual(welcome.count, padded.count)
    }

    func testAPeerWhoseWelcomeIsBiggerAsksForACookieAndTheyStillLink() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // V's profile is much bigger than R's, so R's greeting is smaller than V's WELCOME would be. (Since greetings
        // to unproved addresses withhold the card, that's only so for a peer of version 0.9.0, which sends its card
        // in every greeting: V is one.)
        let v = try sim.add("V" + String(repeating: "v", count: 600))
        sim.queue.sync { v.node.actAsVersion09 = true }
        let r = try sim.add("R", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        r.node.setLocal(channel: 1, position: 10, presence: Data("R".utf8))
        sim.run(until: { v.isLinked(to: r) && r.isLinked(to: v) }, limit: 5, "linked after one more round trip")
        XCTAssertGreaterThan(stats(v).cookiesSent, 0)
    }

    func testIntroductionsCantMakeANodeFloodSomeoneElse() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) }, limit: 5, "linked")
        let victim = Listener(sim)
        // M tells V, 200 times, that someone new wants to link, and gives the victim's address.
        sim.queue.sync {
            for _ in 0..<200 {
                var key = Data(count: 32)
                for i in 0..<32 { key[i] = UInt8.random(in: 0...255) }
                let e = PeerEntry(key: key, channel: 1, position: 5, endpoints: [victim.transport.endpoint])
                m.node.sendLink(.introduced, PeerEntry.encode([e]).data, to: v.key)
            }
        }
        sim.run(3)
        XCTAssertLessThanOrEqual(victim.got.get.count, 5 + 3 + 1, "one address is greeted only so often, whoever asks")
        XCTAssertGreaterThan(stats(v).greetingsHeld, 0)
    }

    // MARK: Messages

    func testOneWriterCantFloodTheNetworkWithMessages() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A"), b = try sim.add("B", seeds: [a]), c = try sim.add("C", seeds: [b]), s = try sim.add("S", seeds: [b])
        for (i, n) in [a, b, c, s].enumerated() { n.node.setLocal(channel: 1, position: Float(i * 10), presence: Data(n.name.utf8)) }
        sim.run(until: { [a, c, s].allSatisfy { b.isLinked(to: $0) } && c.isLinked(to: a) }, limit: 10, "linked")
        for i in 0..<500 { s.node.publish(topic: 1, body: Data("spam \(i)".utf8), scope: [.durable]) }
        sim.run(3)
        let fromS = c.items.get.filter { $0.from == s.key }.count
        XCTAssertLessThanOrEqual(fromS, 42, "every node allows a writer only so much")
        XCTAssertGreaterThan(fromS, 0)
        XCTAssertGreaterThanOrEqual(stats(b).writersMuted, 1, "a writer that keeps on is muted")
        XCTAssertFalse(b.isLinked(to: s), "and, being linked, cut off")
        // Everyone else carries on.
        a.node.publish(topic: 1, body: Data("honest".utf8), scope: [.durable])
        sim.run(2)
        XCTAssert(c.bodies.contains("honest"))
    }

    func testAForgedMessageGetsTheLinkThatSentItCutOff() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) }, limit: 5, "linked")
        sim.queue.sync {
            for i in 0..<2 {
                var raw = MeshNode.sign(GossipItem(topic: 1, channel: 1, body: Data("x\(i)".utf8)), identity: m.node.identity, time: UInt64(sim.clock.t * 1000))
                raw[Wire.signedHeader + 3] ^= 1   // the body changed after signing
                var frame = Data([3])
                frame.append(raw)
                m.node.sendLink(.gossip, frame, to: v.key)
            }
        }
        sim.run(1)
        XCTAssertEqual(stats(v).peersBanned, 1)
        XCTAssertFalse(v.isLinked(to: m))
        sim.run(15)
        XCTAssertFalse(v.isLinked(to: m), "and it can't greet its way back in for a while")
        XCTAssert(v.items.get.isEmpty)
    }

    func testALinkedPeerFloodingPacketsIsCutOff() throws {
        // No jitter: packets sent together arrive in order (otherwise most are refused as replays before the rate
        // limit sees them, which is also fine, but isn't what this tests).
        let sim = SimNet(jitter: 0)
        defer { sim.stop() }
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        m.node.setLocal(channel: 1, position: 10, presence: Data("M".utf8))
        sim.run(until: { v.isLinked(to: m) }, limit: 5, "linked")
        sim.queue.sync { for _ in 0..<3000 { m.node.sendPing(v.key) } }
        sim.run(1)
        XCTAssertEqual(stats(v).peersBanned, 1)
        XCTAssertFalse(v.isLinked(to: m))
    }

    func testHonestRidersAreNeverHeldBack() throws {
        let sim = SimNet()
        defer { sim.stop() }
        var nodes: [SimNet.SimNode] = []
        for i in 0..<8 {
            let n = try sim.add("N\(i)", seeds: nodes.suffix(2))
            n.node.setLocal(channel: 1, position: Float(i * 15), presence: Data("N\(i)".utf8))
            nodes.append(n)
        }
        sim.run(until: { nodes.allSatisfy { n in n.node.snapshot().linked >= 6 } }, limit: 15, "a group")
        // Half a minute of a busy race: a kept message every 2 s and a passing one every second, from everyone.
        for t in 0..<30 {
            for (i, n) in nodes.enumerated() {
                n.node.publish(topic: 2, body: Data("pass \(i) \(t)".utf8))
                if t % 2 == 0 { n.node.publish(topic: 1, body: Data("kept \(i) \(t)".utf8), scope: [.durable]) }
            }
            if t == 20 {
                let late = try sim.add("Late", seeds: [nodes[0]])
                late.node.setLocal(channel: 1, position: 50, presence: Data("Late".utf8))
                nodes.append(late)
            }
            sim.run(1)
        }
        sim.run(8)
        for n in nodes {
            let s = stats(n)
            XCTAssertEqual(s.peersBanned, 0, n.name)
            XCTAssertEqual(s.writersMuted, 0, n.name)
            XCTAssertEqual(s.itemsRefused, 0, n.name)
        }
        let late = nodes.last!
        let kept = Set(late.bodies.filter { $0.hasPrefix("kept") })
        XCTAssertEqual(kept.count, 8 * 15, "the late joiner caught up on every kept message")
    }
}
