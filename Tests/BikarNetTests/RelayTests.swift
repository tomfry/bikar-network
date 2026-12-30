import XCTest
@testable import BikarNet

/// How a relay shares itself out: a fixed number of peers carried properly, the rest told there's no room, and
/// nobody on an ordinary network held back by any of it.
final class RelayTests: XCTestCase {
    // MARK: A seat

    func testASeatCarriesItsAllowanceAndNoMore() {
        var seat = RelaySeat(allowance: 1000, now: 0)
        var carried = 0
        // Ten seconds of 100-byte position updates, 50 a second (five times the allowance).
        for i in 0..<500 where seat.admit(bytes: 100, important: false, now: Double(i) / 50) { carried += 100 }
        XCTAssertGreaterThan(carried, 9_000, "the allowance, more or less, over ten seconds")
        XCTAssertLessThan(carried, 12_500, "plus what it started with, less the reserve")
        XCTAssertEqual(seat.carried, carried)
        XCTAssertGreaterThan(seat.dropped, 300)
    }

    func testImportantPacketsGetThroughWhenPositionUpdatesDont() {
        var seat = RelaySeat(allowance: 1000, now: 0)
        // Use the bucket down to the reserve with position updates.
        while seat.admit(bytes: 100, important: false, now: 0) {}
        XCTAssertFalse(seat.admit(bytes: 100, important: false, now: 0), "position updates stop at the reserve")
        XCTAssert(seat.admit(bytes: 300, important: true, now: 0), "a race result still goes")
        XCTAssert(seat.admit(bytes: 150, important: true, now: 0))
        XCTAssertFalse(seat.admit(bytes: 400, important: true, now: 0), "until the bucket really is empty")
        XCTAssert(seat.admit(bytes: 400, important: true, now: 0.6), "and it refills")
        XCTAssertFalse(seat.isExpired(now: 60))
        XCTAssert(seat.isExpired(now: 100), "a seat nobody asks to keep lapses")
    }

    func testWhatCountsAsImportant() throws {
        let ida = Identity.generate(bits: 8), idb = Identity.generate(bits: 8)
        let xa = LinkExchange(), xb = LinkExchange()
        let secret = try XCTUnwrap(LinkSecret(mine: xa, theirExchange: xb.publicKey, myID: ida.publicKey, theirID: idb.publicKey))
        XCTAssertFalse(MeshNode.isImportant(Wire.seal(.presence, payload: Data(count: 44), link: 1, counter: 1, secret: secret)))
        XCTAssert(MeshNode.isImportant(Wire.seal(.gossip, payload: Data(count: 200), link: 1, counter: 2, secret: secret)))
        XCTAssert(MeshNode.isImportant(Wire.seal(.ping, payload: Data(count: 8), link: 1, counter: 3, secret: secret)))
        XCTAssert(MeshNode.isImportant(Wire.seal(.hello, payload: Data(count: 100), identity: ida, time: 1)), "a greeting")
    }

    // MARK: A relay with too few seats

