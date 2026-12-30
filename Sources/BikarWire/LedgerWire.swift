import Foundation
import BikarNet

/// The ledger's records as the protocol defines them (docs/protocol.md section 7.6): which topics are records, and each
/// record's subject, which with its writer and topic gives its slot. These are the protocol's rules, not the game's:
/// any node can file any record where every other node files it, without knowing what makes one worth counting.
///
/// | Topic | Subject |
/// |---|---|
/// | 5 RESULT | the race id, 8 bytes big-endian |
/// | 6 LAP | the course's name on the network (`map`) |
/// | 8 RATING | the map's ID (`map`) |
/// | 9 RIDDEN | `<map>:<course>:<version>` |
/// | 10 TALLY | the tally's subject (`subject`: `course:…`, `map:…`, `rider:…`, `day:…`, `attest:…`) |
///
/// Subjects other than a result's are UTF-8. Bikar's apps (BikarCore's `LedgerRules`) go further: a record is kept only
/// if its body checks out by the game's rules too, and its subject must be the one given here. A node without those rules
/// (`bikar-relay --archive`) uses `networkPolicy`: it files whatever has a subject here, and game nodes check each record
/// again before they count it or keep it.
public enum LedgerWire {
    /// Results, best laps, ratings, rides and tallies (`GameTopic` 5, 6, 8, 9 and 10).
    public static let topics: Set<UInt8> = Set([GameTopic.result, .lap, .rating, .ridden, .tally].map(\.rawValue))
    /// The longest subject, in bytes (a tally's is the longest).
    public static let maxSubject = 256
    /// The most slots one writer may fill on a server (a rider has a few hundred: a course each, a race each), and a
    /// trusted tally key (one per course, map and rider with results, and one a day for its chain).
    public static let perWriter = 5_000
    public static let perTallyKey = 2_000_000

    /// A record's subject from its topic and body: nil if it isn't one of the ledger's topics, or its body hasn't the
    /// fields its subject comes from. Says nothing of whether the record is worth keeping (`ResultMsg.isLedgerRecord`,
    /// `LapMsg.isLedgerRecord`, and the game's own rules).
    public static func subject(topic: UInt8, body: Data) -> Data? {
        guard body.count <= TopicRule.defaultMaxBody, let t = GameTopic(rawValue: topic) else { return nil }
        let s: Data?
        switch t {
        case .result: s = JSONWire.decode(ResultMsg.self, body).map { subject(race: $0.race) }
        case .lap: s = JSONWire.decode(LapMsg.self, body).map { Data($0.map.utf8) }
        case .rating: s = JSONWire.decode(MapField.self, body).map { Data($0.map.utf8) }
        case .ridden: s = JSONWire.decode(CourseFields.self, body).map { Data(riddenKey(map: $0.map, course: $0.course, version: $0.version).utf8) }
        case .tally: s = JSONWire.decode(SubjectField.self, body).map { Data($0.subject.utf8) }
        case .crossing, .thumbs, .report, .hideList, .start: s = nil
        }
        guard let s, !s.isEmpty, s.count <= maxSubject else { return nil }
        return s
    }

    /// A race result's subject: its race id, 8 bytes big-endian.
    public static func subject(race: UInt64) -> Data {
        var d = Data(capacity: 8)
        d.appendBE(race)
        return d
    }

    /// A rider's completions of a course are about `<map>:<course>:<version>`.
    public static func riddenKey(map: String, course: String, version: String) -> String { "\(map):\(course):\(version)" }

    /// What a node without the game's rules keeps: every record with a subject here (and results and laps that are
    /// records at all, `isLedgerRecord`), a writer's few thousand slots, and as many as a tally key writes from the keys
    /// in `tallyKeys`. That's what Bikar's own archive servers keep, less what only the game's rules refuse.
    public static func networkPolicy(tallyKeys: Set<Data> = []) -> ArchivePolicy {
        var p = ArchivePolicy(topics: topics) { topic, body, writer in
            guard writer.count == 32 else { return nil }
            switch GameTopic(rawValue: topic) {
            case .result: guard JSONWire.decode(ResultMsg.self, body)?.isLedgerRecord == true else { return nil }
            case .lap: guard JSONWire.decode(LapMsg.self, body)?.isLedgerRecord == true else { return nil }
            default: break
            }
            return subject(topic: topic, body: body)
        }
        p.limits.perWriter = perWriter
        p.limits.perExempt = perTallyKey
        if !tallyKeys.isEmpty { p.exempt = { @Sendable writer in tallyKeys.contains(writer) } }
        return p
    }

    private struct MapField: Decodable { var map: String }
    private struct CourseFields: Decodable { var map: String, course: String, version: String }
    private struct SubjectField: Decodable { var subject: String }
}

extension ResultMsg {
    /// A result the ledger keeps: plausible, of a race (not a free ride's id 0), of a course, and a person's (a bot's
    /// counts for nothing in any tally).
    public var isLedgerRecord: Bool { isPlausible && race != 0 && bot != true && !map.isEmpty }
}

extension LapMsg {
    /// A lap the ledger keeps: a best lap (`best`: every lap is gossiped, and a slower one kept from the gossip would put
    /// the best out of its slot), plausible, and a real lap (none under 30 s). The game also checks the course's name.
    public var isLedgerRecord: Bool { best == true && isPlausible && lapTime > 30 }
}
