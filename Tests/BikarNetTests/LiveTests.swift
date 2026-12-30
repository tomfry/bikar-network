import XCTest
@testable import BikarNet

/// The real internet. Skipped unless asked for, because it needs a network and takes half a minute:
///
///     BIKARNET_LIVE=1 swift test --filter LiveTests
///
/// It joins BitTorrent's DHT from this machine and prints what the node makes of the network it's on. It asserts
/// little (every network is different); read the output.
final class LiveTests: XCTestCase {
    func testThisMachinesNetwork() throws {
        guard ProcessInfo.processInfo.environment["BIKARNET_LIVE"] == "1" else { throw XCTSkip("set BIKARNET_LIVE=1 to run against the real internet") }
        let id = Identity.generate()
        var cfg = MeshConfig(network: "bikar-live-check")
        cfg.useLAN = false
        let node = try MeshNode(identity: id, card: NodeCard(role: .peer, network: cfg.network, app: "bikarnet-test/1", pow: id.nonce), config: cfg)
        node.start()
        defer { node.stop() }
        node.setLocal(channel: 1, position: 0, presence: Data([1]))
        var last = ""
        for _ in 0..<7 {
            Thread.sleep(forTimeInterval: 5)
            let s = node.snapshot()
            let line = "\(s.health.state.rawValue) · router \(s.health.nat.rawValue) · seen as \(s.publicEndpoint?.description ?? "no one address") · ipv4 \(s.health.ipv4) ipv6 \(s.health.ipv6) gateway \(s.health.gateway) · DHT v4 \(s.dht.nodes) nodes \(s.dht.responses) replies, v6 \(s.dht6.nodes) nodes \(s.dht6.responses) replies · announces \(s.dht.announces + s.dht6.announces) · \(s.packetsInPerSec) packets/s in"
            if line != last { print("[live] " + line); last = line }
        }
        let s = node.snapshot()
        print("[live] local addresses: \(HostLookup.localEndpoints(port: node.port).map(\.description))")
        print("[live] NAT64 prefix: \(NAT64Prefix.discover().map { String(describing: $0) } ?? "none (this network has IPv4, or no gateway)")")
        XCTAssertNotEqual(s.health.state, .stopped)
        if s.health.state == .blocked { print("[live] verdict: this network lets nothing back in") }
    }

    /// Two nodes on this machine with nothing in common but the network's name: each announces on the real DHT, looks
    /// the other up, and links. They share one public address, so the last step needs the router to pass traffic from
    /// itself back in ("hairpinning"), which not every router does: a failure to link here isn't a failure of the DHT.
    func testTwoNodesMeetThroughTheRealDHT() throws {
        guard ProcessInfo.processInfo.environment["BIKARNET_LIVE"] == "1" else { throw XCTSkip("set BIKARNET_LIVE=1 to run against the real internet") }
        let network = "bikar-live-\(UInt32.random(in: 0...UInt32.max))"
        func make(_ name: String) throws -> MeshNode {
            let id = Identity.generate()
            var cfg = MeshConfig(network: network)
            cfg.useLAN = false
            let n = try MeshNode(identity: id, card: NodeCard(role: .peer, network: network, app: "bikarnet-test/1", pow: id.nonce, profile: Data(name.utf8)), config: cfg)
            n.start()
            n.setLocal(channel: 1, position: 0, presence: Data(name.utf8))
            return n
        }
        let a = try make("A"), b = try make("B")
        defer { a.stop(); b.stop() }
        var linked = false
        for i in 0..<24 where !linked {
            Thread.sleep(forTimeInterval: 5)
            let s = a.snapshot()
            linked = s.linked > 0
            print("[live] \(i * 5 + 5) s · A: \(s.health.state.rawValue), \(s.dht.peersFound) addresses from the DHT, \(s.probes) being greeted, \(s.linked) linked, public \(s.publicEndpoint?.description ?? "?")")
        }
        let s = a.snapshot()
        print("[live] found through the DHT: \(s.dht.peersFound > 0) · linked: \(linked) · \(s.peers.first.map { "peer at \($0.endpoint?.description ?? "?") rtt \(Int(($0.rtt ?? 0) * 1000)) ms" } ?? "no peer")")
        XCTAssertGreaterThan(s.dht.announces + b.snapshot().dht.announces, 0, "the DHT accepted an announce")
    }
}