    func testAFullRelayCarriesWhoItCanAndTellsTheRestThereIsNoRoom() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // Room for two peers. (The witness carries nothing: it's a second place for peers to see their own address
        // from, which is how a phone learns its network is a strict one. The real network has the DHT for that.)
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 16_000; $0.relayAllowance = 8_000 }
        let witness = try sim.add("witness", role: .relay, seeds: [relay]) { $0.relayBudget = 0 }
        let home = try sim.add("home", v4: .restricted, seeds: [relay])
        home.node.setLocal(channel: 1, position: 100, presence: Data("home".utf8))
        var phones: [SimNet.SimNode] = []
        for i in 0..<3 {
            let p = try sim.add("phone\(i)", v4: .symmetric, seeds: [relay, witness])
            p.node.setLocal(channel: 1, position: 110 + Float(i) * 10, presence: Data("phone\(i)".utf8))
            phones.append(p)
            sim.run(15)   // one at a time, so it's clear who came first
        }
        sim.run(40)
        let stats = relay.node.snapshot().relay
        XCTAssertEqual(stats.seats, 2)
        XCTAssertEqual(stats.taken, 2, "both seats in use")
        XCTAssertGreaterThan(stats.refused, 0, "and the third was told so")
        // The first two ride with the home rider through the relay.
        for p in phones.prefix(2) {
            XCTAssertEqual(home.peer(p)?.presence, Data(p.name.utf8), "\(p.name) reaches the home rider")
            XCTAssertLessThan(home.peer(p)?.presenceAge ?? 99, 2.5)
            XCTAssertEqual(p.peer(home)?.viaRelay, true)
            XCTAssertFalse(p.health.noRelayFree)
        }
        // The third knows why it's alone.
        let third = phones[2]
        XCTAssertFalse(third.isLinked(to: home))
        XCTAssert(third.health.noRelayFree, "the third phone's health says every relay is full")
        XCTAssert(third.isLinked(to: relay), "it's still on the network, and will get a seat when one frees")
        // The home rider never took a seat: it's on an ordinary network, and the phones' seats pay for its replies.
        XCTAssertFalse(home.health.noRelayFree)
        XCTAssertEqual(sim.queue.sync { relay.node.seats.keys.sorted { $0.hex < $1.hex } }, phones.prefix(2).map(\.key).sorted { $0.hex < $1.hex })
        // A seat frees when a rider leaves, and the one waiting gets it.
        sim.remove(phones[0])
        sim.run(until: { third.isLinked(to: home) && !third.health.noRelayFree }, limit: 240, "the waiting phone takes the freed seat")
    }

    func testOrdinaryNetworksAreUntouchedByAFullRelay() throws {
        let sim = SimNet()
        defer { sim.stop() }
        // A relay with no seats at all still introduces peers to each other.
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 0 }
        var riders: [SimNet.SimNode] = []
        for i in 0..<6 {
            let r = try sim.add("r\(i)", v4: i % 2 == 0 ? .restricted : .fullCone, seeds: [relay])
            r.node.setLocal(channel: 1, position: Float(i) * 30, presence: Data("r\(i)".utf8))
            riders.append(r)
        }
        sim.run(until: { riders.allSatisfy { a in riders.allSatisfy { b in a === b || a.isLinked(to: b) } } }, limit: 40, "everyone links to everyone, directly")
        sim.run(3)
        XCTAssertEqual(relay.node.snapshot().relay.seats, 0)
        XCTAssertEqual(relay.node.snapshot().relayedBytes, 0, "nothing was carried")
        for r in riders {
            XCTAssertEqual(r.health.relayedLinks, 0)
            XCTAssertFalse(r.health.noRelayFree)
            XCTAssertEqual(r.node.snapshot().peers.filter { $0.presenceAge < 1.5 && $0.card?.role == .peer }.count, 5)
        }
    }

    func testOnePeerInACrowdCantUseAnotherPeersShare() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 16_000; $0.relayAllowance = 8_000 }
        let witness = try sim.add("witness", role: .relay, seeds: [relay]) { $0.relayBudget = 0 }
        // Phone A is in a bunch of ten; phone B rides with one other rider, far up the road.
        let a = try sim.add("A", v4: .symmetric, seeds: [relay, witness]), b = try sim.add("B", v4: .symmetric, seeds: [relay, witness])
        a.node.setLocal(channel: 1, position: 100, presence: Data(repeating: 1, count: 200))
        b.node.setLocal(channel: 1, position: 6000, presence: Data("B".utf8))
        var bunch: [SimNet.SimNode] = []
        for i in 0..<10 {
            let r = try sim.add("bunch\(i)", v4: .restricted, seeds: [relay])
            r.node.setLocal(channel: 1, position: 100 + Float(i) * 3, presence: Data(repeating: 2, count: 200))
            bunch.append(r)
        }
        let friend = try sim.add("friend", v4: .restricted, seeds: [relay])
        friend.node.setLocal(channel: 1, position: 6010, presence: Data("friend".utf8))
        sim.run(until: { b.isLinked(to: friend) && friend.isLinked(to: b) && bunch.filter { a.isLinked(to: $0) }.count >= 8 }, limit: 60, "both phones riding through the relay")
        // Let the greetings finish (they come out of the seats too), then watch half a minute of steady riding.
        sim.run(20)
        let before = sim.queue.sync { relay.node.seats }
        sim.run(30)
        let after = sim.queue.sync { relay.node.seats }
        // A's bunch wants far more than one seat's worth; B's link must be as good as if A weren't there.
        XCTAssertLessThan(friend.peer(b)?.presenceAge ?? 99, 1.5, "B's rider still hears B every half second or so")
        XCTAssertLessThan(b.peer(friend)?.presenceAge ?? 99, 1.5)
        XCTAssertGreaterThan((after[a.key]?.dropped ?? 0) - (before[a.key]?.dropped ?? 0), 20, "A's seat kept running out of allowance")
        XCTAssertLessThanOrEqual((after[b.key]?.dropped ?? 99) - (before[b.key]?.dropped ?? 0), 2, "B's had room to spare throughout")
        // Even over its allowance, A's messages get through: they come ahead of its position updates.
        a.node.publish(topic: 1, body: Data("A finished".utf8), scope: [.durable])
        sim.run(until: { bunch.allSatisfy { $0.bodies.contains("A finished") } }, limit: 20, "a result is carried even when position updates aren't")
    }

    func testRelayedPeersHearLessOftenAndOnlySoManyLinksAreRelayed() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 64_000 }
        let phone = try sim.add("phone", v4: .symmetric, seeds: [relay]) { $0.maxRelayedLinks = 6 }
        phone.node.setLocal(channel: 1, position: 500, presence: Data("phone".utf8))
        let direct = try sim.add("direct", v4: .open, seeds: [relay])
        direct.node.setLocal(channel: 1, position: 505, presence: Data("direct".utf8))
        var others: [SimNet.SimNode] = []
        for i in 0..<12 {
            let r = try sim.add("r\(i)", v4: .restricted, seeds: [relay])
            r.node.setLocal(channel: 1, position: 510 + Float(i) * 15, presence: Data("r\(i)".utf8))
            others.append(r)
        }
        sim.run(60)
        let relayed = others.filter { phone.peer($0)?.linked == true && phone.peer($0)?.viaRelay == true }
        XCTAssertEqual(relayed.count, 6, "six relayed links, the limit")
        XCTAssertEqual(Set(relayed.map(\.name)), Set(others.prefix(6).map(\.name)), "and they're the nearest six")
        XCTAssertEqual(phone.peer(direct)?.viaRelay, false, "a rider the phone can reach directly doesn't count against it")
        // Count what the phone sends each neighbour over ten seconds: the direct one at the full rate, the relayed at half.
        let before = sim.queue.sync { (phone.node.peers[direct.key]!.counter, phone.node.peers[others[0].key]!.counter) }
        sim.run(10)
        let after = sim.queue.sync { (phone.node.peers[direct.key]!.counter, phone.node.peers[others[0].key]!.counter) }
        let toDirect = Int(after.0 - before.0), toRelayed = Int(after.1 - before.1)
        XCTAssertGreaterThan(toDirect, 35, "four a second to a rider alongside")
        XCTAssertLessThan(toRelayed, toDirect * 3 / 4, "about half that through a relay, plus the odd ping (\(toRelayed) against \(toDirect))")
        XCTAssertGreaterThan(toRelayed, 15)
        XCTAssertLessThan(others[0].peer(phone)?.presenceAge ?? 99, 1.2)
    }

    func testTheBudgetCanBeChangedWhileRunning() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let relay = try sim.add("relay", role: .relay) { $0.relayBudget = 16_000 }
        let witness = try sim.add("witness", role: .relay, seeds: [relay]) { $0.relayBudget = 0 }
        let home = try sim.add("home", v4: .restricted, seeds: [relay])
        home.node.setLocal(channel: 1, position: 0, presence: Data("home".utf8))
        let a = try sim.add("A", v4: .symmetric, seeds: [relay, witness]), b = try sim.add("B", v4: .symmetric, seeds: [relay, witness])
        a.node.setLocal(channel: 1, position: 10, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 20, presence: Data("B".utf8))
        sim.run(until: { home.isLinked(to: a) && home.isLinked(to: b) }, limit: 60, "both carried")
        XCTAssertEqual(relay.node.snapshot().relay.taken, 2)
        // Each seat says who holds it and what it has carried, and the count moves while its holder rides.
        let before = relay.node.snapshot().relay.carriedBy
        XCTAssertEqual(Set(before.keys), [a.key, b.key])
        sim.run(5)
        let after = relay.node.snapshot().relay.carriedBy
        for k in [a.key, b.key] { XCTAssertGreaterThan(after[k] ?? 0, before[k] ?? 0, "a seat in use carries more") }
        relay.node.setRelayBudget(8_000)
        sim.run(until: { relay.node.snapshot().relay.taken == 1 }, limit: 120, "one seat is given up when its holder next asks to keep it")
        XCTAssertEqual(relay.node.snapshot().relay.seats, 1)
        relay.node.setRelayBudget(64_000)
        sim.run(until: { home.isLinked(to: a) && home.isLinked(to: b) && relay.node.snapshot().relay.taken == 2 }, limit: 240, "and comes back when there's room again")
    }
}
