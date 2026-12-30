import Foundation
import XCTest
@testable import BikarNet

/// Junk, and almost-right packets, at everything that reads from the network. Swift stops the program on an
/// out-of-range read or an overflow, so a decoder that trusts a length or a count would crash these tests; a
/// crash in the field would let anyone stop every app they can send a packet to.
final class FuzzTests: XCTestCase {
    private var rng = SplitMix64(seed: 0xB1CA)

    private func randomData(_ n: Int) -> Data {
        var d = Data(count: n)
        for i in 0..<n { d[i] = UInt8(truncatingIfNeeded: rng.next()) }
        return d
    }

    private func pick(_ n: Int) -> Int { n <= 0 ? 0 : Int(rng.next() % UInt64(n)) }

    /// A valid sample, changed: bytes flipped, cut short, extended, or with a stretch replaced.
    private func mutate(_ d: Data) -> Data {
        var out = d
        switch pick(5) {
        case 0:
            for _ in 0...pick(4) where !out.isEmpty { out[out.startIndex + pick(out.count)] ^= UInt8(1 << pick(8)) }
        case 1:
            out = out.prefix(pick(out.count + 1))
        case 2:
            out.append(randomData(pick(64)))
        case 3:
            guard !out.isEmpty else { break }
            let at = pick(out.count), n = min(out.count - at, 1 + pick(8))
            out.replaceSubrange(out.startIndex + at ..< out.startIndex + at + n, with: randomData(n))
        default:
            // Lengths and counts are what decoders trust: set a byte to an extreme.
            if !out.isEmpty { out[out.startIndex + pick(out.count)] = [0, 0xFF, 0x7F, 0x80][pick(4)] }
        }
        return out
    }

    /// Valid samples of every kind of payload, to mutate.
    private func samples() -> [Data] {
        let id = Identity.generate(bits: 4)
        let ep4 = Endpoint(v4: 0x2D01_0203, port: 6881), ep6 = Endpoint("[2001:db8::1]:6881")!
        let h = Handshake(card: NodeCard(role: .peer, network: "n", app: "a", pow: id.nonce, profile: Data("{\"name\":\"x\"}".utf8)),
                          exchange: LinkExchange().publicKey, linkSalt: 9, channel: 3, position: 12.5, relays: true,
                          addresses: [ep4, ep6], echo: 77, seen: ep4)
        var withCookie = h
        withCookie.cookie = Data(repeating: 0xC0, count: 16)
        let entries = PeerEntry.encode([PeerEntry(key: id.publicKey, channel: 3, position: 1, endpoints: [ep4, ep6])]).data
        let item = GossipItem(topic: 5, scope: [.durable, .everywhere], channel: 2, to: id.publicKey, body: Data("result".utf8))
        let secret = LinkSecret(mine: LinkExchange(), theirExchange: LinkExchange().publicKey, myID: id.publicKey, theirID: Data(count: 32))!
        var presence = ByteWriter()
        presence.u8(3)
        presence.float(100)
        presence.bytes(Data(count: 39))
        var grant = ByteWriter()
        grant.u32(8000)
        grant.u16(90)
        return [
            h.encoded(), withCookie.encoded(),
            Wire.seal(.hello, payload: h.encoded(), identity: id, time: 5),
            Wire.seal(.item, payload: item.encoded(), identity: id, time: 5),
            Wire.seal(.presence, payload: presence.data, link: 1, counter: 2, secret: secret),
            Wire.cookie(Data(count: 16), echo: 5),
            entries, item.encoded(), presence.data, grant.data,
            GossipStore.encode(summary: [.init(bucket: 1, count: 2, checksum: 3)], channel: 1),
            GossipStore.encode(GossipStore.IDRange(bucket: 1, from: GossipStore.firstID, upTo: GossipStore.lastID, ids: [Data(count: 8)]), channel: 1),
            GossipStore.encode(wanted: [Data(count: 8), Data(repeating: 1, count: 8)]),
            ArchiveWire.offer([.init(slot: ArchiveSlot(hi: 1, lo: 2), version: 3), .init(slot: .zero, version: 9)]),
            ArchiveWire.want([ArchiveSlot(hi: 7, lo: 7), .zero]),
            ArchiveWire.records([Wire.seal(.item, payload: item.encoded(), identity: id, time: 5), Data(repeating: 3, count: 40)]).data,
            ArchiveWire.ack([Data(count: 8), Data(repeating: 2, count: 8)]),
            ArchiveWire.digests(.ask(level: 2, node: 200)),
            ArchiveWire.digests(.answer(level: 1, node: 3, digests: (0..<16).map { .init(count: UInt32($0), sum: UInt64($0)) })),
            ArchiveWire.entries(.ask(leaf: 4000, cursor: ArchiveSlot(hi: 5, lo: 5))),
            ArchiveWire.entries(.answer(leaf: 9, cursor: .zero, more: true, entries: [.init(slot: ArchiveSlot(hi: 9 << 52, lo: 1), version: 2)])),
            ArchiveWire.busy(answering: .ledgerWant, seconds: 30),
            Data(repeating: 0xAB, count: 33) + Data([2]),
            Bencode.encode(.dict(["t": .bytes(Data([1, 2])), "y": BValue("r"),
                                  "r": .dict(["id": .bytes(Data(count: 20)), "nodes": .bytes(Data(count: 52)), "token": .bytes(Data(count: 4)),
                                              "values": .list([.bytes(ep4.compact), .bytes(Data(count: 3))])]),
                                  "ip": .bytes(ep4.compact)])),
            Bencode.encode(.dict(["t": .bytes(Data([1])), "y": BValue("q"), "q": BValue("ping"), "a": .dict(["id": .bytes(Data(count: 20))])])),
        ]
    }

