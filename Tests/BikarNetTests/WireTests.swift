import XCTest
@testable import BikarNet

/// The pieces a packet is made of: addresses, envelopes, link codes, greetings and the lists peers swap.
final class WireTests: XCTestCase {
    // MARK: Addresses

    func testEndpointsReadAndWriteBothFamilies() throws {
        let v4 = try XCTUnwrap(Endpoint("203.0.113.7:6881"))
        XCTAssert(v4.isV4)
        XCTAssertEqual(v4.v4, 0xCB00_7107)
        XCTAssertEqual(v4.description, "203.0.113.7:6881")
        XCTAssertEqual(v4, Endpoint(v4: 0xCB00_7107, port: 6881))
        let v6 = try XCTUnwrap(Endpoint("[2001:db8::1:2]:443"))
        XCTAssertFalse(v6.isV4)
        XCTAssertNil(v6.v4)
        XCTAssertEqual(v6.description, "[2001:db8::1:2]:443")
        XCTAssertEqual(Endpoint(bytes: v6.bytes, port: 443), v6)
        // A mapped IPv4 address in IPv6 text is the IPv4 endpoint.
        XCTAssertEqual(Endpoint("[::ffff:203.0.113.7]:6881"), v4)
        for bad in ["", "1.2.3:80", "1.2.3.4", "1.2.3.4:99999", "[::1]", "[zz::1]:80", "256.1.1.1:80"] { XCTAssertNil(Endpoint(bad), bad) }
        for ep in [v4, v6] {
            var w = ByteWriter()
            ep.write(to: &w)
            var r = ByteReader(w.data)
            XCTAssertEqual(Endpoint(from: &r), ep)
            XCTAssert(r.isAtEnd)
            XCTAssertEqual(Endpoint(compact: ep.compact), ep)
            XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(ep)), ep)
        }
        XCTAssertEqual(v4.compact.count, 6)
        XCTAssertEqual(v6.compact.count, 18)
        XCTAssertNil(Endpoint(compact: Data(count: 7)))
    }

    func testAddressKinds() throws {
        func ep(_ s: String) throws -> Endpoint { try XCTUnwrap(Endpoint(s), s) }
        for s in ["10.1.2.3:1", "192.168.0.4:1", "172.20.1.1:1", "169.254.3.3:1", "100.64.0.9:1", "127.0.0.1:1", "[fe80::1]:1", "[fd12::5]:1", "[::1]:1"] {
            XCTAssert(try ep(s).isPrivate, s)
            XCTAssertFalse(try ep(s).isGlobal, s)
        }
        for s in ["8.8.8.8:53", "172.32.0.1:1", "100.128.0.1:1", "[2001:db8::1]:1", "[2a00:1450::200e]:443"] { XCTAssert(try ep(s).isGlobal, s) }
        for s in ["0.0.0.0:1", "224.0.0.251:5353", "255.255.255.255:1", "[::]:1", "[ff02::fb]:5353", "1.2.3.4:0"] { XCTAssertFalse(try ep(s).isUsable, s) }
        XCTAssert(try ep("127.0.0.1:9").isLoopback)
        XCTAssert(try ep("[::1]:9").isLoopback)
    }

    func testAnIPv6OnlyNetworksGatewayReachesIPv4() throws {
        let peer = try XCTUnwrap(Endpoint("198.51.100.20:6881"))
        let via = try XCTUnwrap(NAT64Prefix.wellKnown.synthesize(peer))
        XCTAssertEqual(via.description, "[64:ff9b::c633:6414]:6881")
        XCTAssertEqual(NAT64Prefix.wellKnown.extract(via), peer)
        XCTAssertNil(NAT64Prefix.wellKnown.extract(try XCTUnwrap(Endpoint("[2001:db8::c633:6414]:6881"))), "not the gateway's prefix")
        XCTAssertNil(NAT64Prefix.wellKnown.synthesize(via), "only IPv4 goes through")
        // A network with its own prefix gives it away in its answer for ipv4only.arpa (192.0.0.170).
        let answer = try XCTUnwrap(Endpoint("[2001:db8:64::c000:aa]:1"))
        let own = try XCTUnwrap(NAT64Prefix.from(answer: answer))
        XCTAssertEqual(own.synthesize(peer)?.description, "[2001:db8:64::c633:6414]:6881")
        XCTAssertNil(NAT64Prefix.from(answer: try XCTUnwrap(Endpoint("[2001:db8::1]:1"))))
        XCTAssertNil(NAT64Prefix.from(answer: peer))
    }

    // MARK: Packets

    func testSignedPacketsRejectTampering() throws {
        let id = Identity.generate(bits: 8)
        let packet = Wire.seal(.item, payload: Data("hello".utf8), identity: id, time: 1234)
        let env = try XCTUnwrap(Wire.open(packet))
        XCTAssertEqual(env.kind, .item)
        XCTAssertEqual(env.sender, id.publicKey)
        XCTAssertEqual(env.time, 1234)
        XCTAssertEqual(env.payload, Data("hello".utf8))
        for i in [3, 10, 40, 46, packet.count - 1] {
            var bad = packet
            bad[i] ^= 1
            XCTAssertNil(Wire.open(bad), "byte \(i)")
        }
        XCTAssertNil(Wire.open(packet.dropLast(1)))
        var old = packet
        old[2] = 1
        XCTAssertNil(Wire.open(old), "version 1 isn't spoken")
        XCTAssertFalse(Wire.isLink(packet))
    }

    private func secrets() throws -> (a: LinkSecret, b: LinkSecret, ida: Identity, idb: Identity) {
        let ida = Identity.generate(bits: 8), idb = Identity.generate(bits: 8)
        let xa = LinkExchange(), xb = LinkExchange()
        let a = try XCTUnwrap(LinkSecret(mine: xa, theirExchange: xb.publicKey, myID: ida.publicKey, theirID: idb.publicKey))
        let b = try XCTUnwrap(LinkSecret(mine: xb, theirExchange: xa.publicKey, myID: idb.publicKey, theirID: ida.publicKey))
        return (a, b, ida, idb)
    }

    func testLinkPacketsAreSmallAndOnlyTheTwoPeersCanMakeThem() throws {
        let (a, b, ida, idb) = try secrets()
        let payload = Data(repeating: 7, count: 44)
        let packet = Wire.seal(.presence, payload: payload, link: 0xABCD_1234, counter: 9, secret: a)
        XCTAssertEqual(packet.count, 44 + 23, "a position update is 67 bytes, where a signed one was 147")
        let frame = try XCTUnwrap(Wire.frame(packet))
        XCTAssertEqual(frame.kind, .presence)
        XCTAssertEqual(frame.link, 0xABCD_1234)
        XCTAssertEqual(frame.counter, 9)
        XCTAssertEqual(frame.payload, payload)
        XCTAssert(frame.isGenuine(b), "the other end accepts it")
        XCTAssertFalse(frame.isGenuine(a), "bounced back at its sender, it fails")
        for i in [2, 4, 8, 20, packet.count - 1] {
            var bad = packet
            bad[i] ^= 1
            XCTAssertFalse(Wire.frame(bad)?.isGenuine(b) ?? false, "byte \(i)")
        }
        // A third party's secret with either of them doesn't pass.
        let xc = LinkExchange(), idc = Identity.generate(bits: 8)
        let c = try XCTUnwrap(LinkSecret(mine: xc, theirExchange: LinkExchange().publicKey, myID: idc.publicKey, theirID: ida.publicKey))
        XCTAssertFalse(frame.isGenuine(c))
        XCTAssertNil(LinkSecret(mine: xc, theirExchange: Data(count: 5), myID: idc.publicKey, theirID: idb.publicKey))
    }

    func testReplayedPacketsAreRefusedAndLatePacketsAreNot() {
        var w = ReplayWindow()
        XCTAssert(w.accept(100))
        XCTAssertFalse(w.accept(100), "the same packet again")
        XCTAssert(w.accept(101))
        XCTAssert(w.accept(105))
        XCTAssert(w.accept(103), "arrived late, but new")
        XCTAssertFalse(w.accept(103))
        XCTAssert(w.accept(99), "from just before the first one seen")
        XCTAssertFalse(w.accept(105 - 64), "too old to judge")
        XCTAssert(w.accept(1000))
        XCTAssertFalse(w.accept(105), "everything before a jump is forgotten")
        XCTAssert(w.accept(999))
    }

    func testGreetingsRoundTrip() throws {
        let card = NodeCard(role: .relay, network: "bikar-test-2", app: "bikar/1.1", pow: 99, profile: Data("{\"name\":\"Jen\"}".utf8))
        let addresses = [try XCTUnwrap(Endpoint("203.0.113.7:6881")), try XCTUnwrap(Endpoint("[2001:db8::7]:6881"))]
        let hello = Handshake(card: card, exchange: LinkExchange().publicKey, linkSalt: 77, channel: 3, position: 1234.5, relays: true, addresses: addresses)
        XCTAssertEqual(Handshake(hello.encoded()), hello)
        var welcome = hello
        welcome.echo = 5_000_000
        welcome.seen = addresses[1]
        welcome.position = nil
        welcome.relays = false
        XCTAssertEqual(Handshake(welcome.encoded()), welcome)
        let bytes = hello.encoded()
        for cut in [0, 5, 40, bytes.count - 1] { XCTAssertNil(Handshake(bytes.prefix(cut)), "cut at \(cut)") }
        // Each side works out the same id for packets one way, and a different one the other way.
        let a = Data(repeating: 1, count: 32), b = Data(repeating: 2, count: 32)
        XCTAssertEqual(Handshake.linkID(salt: 5, receiver: a, sender: b), Handshake.linkID(salt: 5, receiver: a, sender: b))
        XCTAssertNotEqual(Handshake.linkID(salt: 5, receiver: a, sender: b), Handshake.linkID(salt: 5, receiver: b, sender: a))
        XCTAssertNotEqual(Handshake.linkID(salt: 5, receiver: a, sender: b), Handshake.linkID(salt: 6, receiver: a, sender: b))
    }

    func testPeerListsFitAPacket() throws {
        let v4 = try XCTUnwrap(Endpoint("203.0.113.7:6881")), v6 = try XCTUnwrap(Endpoint("[2001:db8::7]:6881"))
        var entries: [PeerEntry] = []
        for i in 0..<60 {
            let role: NodeRole = i == 0 ? .relay : .peer
            let endpoints: [Endpoint] = i % 3 == 0 ? [v4, v6] : [v4]
            entries.append(PeerEntry(key: Data(repeating: UInt8(i), count: 32), role: role, relays: i % 2 == 0, channel: 4,
                                     position: Float(i * 10), endpoints: endpoints))
        }
        let (data, count) = PeerEntry.encode(entries)
        XCTAssertLessThanOrEqual(data.count, Wire.maxPacket)
        XCTAssertGreaterThan(count, 15)
        XCTAssertLessThan(count, 60)
        XCTAssertEqual(PeerEntry.decode(data), Array(entries.prefix(count)))
        XCTAssertEqual(PeerEntry.decode(Data([9, 1, 2, 3])), [], "rubbish gives nothing, not a crash")
        XCTAssertEqual(PeerEntry.decode(data.prefix(70)).count, 1, "a packet cut short gives the entries that are whole")
    }

    func testItemsCarryTheirScope() throws {
        let to = Data(repeating: 9, count: 32)
        for item in [GossipItem(topic: 3, scope: [.durable], channel: 2, body: Data("x".utf8)),
                     GossipItem(topic: 200, scope: [.everywhere, .durable], channel: 0, to: to, body: Data()),
                     GossipItem(topic: 1, channel: 9, to: to, body: Data(repeating: 1, count: 300))] {
            XCTAssertEqual(GossipItem(item.encoded()), item)
        }
        XCTAssertNil(GossipItem(Data([1, 2])))
    }

    func testBencodeAndDHTNodeLists() throws {
        let v: BValue = .dict(["a": .int(-3), "b": .list([BValue("x"), .bytes(Data([0, 255]))]), "c": .dict([:])])
        XCTAssertEqual(Bencode.decode(Bencode.encode(v)), v)
        var nodes4 = Data(repeating: 1, count: 20)
        nodes4.append(try XCTUnwrap(Endpoint("203.0.113.7:6881")).compact)
        XCTAssertEqual(MainlineDHT.parseNodes(nodes4, family: .v4).map(\.ep.description), ["203.0.113.7:6881"])
        XCTAssertEqual(MainlineDHT.parseNodes(nodes4, family: .v6), [])
        var nodes6 = Data(repeating: 2, count: 20)
        nodes6.append(try XCTUnwrap(Endpoint("[2001:db8::7]:6881")).compact)
        nodes6.append(Data(repeating: 3, count: 20))
        nodes6.append(try XCTUnwrap(Endpoint("[fe80::1]:6881")).compact)
        XCTAssertEqual(MainlineDHT.parseNodes(nodes6, family: .v6).map(\.ep.description), ["[2001:db8::7]:6881"], "a link-local node is no use")
        let near = Data(repeating: 0x10, count: 20), far = Data(repeating: 0xF0, count: 20)
        XCTAssert(MainlineDHT.closer(near, far, to: Data(count: 20)))
        XCTAssertFalse(MainlineDHT.closer(Data(), near, to: Data(count: 20)), "unknown ids sort last")
    }

    func testProofOfWorkAndExport() throws {
        let id = Identity.generate(bits: 10)
        XCTAssert(Identity.checkWork(key: id.publicKey, nonce: id.nonce, bits: 10))
        XCTAssertFalse(Identity.checkWork(key: id.publicKey, nonce: id.nonce, bits: 40))
        let back = try XCTUnwrap(Identity(exported: id.exported))
        XCTAssertEqual(back.publicKey, id.publicKey)
        XCTAssertEqual(back.nonce, id.nonce)
        XCTAssertNil(Identity(exported: Data(count: 12)))
        XCTAssertEqual(id.shortID.count, 4)
        XCTAssertEqual(Data(hex: id.publicKey.hex), id.publicKey)
    }

    func testHexIsTwoLowerCaseDigitsAByte() {
        let all = Data((0...255).map { UInt8($0) })
        XCTAssertEqual(all.hex, all.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(Data().hex, "")
        XCTAssertEqual(all.dropFirst(200).hex, String(all.hex.suffix(112)), "a slice too")
        XCTAssertEqual(Data(hex: all.hex), all)
    }
}
