import Foundation
import BikarNet

/// What the relay has carried, counted as Bikar Server counts it: a rider is carried while they hold a seat and
/// their traffic is moving through it (within `carryingFor` seconds of their seat's count last going up), not while
/// they merely hold a seat, and only riders count (not monitors or other relays). Today's (UTC) and since it started.
public struct RelayTally: Codable, Equatable, Sendable {
    public struct Totals: Codable, Equatable, Sendable {
        /// Bytes carried for riders who couldn't link directly.
        public var bytes: Int64 = 0
        /// Riders carried × seconds: an hour of one rider's riding carried is 3,600.
        public var riderSeconds = 0.0
        /// Most riders carried at once.
        public var peak = 0
        /// Seconds the relay has run.
        public var relaySeconds = 0.0
        /// Riders it has carried (the first 16 hex digits of their keys).
        public var riders: Set<String> = []
    }

    /// How long a seat counts as carrying after its bytes last moved: a rider on another map is sent to every 6 s.
    public static let carryingFor = 15.0

    public var since = Date()
    public var day = RelayTally.dayOf(Date())
    public var today = Totals()
    public var all = Totals()
    /// Each seat's bytes at the last count, and when they last moved (seconds since 1970).
    var seatBytes: [Data: Int] = [:]
    var seatMoved: [Data: Double] = [:]

    public init() {}

    public static func dayOf(_ d: Date) -> String {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let p = c.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }

    /// `seconds` more of relaying, ending `now`: `bytes` carried in them, each seat's bytes so far (`carriedBy`), and
    /// which peers are riders. Returns the riders carried now.
    @discardableResult
    public mutating func add(now: Date, seconds: Double, bytes: Int, carriedBy: [Data: Int], riders: Set<Data>) -> Int {
        let d = Self.dayOf(now)
        if d != day { day = d; today = Totals() }
        let t = now.timeIntervalSince1970
        for (key, b) in carriedBy where b != seatBytes[key] {
            // A seat seen for the first time moved if it's carried anything since it was given.
            if seatBytes[key] != nil || b > 0 { seatMoved[key] = t }
            seatBytes[key] = b
        }
        seatBytes = seatBytes.filter { carriedBy[$0.key] != nil }
        seatMoved = seatMoved.filter { carriedBy[$0.key] != nil && t - $0.value <= Self.carryingFor }
        let carrying = seatMoved.keys.filter { riders.contains($0) }
        let secs = seconds.isFinite ? max(0, seconds) : 0
        let names = Set(carrying.map { $0.prefix(8).map { String(format: "%02x", $0) }.joined() })
        for k in [\RelayTally.today, \RelayTally.all] {
            self[keyPath: k].bytes += Int64(max(0, bytes))
            self[keyPath: k].riderSeconds += Double(carrying.count) * secs
            self[keyPath: k].relaySeconds += secs
            self[keyPath: k].peak = max(self[keyPath: k].peak, carrying.count)
            if self[keyPath: k].riders.count < 200_000 { self[keyPath: k].riders.formUnion(names) }
        }
        return carrying.count
    }

    enum CodingKeys: String, CodingKey { case since, day, today, all }
}
