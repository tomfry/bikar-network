import Foundation
import XCTest
@testable import BikarWire

/// The wire format's own rules: a card survives the trip and is checked, each topic travels as the protocol says, and a
/// hide list is believed only with its maintainer's signature.
final class BikarWireTests: XCTestCase {
    func testACardRoundTripsAndIsChecked() throws {
        var card = PeerCard.observer(name: "Ash", network: BikarNetwork.main, pow: 42)
        card.role = .rider
        card.worlds = ["2026-11-B"]
        let read = try XCTUnwrap(JSONWire.decode(PeerCard.self, JSONWire.encode(card)))
        XCTAssertEqual(read, card)
        XCTAssertTrue(read.isPlausible)
        var long = card
        long.name = String(repeating: "x", count: 65)
        XCTAssertFalse(long.isPlausible, "a name over 64 bytes")
        var claims = card
        claims.worlds = Array(repeating: "2026-11-B", count: PeerCard.maxWorldClaims + 1)
        XCTAssertFalse(claims.isPlausible, "more world titles than a card may claim")
    }

    func testEachTopicTravelsAsTheProtocolSays() {
        XCTAssertEqual(GameTopic.rule(GameTopic.crossing.rawValue).scope, [.durable])
        XCTAssertEqual(GameTopic.rule(GameTopic.rating.rawValue).scope, [.everywhere])
        XCTAssertEqual(GameTopic.rule(GameTopic.hideList.rawValue), TopicRule(scope: [.everywhere, .durable], maxBody: 8 * 1024, oneCopy: true))
        XCTAssertEqual(GameTopic.rule(GameTopic.ridden.rawValue).maxBody, 0, "ledger records never travel as gossip")
        XCTAssertEqual(GameTopic.rule(200).scope, [], "a topic this version doesn't know is passed on once")
    }

    func testAHideListIsBelievedOnlyWithItsSignature() {
        let maintainer = Identity.generate(bits: 4), stranger = Identity.generate(bits: 4)
        var list = HideList(version: 1, issued: 1_800_000_000, entries: [.init(key: "ab", action: .hideName)], signature: "", maintainer: "")
        list.sign(by: maintainer)
        XCTAssertTrue(list.isValid(trusting: [maintainer.publicKey.hex]))
        XCTAssertFalse(list.isValid(trusting: [stranger.publicKey.hex]), "signed by a key it doesn't trust")
        var changed = list
        changed.entries.append(.init(key: "cd", action: .bar))
        XCTAssertFalse(changed.isValid(trusting: [maintainer.publicKey.hex]), "changed after it was signed")
    }

    func testAHideListsNotesDontTravel() throws {
        let maintainer = Identity.generate(bits: 4), trusted = [maintainer.publicKey.hex]
        // Signed and written by an earlier version, notes and all, then altered on its way.
        var list = HideList(version: 2, issued: 1_800_000_000, entries: [.init(key: "ab", action: .bar, note: "why")], signature: "", maintainer: "")
        list.sign(by: maintainer)
        let sent = try JSONEncoder().encode(list)
        let altered = Data(String(decoding: sent, as: UTF8.self).replacingOccurrences(of: "why", with: "something nobody signed").utf8)
        XCTAssertNotEqual(sent, altered)
        for body in [sent, altered] {
            let got = try XCTUnwrap(JSONWire.decode(HideList.self, body))
            XCTAssert(got.isValid(trusting: trusted), "a list already signed is still believed")
            XCTAssertEqual(got.entries.map(\.key), ["ab"])
            XCTAssertNil(got.entries[0].note, "but not what the signature doesn't cover")
        }
        XCTAssertFalse(String(decoding: JSONWire.encode(list), as: UTF8.self).contains("why"), "and it's never sent")
        // Older versions read what we send, and a maintainer's own file keeps its notes.
        XCTAssertEqual(try JSONDecoder().decode(HideList.self, from: JSONWire.encode(list)).isValid(trusting: trusted), true)
        XCTAssertEqual(try JSONDecoder().decode(HideList.self, from: sent).entries[0].note, "why")
    }

    func testAHideListCantBeCutUpAnotherWay() throws {
        let maintainer = Identity.generate(bits: 4), trusted = [maintainer.publicKey.hex]
        let a = String(repeating: "ab", count: 32), b = String(repeating: "cd", count: 32)
        var list = HideList(version: 3, issued: 1_800_000_000, entries: [.init(key: a, nameHash: "0011223344556677", action: .bar), .init(key: b, action: .bar)],
                            signature: "", maintainer: "", maps: [a, b])
        list.sign(by: maintainer)
        XCTAssertTrue(list.isValid(trusting: trusted) && list.mapsAreSigned)
        // The same signed bytes, read as one bar on nobody.
        var merged = list
        merged.entries = [.init(key: "\(a):0011223344556677:bar|\(b)", action: .bar)]
        XCTAssertEqual(merged.signedBytes, list.signedBytes)
        XCTAssertFalse(merged.isValid(trusting: trusted))
        merged.entries = [.init(key: a, nameHash: "0011223344556677:bar|\(b):", action: .bar)]
        XCTAssertEqual(merged.signedBytes, list.signedBytes)
        XCTAssertFalse(merged.isValid(trusting: trusted))
        // And its maps as one map there isn't.
        var maps = list
        maps.maps = ["\(a)|\(b)"]
        XCTAssertEqual(maps.mapsSignedBytes, list.mapsSignedBytes)
        XCTAssertFalse(maps.mapsAreSigned)
        // A separator with an accent joined to it is still one.
        merged.entries = [.init(key: "\(a)|\u{301}", action: .bar)]
        merged.sign(by: maintainer)
        XCTAssertFalse(merged.isValid(trusting: trusted))
        // No name hash, turned into an empty one (which no name has).
        var emptied = list
        emptied.entries[1].nameHash = ""
        XCTAssertEqual(emptied.signedBytes, list.signedBytes)
        XCTAssertFalse(emptied.isValid(trusting: trusted))
    }

