import XCTest
@testable import BikarNet

/// The real UDP socket, on this machine's loopback: IPv4 and IPv6 through the same socket.
final class SocketTests: XCTestCase {
    private func node(_ name: String, seeds: [Endpoint]) throws -> MeshNode {
        let id = Identity.generate(bits: 8)
        var cfg = MeshConfig(network: "bikar-socket-test")
        cfg.useDHT = false
        cfg.useLAN = false
        cfg.powBits = 8
        cfg.seeds = seeds
        return try MeshNode(identity: id, card: NodeCard(role: .peer, network: cfg.network, app: "test/1", pow: id.nonce, profile: Data(name.utf8)), config: cfg)
    }

    private func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return done()
    }

    func testOneSocketCarriesIPv4AndIPv6() throws {
        let q = DispatchQueue(label: "socket.test")
        let a = try UDPSocket(queue: q), b = try UDPSocket(queue: q)
        defer { a.close(); b.close() }
        let got = Box<[(String, Endpoint)]>([])
        b.setHandler { data, from in got.with { $0.append((String(decoding: data, as: UTF8.self), from)) } }
        a.setHandler { _, _ in }
        a.start()
        b.start()
        XCTAssertNotEqual(a.port, 0)
        XCTAssert(a.send(Data("four".utf8), to: .local(port: b.port)))
        XCTAssert(a.send(Data("six".utf8), to: try XCTUnwrap(Endpoint("[::1]:\(b.port)"))))
        XCTAssert(wait(3) { got.get.count == 2 }, "both should arrive: \(got.get)")
        let four = try XCTUnwrap(got.get.first { $0.0 == "four" }), six = try XCTUnwrap(got.get.first { $0.0 == "six" })
        XCTAssertEqual(four.1, .local(port: a.port), "an IPv4 sender is named by its IPv4 address, not the mapped form")
        XCTAssertEqual(six.1.description, "[::1]:\(a.port)")
        XCTAssertFalse(a.send(Data("x".utf8), to: try XCTUnwrap(Endpoint("0.0.0.0:9"))))
    }

    func testTwoNodesLinkOverRealSocketsOnEitherFamily() throws {
        for family in ["127.0.0.1", "[::1]"] {
            let a = try node("A", seeds: [])
            a.start()
            let b = try node("B", seeds: [try XCTUnwrap(Endpoint("\(family):\(a.port)"))])
            b.start()
            defer { a.stop(); b.stop() }
            a.setLocal(channel: 1, position: 5, presence: Data("a".utf8))
            b.setLocal(channel: 1, position: 9, presence: Data("b".utf8))
            let got = Box<[String]>([])
            b.onEvent = { e in if case .item(_, let item, _, _) = e { got.with { $0.append(String(decoding: item.body, as: UTF8.self)) } } }
            XCTAssert(wait(6) { a.snapshot().peers.contains { $0.linked && $0.presence == Data("b".utf8) } }, "linked over \(family)")
            a.publish(topic: 1, body: Data("over \(family)".utf8), scope: [.durable])
            XCTAssert(wait(4) { got.get == ["over \(family)"] }, "\(got.get)")
            XCTAssertEqual(a.snapshot().health.state, .connected)
        }
    }

    func testThisMachinesOwnAddressesAreUsable() {
        // Whatever this Mac is connected to: nothing loopback, nothing link-local, and IPv6 only if it's global.
        for ep in HostLookup.localEndpoints(port: 6881) {
            XCTAssertFalse(ep.isLoopback, "\(ep)")
            XCTAssert(ep.isV4 || ep.isGlobal, "\(ep)")
            XCTAssertEqual(ep.port, 6881)
        }
        XCTAssertEqual(HostLookup.resolve("localhost", port: 80, families: [.v4]).first, .local(port: 80))
    }

    /// Stopping waits for the socket to close, so a node started straight after can have the same port.
    func testAStoppedNodesPortIsFreeAtOnce() throws {
        var port: UInt16 = 0
        for _ in 0..<50 {
            let id = Identity.generate(bits: 4)
            var cfg = MeshConfig(network: "bikar-socket-test")
            cfg.useDHT = false
            cfg.useLAN = false
            cfg.port = port
            let n = try MeshNode(identity: id, card: NodeCard(role: .peer, network: cfg.network, app: "test/1", pow: id.nonce), config: cfg)
            if port != 0 { XCTAssertEqual(n.port, port) }
            port = n.port
            n.start()
            n.stop()
        }
    }

    func testAPortInUseIsAnError() throws {
        let q = DispatchQueue(label: "socket.test")
        let a = try UDPSocket(queue: q)
        defer { a.close() }
        XCTAssertThrowsError(try UDPSocket(port: a.port, queue: q))
    }
}
