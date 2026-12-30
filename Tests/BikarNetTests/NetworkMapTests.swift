import Foundation
import XCTest
@testable import BikarNet

/// What an observer learns for a map of the network (`MeshPeer.reaches`): who each of its links reaches directly, from
/// the answers to its crawl, at no cost to anyone else.
final class NetworkMapTests: XCTestCase {
    func testAnObserverLearnsWhoIsLinkedToWhom() throws {
        let sim = SimNet()
        defer { sim.stop() }
        let a = try sim.add("A")
        let b = try sim.add("B", seeds: [a])
        let c = try sim.add("C", seeds: [a])
        sim.run(until: { a.isLinked(to: b) && a.isLinked(to: c) }, limit: 10, "the riders link")
        let w = try sim.add("W", role: .observer, seeds: [a, b, c])
        func reaches(_ n: SimNet.SimNode) -> Set<Data> { Set(w.node.snapshot().peers.first { $0.key == n.key }?.reaches ?? []) }
        sim.run(until: { reaches(a).isSuperset(of: [b.key, c.key]) && reaches(b).contains(a.key) }, limit: 30,
                "the observer hears who A and B reach")
        let fromB = reaches(b)
        XCTAssertFalse(fromB.contains(w.key), "never itself")
        // A rider's node keeps nothing of the kind.
        XCTAssert(a.node.snapshot().peers.allSatisfy { $0.reaches.isEmpty })
    }
}
