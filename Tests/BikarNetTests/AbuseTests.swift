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
}
