import Foundation
import XCTest
@testable import BikarNet

/// A clock the test moves by hand.
final class SimClock: @unchecked Sendable {
    var t = 1_800_000_000.0
}

/// Thread-safe storage for things callbacks collect.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
    var get: T { with { $0 } }
}

/// A handful of nodes on a simulated internet, stepped in simulated time. Each node gets the kind of network the
/// test asks for (a home router, a mobile carrier, IPv6 only…), so the hard cases run in milliseconds on one Mac.
final class SimNet {
    let net: MemorySwitch
    let clock = SimClock()
    let queue = DispatchQueue(label: "simnet")
    private(set) var nodes: [SimNode] = []
    private var dead: [SimNode] = []
    static let network = "bikar-test-2"

    init(latency: Double = 0.02, jitter: Double = 0.005, loss: Double = 0) {
        net = MemorySwitch(latency: latency, jitter: jitter, loss: loss)
    }

    final class SimNode {
        let node: MeshNode
        let transport: MemoryTransport
        let name: String
        let items = Box<[(from: Data, item: GossipItem)]>([])
        let events = Box<[String]>([])
        var key: Data { node.identity.publicKey }

        init(node: MeshNode, transport: MemoryTransport, name: String) {
            self.node = node
            self.transport = transport
            self.name = name
        }

        func peer(_ other: SimNode) -> MeshPeer? { node.snapshot().peers.first { $0.key == other.key } }
        func isLinked(to other: SimNode) -> Bool { peer(other)?.linked ?? false }
        var health: NetHealth { node.snapshot().health }
        var bodies: [String] { items.get.map { String(decoding: $0.item.body, as: UTF8.self) } }
    }

    /// Adds a node. `seeds` are nodes it greets at the start.
    @discardableResult
    func add(_ name: String, v4: MemorySwitch.NAT? = .open, v6: Bool = false, nat64: Bool = false, role: NodeRole = .peer,
             seeds: [SimNode] = [], identity: Identity? = nil, at address: MemoryTransport? = nil, clockAhead: Double = 0,
             configure: (inout MeshConfig) -> Void = { _ in }) throws -> SimNode {
        let t = address ?? net.makeTransport(v4: v4, v6: v6, nat64: nat64)
        let clock = clock
        t.now = { clock.t }
        let id = identity ?? Identity.generate(bits: 8)
        var cfg = MeshConfig(network: Self.network)
        cfg.useDHT = false
        cfg.useLAN = false
        cfg.autoTick = false
        cfg.powBits = 8
        cfg.seeds = seeds.map(\.transport.endpoint)
        cfg.loopLength = { _ in 12_000 }
        configure(&cfg)
        let card = NodeCard(role: role, network: Self.network, app: "test/1", pow: id.nonce, profile: Data(name.utf8))
        let node = try MeshNode(identity: id, card: card, config: cfg, transport: t, queue: queue, clock: { clock.t },
                                wall: { clock.t + clockAhead })
        let sim = SimNode(node: node, transport: t, name: name)
        node.onEvent = { [items = sim.items, events = sim.events] e in
            switch e {
            case .item(let from, let item, _, _): items.with { $0.append((from, item)) }
            case .joined(let k): events.with { $0.append("joined \(k.hex.prefix(6))") }
            case .left(let k): events.with { $0.append("left \(k.hex.prefix(6))") }
            }
        }
        nodes.append(sim)
        node.start()
        queue.sync {}
        return sim
    }

    func remove(_ n: SimNode) {
        n.node.stop()
        nodes.removeAll { $0 === n }
    }

    /// The node vanishes without a word, as when an app is killed or a battery dies: nothing it sends arrives.
    func kill(_ n: SimNode) {
        queue.sync { net.move(n.transport) }
        nodes.removeAll { $0 === n }
        dead.append(n)
    }

    /// Runs the simulation for `seconds`, in 50 ms steps.
    func run(_ seconds: Double) {
        var t = 0.0
        while t < seconds {
            clock.t += 0.05
            t += 0.05
            queue.sync {
                net.deliver(upTo: clock.t)
                for n in nodes { n.node.tick() }
            }
        }
        queue.sync {}
    }

    /// Runs until `done` is true, checking every half second, for at most `limit` seconds. Returns how long it took.
    @discardableResult
    func run(until done: () -> Bool, limit: Double, _ message: String, file: StaticString = #filePath, line: UInt = #line) -> Double {
        var t = 0.0
        while t < limit {
            if done() { return t }
            run(0.5)
            t += 0.5
        }
        if !done() { XCTFail("after \(Int(limit)) s: \(message)", file: file, line: line) }
        return t
    }

    func stop() { for n in nodes + dead { n.node.stop() } }
}