    /// Each decoder, on its own.
    private func decodeEverything(_ d: Data) {
        _ = Wire.open(d)
        _ = Wire.peek(d)
        _ = Wire.frame(d)
        _ = Wire.readCookie(d)
        _ = Handshake(d)
        _ = PeerEntry.decode(d)
        _ = GossipItem(d)
        _ = GossipStore.decodeSummary(d)
        _ = GossipStore.decodeRange(d)
        _ = GossipStore.decodeWanted(d)
        _ = ArchiveWire.readOffer(d)
        _ = ArchiveWire.readWant(d)
        _ = ArchiveWire.readRecords(d)
        _ = ArchiveWire.readAck(d)
        _ = ArchiveWire.readDigests(d)
        _ = ArchiveWire.readEntries(d)
        _ = ArchiveWire.readBusy(d)
        _ = ArchiveSlot(d)
        _ = Bencode.decode(d)
        _ = MainlineDHT.parseNodes(d, family: .v4)
        _ = MainlineDHT.parseNodes(d, family: .v6)
        _ = Endpoint(compact: d)
        var r = ByteReader(d)
        _ = Endpoint(from: &r)
        _ = Identity(exported: d)
    }

    func testEveryDecoderSurvivesJunk() {
        let all = samples()
        for s in all {
            for _ in 0..<3000 { decodeEverything(mutate(s)) }
        }
        let magics: [[UInt8]] = [[0xB1, 0x4B], [0xB1, 0x4C], [0xB1, 0x43], [UInt8(ascii: "d")], []]
        for _ in 0..<20_000 {
            var d = Data(magics[pick(magics.count)])
            if pick(2) == 0 { d.append(Wire.version) }
            d.append(randomData(pick(1300)))
            decodeEverything(d)
        }
        // Nesting deep enough to overflow a careless recursive reader.
        decodeEverything(Data(repeating: UInt8(ascii: "l"), count: 100_000))
        decodeEverything(Data("d1:t".utf8) + Data(repeating: UInt8(ascii: "d"), count: 100_000))
        decodeEverything(Data("99999999999999999999:x".utf8))
        decodeEverything(Data("i99999999999999999999999e".utf8))
    }