    func testEveryRecordHasItsSlotByTheProtocolsRulesAndANodeWithoutTheGamesRulesFilesIt() throws {
        let lap = LapMsg(map: "lakeside", lapTime: 600, at: 1_800_000_000, name: "Ash", flag: "", category: "B", avgPower: 250, best: true)
        func subject(_ topic: GameTopic, _ body: String) -> String? {
            LedgerWire.subject(topic: topic.rawValue, body: Data(body.utf8)).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertEqual(LedgerWire.subject(topic: GameTopic.lap.rawValue, body: JSONWire.encode(lap)), Data("lakeside".utf8))
        XCTAssertEqual(subject(.rating, #"{"map":"ab12","route":"loop","stars":5,"rides":2,"pow":1}"#), "ab12")
        XCTAssertEqual(subject(.ridden, #"{"map":"velora","course":"lakeside","version":"3","rides":1}"#), "velora:lakeside:3")
        XCTAssertEqual(subject(.tally, #"{"subject":"course:velora:lakeside:3","issued":20500}"#), "course:velora:lakeside:3")
        XCTAssertEqual(LedgerWire.subject(race: 0x0102_0304_0506_0708), Data([1, 2, 3, 4, 5, 6, 7, 8]))
        XCTAssertNil(subject(.rating, #"{"stars":5}"#), "no field to take it from")
        XCTAssertNil(subject(.tally, #"{"subject":""}"#))
        XCTAssertNil(subject(.thumbs, #"{"to":"x"}"#), "not a record")
        XCTAssertNil(subject(.tally, "{\"subject\":\"\(String(repeating: "x", count: 257))\"}"), "too long")
        // A node without the game's rules: any of these, a result or lap only if it's a record at all.
        let writer = Identity.generate(bits: 4).publicKey, tallier = Identity.generate(bits: 4).publicKey
        let p = LedgerWire.networkPolicy(tallyKeys: [tallier])
        XCTAssertEqual(p.topics, LedgerWire.topics)
        XCTAssertEqual(p.subject(GameTopic.lap.rawValue, JSONWire.encode(lap), writer), Data("lakeside".utf8))
        var slow = lap
        slow.best = nil
        XCTAssertNil(p.subject(GameTopic.lap.rawValue, JSONWire.encode(slow), writer), "only a best lap is a record")
        XCTAssertEqual(p.subject(GameTopic.tally.rawValue, Data(#"{"subject":"map:velora","issued":1}"#.utf8), writer), Data("map:velora".utf8))
        XCTAssertEqual(p.exempt?(tallier), true)
        XCTAssertEqual(p.exempt?(writer), false)
        XCTAssertEqual(p.limits.perWriter, LedgerWire.perWriter)
    }

    func testTheNetworkCarriesOnlyWhatCounts() throws {
        // A crossing counts for as long as the app takes one; a rating, a lap and a hide list are handed on for good.
        let crossing = try XCTUnwrap(GameTopic.rule(GameTopic.crossing.rawValue).accepts)
        XCTAssertTrue(crossing(Data(), 1200) && crossing(Data(), -60))
        XCTAssertFalse(crossing(Data(), 1300))
        XCTAssertEqual(GameTopic.rule(GameTopic.thumbs.rawValue).accepts?(Data(), 200), false)
        for t in [GameTopic.lap, .rating] { XCTAssertNil(GameTopic.rule(t.rawValue).accepts) }
        // A hide list has to be a maintainer's, and one copy of it is enough.
        let rule = GameTopic.rule(GameTopic.hideList.rawValue)
        XCTAssertTrue(rule.oneCopy)
        XCTAssertFalse(HideList.maintainerKeys.isEmpty)
        var list = HideList(version: 1, issued: 1_800_000_000, entries: [], signature: "", maintainer: "")
        list.sign(by: Identity.generate(bits: 1))
        XCTAssertEqual(rule.accepts?(JSONWire.encode(list), 0), false, "signed, but not by a maintainer")
        list.maintainer = HideList.maintainerKeys[0]
        XCTAssertEqual(rule.accepts?(JSONWire.encode(list), 0), false, "a maintainer's name isn't their signature")
        XCTAssertEqual(rule.accepts?(Data("junk".utf8), 0), false)
    }
}
