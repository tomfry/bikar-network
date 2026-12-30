import Foundation
import XCTest
import BikarWire
@testable import RelayKit

/// bikar-relay's pieces: its card, its tally and its state folder.
final class RelayKitTests: XCTestCase {
    func testItsCardIsANodesCard() throws {
        let id = Identity.generate(bits: 4)
        let card = RelayCard.card(name: "Bikar relay test", network: BikarNetwork.main, identity: id)
        XCTAssertEqual(card.role, .relay)
        XCTAssertEqual(card.network, BikarNetwork.main)
        XCTAssertEqual(card.app, BikarNetwork.appVersion)
        let read = try XCTUnwrap(JSONWire.decode(PeerCard.self, card.profile))
        XCTAssertEqual(read.role, .node)
        XCTAssertEqual(read.nodeKind, "relay", "servers count it as a relay")
        XCTAssertEqual(read.pow, id.nonce)
        XCTAssertTrue(read.isPlausible)
    }

    func testOnlyRidersWhoseTrafficMovesAreCarried() {
        var tally = RelayTally()
        let rider = Data(repeating: 1, count: 32), idle = Data(repeating: 2, count: 32), monitor = Data(repeating: 3, count: 32)
        let riders: Set<Data> = [rider, idle]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // First look: the seats as they are. A seat that's carried something since it was given counts.
        XCTAssertEqual(tally.add(now: t0, seconds: 0, bytes: 0, carriedBy: [rider: 100, idle: 0, monitor: 50], riders: riders), 1)
        // Three seconds on: the rider's seat moved, the idle rider's didn't, and the monitor's isn't a rider's.
        var carrying = tally.add(now: t0 + 3, seconds: 3, bytes: 900, carriedBy: [rider: 900, idle: 0, monitor: 400], riders: riders)
        XCTAssertEqual(carrying, 1)
        XCTAssertEqual(tally.today.riderSeconds, 3)
        XCTAssertEqual(tally.today.peak, 1)
        XCTAssertEqual(tally.today.bytes, 900)
        XCTAssertEqual(tally.today.riders.count, 1)
        // The idle rider's traffic starts: two carried.
        carrying = tally.add(now: t0 + 6, seconds: 3, bytes: 300, carriedBy: [rider: 1000, idle: 200, monitor: 400], riders: riders)
        XCTAssertEqual(carrying, 2)
        XCTAssertEqual(tally.today.peak, 2)
        // Nothing moves for longer than `carryingFor`: nobody's carried, though the seats are still held.
        carrying = tally.add(now: t0 + 6 + RelayTally.carryingFor + 1, seconds: 3, bytes: 0, carriedBy: [rider: 1000, idle: 200, monitor: 400], riders: riders)
        XCTAssertEqual(carrying, 0)
        XCTAssertEqual(tally.today.riderSeconds, 3 + 6)
        XCTAssertEqual(tally.all.relaySeconds, 9)
        // A new day (UTC) starts today's count again, not the total.
        tally.add(now: t0 + 86_400, seconds: 3, bytes: 10, carriedBy: [:], riders: riders)
        XCTAssertEqual(tally.today.bytes, 10)
        XCTAssertEqual(tally.all.bytes, 1210)
    }

    func testTheStateKeepsTheKeyPrivateAndTheTally() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = RelayState(folder: folder)
        try state.prepare()
        let a = try state.identity(), b = try state.identity()
        XCTAssertEqual(a.publicKey, b.publicKey, "the same node after a restart")
        XCTAssertTrue(a.meetsWork())
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("identity").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        // So is the tally, which has riders' keys in it.
        state.save(tally: RelayTally())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("tally.json").path)[.posixPermissions] as? Int, 0o600)
        var t = RelayTally()
        t.add(now: Date(), seconds: 5, bytes: 123, carriedBy: [:], riders: [])
        state.save(tally: t)
        XCTAssertEqual(state.tally().all.bytes, 123)
    }

    func testADamagedKeyIsSetAsideNotReplaced() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = RelayState(folder: folder)
        try state.prepare()
        let url = folder.appendingPathComponent("identity")
        let damaged = Data(repeating: 7, count: 10)
        try damaged.write(to: url)
        var aside: URL?
        let new = try state.identity { aside = $0 }
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(aside)), damaged, "kept as it was")
        XCTAssertEqual(try state.identity { _ in XCTFail("only once") }.publicKey, new.publicKey)
        // One that's there and can't be read may be fine: it's left alone, and there's no new key.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try state.identity())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try state.identity().publicKey, new.publicKey)
    }

    func testALedgerFitsTheServicesMemory() {
        let files = ["/sys/fs/cgroup/system.slice/bikar-relay.service/memory.max": "536870912\n", "/sys/fs/cgroup/system.slice/memory.max": "max\n"]
        let limit = ServiceMemory.limit(groups: "0::/system.slice/bikar-relay.service\n", read: { files[$0] })
        XCTAssertEqual(limit, 536_870_912)
        XCTAssertEqual(ServiceMemory.ledgerBytes(wanted: 2_000_000_000, limit: limit), 268_435_456)
        XCTAssertEqual(ServiceMemory.ledgerBytes(wanted: 100_000_000, limit: limit), 100_000_000)
        XCTAssertNil(ServiceMemory.limit(groups: "0::/user.slice\n", read: { _ in "max" }))
        XCTAssertNil(ServiceMemory.limit(groups: nil, read: { _ in nil }))
        XCTAssertEqual(ServiceMemory.ledgerBytes(wanted: 5, limit: nil), 5)
    }
}