    func testANodeSurvivesJunkFromStrangers() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V"), other = try sim.add("O", seeds: [v])
        v.node.setLocal(channel: 1, position: 0, presence: Data("V".utf8))
        other.node.setLocal(channel: 1, position: 10, presence: Data("O".utf8))
        sim.run(until: { v.isLinked(to: other) }, limit: 5, "linked")
        let all = samples()
        for round in 0..<20 {
            sim.queue.sync {
                for _ in 0..<200 {
                    let junk = pick(2) == 0 ? mutate(all[pick(all.count)]) : randomData(pick(1300))
                    let from = pick(4) == 0 ? other.transport.endpoint : Endpoint(v4: 0x2D00_0000 | UInt32(round * 1000 + pick(1000)), port: 7000)
                    sim.net.forge(junk, from: from, to: v.transport.endpoint, now: sim.clock.t)
                }
            }
            sim.run(0.2)
        }
        sim.run(2)
        XCTAssert(v.isLinked(to: other), "the real link carries on")
    }

    func testANodeSurvivesJunkFromALinkedPeer() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V"), m = try sim.add("M", seeds: [v]), o = try sim.add("O", seeds: [v])
        for (i, n) in [v, m, o].enumerated() { n.node.setLocal(channel: 1, position: Float(i * 10), presence: Data(n.name.utf8)) }
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: o) }, limit: 5, "linked")
        let all = samples()
        // Every kind of link packet, with payloads a linked peer could send: straight into the handlers, past the
        // rate limits (those would cut M off long before this finished).
        let kinds = (1...30).compactMap { Wire.LinkKind(rawValue: UInt8($0)) }.filter { $0 != .bye }
        XCTAssertEqual(kinds.count, 24)
        for kind in kinds {
            sim.queue.sync {
                for i in 0..<400 {
                    var junk = pick(2) == 0 ? mutate(all[pick(all.count)]) : randomData(pick(1300))
                    // Relay packets name a peer first: sometimes a real one, so the junk goes further in.
                    if [.relay, .relayed, .relayFailed, .introduce].contains(kind), pick(2) == 0 {
                        junk = (pick(2) == 0 ? o.key : v.key) + junk
                    }
                    v.node.handleLink(kind, payload: junk, counter: UInt32(i), from: m.key, endpoint: m.transport.endpoint,
                                      relayedBy: pick(5) == 0 ? o.key : nil)
                }
            }
            sim.run(0.2)
        }
        sim.run(2)
        XCTAssert(v.isLinked(to: o), "an honest neighbour is unaffected")
    }

    /// The ledger's messages, junk and almost right, at an archive server and at a device, from a linked peer that
    /// speaks them (so they get past the guard and into the handlers).
    func testTheLedgerSurvivesJunkFromALinkedPeer() throws {
        let sim = SimNet()
        defer { sim.stop() }
        func ledger(_ server: Bool) -> (inout MeshConfig) -> Void {
            { $0.archive = ArchiveTests.policy(); $0.archives = server }
        }
        let v = try sim.add("V", role: .relay, configure: ledger(true))
        let w = try sim.add("W", role: .relay, seeds: [v], configure: ledger(true))
        let m = try sim.add("M", seeds: [v, w], configure: ledger(false))
        let o = try sim.add("O", seeds: [v, w], configure: ledger(false))
        sim.run(until: { v.isLinked(to: m) && v.isLinked(to: o) && w.isLinked(to: m) && v.isLinked(to: w) }, limit: 10, "linked")
        _ = m.node.record(GossipItem(topic: 9, channel: 0, body: Data("course|1".utf8)))
        let all = samples()
        let kinds = (19...25).compactMap { Wire.LinkKind(rawValue: UInt8($0)) }
        for kind in kinds {
            sim.queue.sync {
                for i in 0..<400 {
                    let junk = pick(2) == 0 ? mutate(all[pick(all.count)]) : randomData(pick(1300))
                    // Into the server from a device and from another server, and into a device from a server.
                    v.node.handleLink(kind, payload: junk, counter: UInt32(i), from: [m.key, w.key][pick(2)], endpoint: m.transport.endpoint, relayedBy: nil)
                    m.node.handleLink(kind, payload: junk, counter: UInt32(i), from: v.key, endpoint: v.transport.endpoint, relayedBy: nil)
                }
            }
            sim.run(0.2)
        }
        sim.run(3)
        XCTAssert(v.isLinked(to: o), "an honest neighbour is unaffected")
    }

    func testTheDHTClientSurvivesJunkReplies() {
        var sent: [(Data, Endpoint)] = []
        var t = 0.0
        let dht = MainlineDHT(family: .v4, clock: { t }, send: { sent.append(($0, $1)) })
        let routers = (0..<8).map { Endpoint(v4: 0x2D10_0000 + UInt32($0), port: 6881) }
        dht.bootstrap(routers: routers, cached: [])
        for round in 0..<400 {
            // Answer every query it sent with something shaped like a reply, with junk inside.
            let queries = sent
            sent = []
            for (q, ep) in queries {
                guard let msg = Bencode.decode(q), let tid = msg["t"]?.data else { continue }
                var r: [String: BValue] = ["id": .bytes(randomData(pick(3) == 0 ? pick(40) : 20))]
                if pick(2) == 0 { r["nodes"] = .bytes(pick(2) == 0 ? randomData(26 * pick(8)) : randomData(pick(300))) }
                if pick(2) == 0 { r["values"] = .list((0..<pick(10)).map { _ in .bytes(randomData(pick(3) == 0 ? pick(30) : 6)) }) }
                if pick(2) == 0 { r["token"] = .bytes(randomData(pick(40))) }
                var reply: [String: BValue] = ["t": .bytes(tid), "y": BValue(["r", "e", "q", "x"][pick(4)]), "r": .dict(r)]
                if pick(2) == 0 { reply["ip"] = .bytes(randomData(pick(3) == 0 ? pick(20) : 6)) }
                var data = Bencode.encode(.dict(reply))
                if pick(4) == 0 { data = mutate(data) }
                _ = dht.handle(data, from: pick(4) == 0 ? Endpoint(v4: UInt32(pick(1 << 30)), port: 1) : ep)
            }
            for _ in 0..<5 { _ = dht.handle(Data("d".utf8) + randomData(pick(400)), from: routers[0]) }
            if round % 20 == 0 { dht.lookup(randomData(20), announce: pick(2) == 0) }
            t += 0.5
            dht.tick()
        }
        XCTAssertGreaterThan(dht.stats.responses, 0)
    }
}
