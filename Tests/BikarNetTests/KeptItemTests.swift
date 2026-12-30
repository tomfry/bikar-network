import Foundation
import XCTest
@testable import BikarNet

/// Items an app keeps for good and hands on later (lap records, ratings): opened and checked away from the node that
/// received them, handed to the links they concern, and sent as new when they were signed offline.
final class KeptItemTests: XCTestCase {
    /// Topic 8 goes everywhere (as Bikar's ratings do); topic 6 stays on its channel (as lap records do).
    private let rule: @Sendable (UInt8) -> TopicRule = { $0 == 8 ? TopicRule(scope: [.everywhere]) : TopicRule(scope: []) }

    func testAKeptItemIsOpenedAndCheckedAwayFromTheNode() {
        let writer = Identity.generate(bits: 8)
        let raw = MeshNode.sign(GossipItem(topic: 8, scope: [.everywhere], channel: 0, body: Data("five stars".utf8)), identity: writer,
                                time: 1_800_000_000_000)
        let opened = GossipItem.open(raw)
        XCTAssertEqual(opened?.writer, writer.publicKey)
        XCTAssertEqual(opened?.time, 1_800_000_000_000)
        XCTAssertEqual(opened?.item.topic, 8)
        XCTAssertEqual(opened?.item.body, Data("five stars".utf8))
        var forged = raw
        forged[forged.count - 1] ^= 1
        XCTAssertNil(GossipItem.open(forged), "a bad signature")
        XCTAssertNotNil(GossipItem.peek(forged), "peek doesn't check it (for what this device kept itself)")
        XCTAssertNil(GossipItem.open(Data([0xB1, 0x4B, 2, 1])), "not an item")
        XCTAssertNil(GossipItem.open(Data()))
    }

    func testAKeptItemForEveryChannelIsHandedToEveryLink() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let m = try sim.add("M") { $0.topicRule = rule }
        let a = try sim.add("A", seeds: [m]) { $0.topicRule = rule }
        let b = try sim.add("B", seeds: [m]) { $0.topicRule = rule }
        m.node.setLocal(channel: 1, position: 0, presence: Data("M".utf8))
        a.node.setLocal(channel: 2, position: 0, presence: Data("A".utf8))
        b.node.setLocal(channel: 1, position: 10, presence: Data("B".utf8))
        sim.run(until: { m.isLinked(to: a) && m.isLinked(to: b) }, limit: 5, "linked")
        // Signed by someone who isn't here, long ago (kept by M since), and handed on now.
        let away = Identity.generate(bits: 8)
        let old = UInt64((sim.clock.t - 86_400 * 30) * 1000)
        let rating = MeshNode.sign(GossipItem(topic: 8, scope: [.everywhere], channel: 0, body: Data("rating".utf8)), identity: away, time: old)
        let lap = MeshNode.sign(GossipItem(topic: 6, channel: 1, body: Data("lap".utf8)), identity: away, time: old)
        m.node.forward(rating)
        m.node.forward(lap)
        sim.run(1)
        XCTAssertEqual(Set(a.bodies), ["rating"], "a topic for every channel goes to every link; a channel's stays on it")
        XCTAssertEqual(Set(b.bodies), ["rating", "lap"])
        XCTAssertEqual(a.node.snapshot().defence.itemsRefused, 0, "an old item handed on isn't held against anyone")
        XCTAssertEqual(a.node.snapshot().itemsHeld, 0)
    }

    func testAnItemSignedOfflineIsPassedOnAsANewOneIs() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let v = try sim.add("V") { $0.topicRule = rule }
        let w = try sim.add("W", seeds: [v]) { $0.topicRule = rule }
        for n in [v, w] { n.node.setLocal(channel: 1, position: 0, presence: Data(n.name.utf8)) }
        sim.run(until: { v.isLinked(to: w) }, limit: 5, "linked")
        // A third node that only V knows of: W's item reaches it if V passes it on.
        let late = try sim.add("Late", seeds: [v]) { $0.topicRule = rule }
        late.node.setLocal(channel: 1, position: 5, presence: Data("Late".utf8))
        sim.run(until: { v.isLinked(to: late) }, limit: 5, "linked")
        let raw = MeshNode.sign(GossipItem(topic: 8, scope: [.everywhere], channel: 0, body: Data("offline".utf8)), identity: w.node.identity,
                                time: UInt64((sim.clock.t - 3_600) * 1000))
        // Straight to V with hops to spare: V passes it on to Late as it would a new item.
        w.node.forward(raw, to: v.key, hops: 3)
        sim.run(1)
        XCTAssertEqual(v.bodies, ["offline"])
        XCTAssertEqual(late.bodies, ["offline"])
        // Handed on with no hops, it goes no further than the link it's given to.
        let again = MeshNode.sign(GossipItem(topic: 8, scope: [.everywhere], channel: 0, body: Data("once".utf8)), identity: w.node.identity,
                                  time: UInt64((sim.clock.t - 3_000) * 1000))
        w.node.forward(again, to: v.key)
        sim.run(1)
        XCTAssertEqual(v.bodies, ["offline", "once"])
        XCTAssertEqual(late.bodies, ["offline"])
    }
}
