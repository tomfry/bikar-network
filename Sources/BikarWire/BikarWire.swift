// BikarWire: what Bikar's apps say over the network (BikarNet, which knows nothing about cycling). A rider's card,
// their state on the road, and the signed messages that make up races, with how far each kind travels and what a
// plausible one looks like. Any app that wants to ride with Bikar's riders speaks this; the game itself (maps,
// physics, race rules) is the app's. docs/protocol.md is its specification.
@_exported import BikarNet
import Foundation

/// The networks a build can join, and what Bikar calls itself on them. A fork that changes the rules should change
/// its network's name.
public enum BikarNetwork {
    public static let main = "bikar-main-2"
    /// The swarm simulator and tests ride here, so fake riders never appear to real ones.
    public static let test = "bikar-test-2"
    public static let appVersion = "bikar/1.1"
    /// Always-on nodes to greet first, by name ("host:port"). Empty until volunteers run some (`bikar node`): a
    /// phone then starts from the DHT and from the relay-capable peers it remembers from its last ride.
    public static let seedHosts: [String] = []
}

/// The kinds of signed message Bikar sends through the network (`GossipItem.topic`), and how far each goes.
public enum GameTopic: UInt8, Sendable {
    case crossing = 1, thumbs = 2, report = 3, hideList = 4, result = 5, lap = 6
    /// A private race that waits for its riders is starting (`StartMsg`).
    case start = 7
    /// A rider's stars for a map they rode far enough on (`RatingMsg`, protocol 2.5).
    case rating = 8
    /// A rider's completions of one course (`RiddenMsg`, protocol 2.6): a ledger record only (docs/ledger.md).
    case ridden = 9
    /// A tally server's signed totals and the day's chain (`TallyMsg`, protocol 2.6): a ledger record only.
    case tally = 10

    /// Crossings and results make a race's standings, so they must reach everyone in it: they're kept and handed to
    /// riders who missed them. Reports, hide lists and ratings go to every map. Laps and thumbs are passed on once.
    ///
    /// Ratings aren't kept in the network's 20-minute store (`durable`): phones keep them for good (`RatingBook`) and
    /// re-share them, as they do lap records. Versions before 2.5 don't know the topic and can't keep it, so a durable
    /// rating would be offered to them again every few seconds by every summary that holds it.
    ///
    /// Rides and tallies never travel as gossip: they go from a device to archive servers and back as ledger records
    /// (`LedgerRules`), so they have no scope at all.
    public var scope: GossipItem.Scope {
        switch self {
        case .crossing, .result, .start: [.durable]
        case .report, .rating: [.everywhere]
        case .hideList: [.everywhere, .durable]
        case .thumbs, .lap, .ridden, .tally: []
        }
    }

    /// Whether the topic's items travel only as ledger records, never as gossip.
    public var isLedgerOnly: Bool { self == .ridden || self == .tally }

    /// What the network lets items of a topic do (`TopicRule`): go as far, and be kept as long, as the topic's scope
    /// says, with bodies up to 1 KB (a hide list, up to 8 KB). A topic this version doesn't know is passed on once, on
    /// its writer's map. (Measured in `GameWireTests`: the biggest real result or card is well under 1 KB.)
    ///
    /// An item signed too long ago to count (`freshFor`) is dropped, as is a hide list no maintainer signed.
    ///
    /// The ledger's own topics (rides, tallies) allow no body at all as gossip: one that arrives that way is dropped
    /// before its signature is looked at, and this node never sends one. Records don't go through this rule (their
    /// size is the ledger's, `ArchiveLimits.maxRecord`).
    public static func rule(_ topic: UInt8) -> TopicRule {
        guard let t = GameTopic(rawValue: topic) else { return TopicRule(scope: []) }
        if t.isLedgerOnly { return TopicRule(scope: [], maxBody: 0) }
        if t == .hideList {
            // Every phone that takes a list hands it on, signed as its own: one copy is enough, and only of a list a
            // maintainer signed.
            return TopicRule(scope: t.scope, maxBody: 8 * 1024, oneCopy: true) { body, _ in
                JSONWire.decode(HideList.self, body)?.isValid(trusting: HideList.maintainerKeys) == true
            }
        }
        guard let fresh = t.freshFor else { return TopicRule(scope: t.scope) }
        return TopicRule(scope: t.scope) { _, age in age < fresh }
    }

    /// How long after it was signed a message still counts, in seconds: as long as the network remembers having
    /// passed it on (`GossipStore`), so a copy played back after that is refused rather than taken as new. Lap records,
    /// hide lists and ratings are re-shared for good, and checked by what's inside them (nil).
    public var freshFor: Double? {
        switch self {
        case .crossing, .result, .start: 20 * 60 + 60
        case .thumbs, .report: 180
        case .lap, .hideList, .rating, .ridden, .tally: nil
        }
    }
}

/// Who a rider is, as they introduce themselves: the profile every Bikar node carries in its greeting (a
/// `NodeCard`'s `profile`, as JSON).
public struct PeerCard: Codable, Sendable, Hashable {
    public enum Role: String, Codable, Sendable { case rider, observer, node }

    public var name: String
    public var flag: String
    public var role: Role
    public var jersey: UInt32
    public var accent: UInt32
    public var helmet: UInt32
    /// The jersey's design, by its id in the kit's catalogue (`JerseyPattern`): "solid", "flames", "cadence-cola"…
    /// A version that doesn't have the design (0.9.0 knows only the first nine) draws a plain jersey in `jersey`.
    public var pattern: String
    /// "A"…"D": the rider's racing category. For people it's earned (placed from declared W/kg, then promoted by
    /// results and measured power, never demoted); for bots, from their W/kg. It decides which category race they
    /// may ride (theirs, or one above).
    public var category: String
    /// Rider plus bike, rounded to 2 kg; peers need it to check speed against power.
    public var massKg: Int
    public var app: String
    public var network: String
    public var pow: UInt64
    /// When the name last changed (seconds since 1970). Renames are limited to one a week.
    public var nameSince: Double
    /// The rest of the kit (0xRRGGBB). Optional: cards from older versions don't have them, and older versions
    /// ignore them.
    public var shorts: UInt32?
    public var socks: UInt32?
    public var shoes: UInt32?
    public var bike: UInt32?
    public var skin: UInt32?
    /// Bots say so (optional; older versions ignore these). A bot is a simulated rider someone runs from the Mac
    /// app or `bikar swarm` to keep the roads busy; phones draw it as a robot.
    public var bot: Bool?
    /// The short ID of whoever runs the bot (their Mac's identity), so the network can count bots per operator.
    /// It's a claim, not a proof: anyone can write any ID here.
    public var botOperator: String?
    /// How the bot rides: a `BotStyle` raw value (climber, sprinter, rouleur, puncheur, time-trialist, all-rounder, pace).
    public var botStyle: String?
    /// The bot's ability in W/kg (what a pace bot holds; for the others, their threshold).
    public var botWkg: Double?
    /// Category points the rider has earned towards the next category (0–9; optional, older versions leave it out
    /// and ignore it). Shown on the rider sheet: "Cat C · 6/10".
    public var categoryPoints: Int? = nil
    /// The rider's age band ("U30", "30-39" … "70+"), for the age rankings in races. Only there if the rider has given
    /// it, and never a year of birth. `gender` ("F" or "M") comes only from versions before 0.9; rankings don't use it.
    /// Both are optional, and claims, like everything on a card.
    public var ageBand: String? = nil
    public var gender: String? = nil
    /// The cast member a bot is ("mara": `BotCast`), so every device knows its character, traits and voice.
    public var botCast: String? = nil
    /// A fill bot's race (`FieldFill.tag`) and the place it rides there. Standings check them (`FieldFill.isGenuine`).
    public var botFill: String? = nil
    public var botSlot: Int? = nil
    /// A person whose device runs fill bots for the races they're in, when no server has (`FieldFill`).
    public var hosts: Bool? = nil
    /// The world titles the rider says they've won ("2026-11-B": the month's Worlds and the category), newest first, up
    /// to `maxWorldClaims` (`WorldTitle.claims`). A claim: a phone draws the neon jersey (or cuffs) for one only if it saw the
    /// rider win that race itself (`WornTitles.verified`). Optional; older versions leave it out and ignore it.
    public var worlds: [String]? = nil
    /// What runs a `node` card (2.7): `server` (Bikar Server), `relay` (bikar-relay) or `tool` (the `bikar` tool), so
    /// servers can count each other. Optional; older versions leave it out and ignore it.
    public var node: String? = nil

    /// The most world titles a card may claim.
    public static let maxWorldClaims = 8

    public var isBot: Bool { bot == true }
    /// A bot made for one race, to fill its field.
    public var isFill: Bool { isBot && botFill != nil }

    public static func observer(name: String, network: String, pow: UInt64) -> PeerCard {
        PeerCard(name: name, flag: "", role: .observer, jersey: 0, accent: 0, helmet: 0, pattern: "solid", category: "",
                 massKg: 0, app: BikarNetwork.appVersion, network: network, pow: pow, nameSince: 0)
    }

    public init(
        name: String, flag: String, role: Role, jersey: UInt32, accent: UInt32, helmet: UInt32, pattern: String,
        category: String, massKg: Int, app: String, network: String, pow: UInt64, nameSince: Double,
        shorts: UInt32? = nil, socks: UInt32? = nil, shoes: UInt32? = nil, bike: UInt32? = nil, skin: UInt32? = nil,
        bot: Bool? = nil, botOperator: String? = nil, botStyle: String? = nil, botWkg: Double? = nil,
        categoryPoints: Int? = nil, ageBand: String? = nil, gender: String? = nil, botCast: String? = nil,
        botFill: String? = nil, botSlot: Int? = nil, hosts: Bool? = nil, worlds: [String]? = nil) {
        self.name = name
        self.flag = flag
        self.role = role
        self.jersey = jersey
        self.accent = accent
        self.helmet = helmet
        self.pattern = pattern
        self.category = category
        self.massKg = massKg
        self.app = app
        self.network = network
        self.pow = pow
        self.nameSince = nameSince
        self.shorts = shorts
        self.socks = socks
        self.shoes = shoes
        self.bike = bike
        self.skin = skin
        self.bot = bot
        self.botOperator = botOperator
        self.botStyle = botStyle
        self.botWkg = botWkg
        self.categoryPoints = categoryPoints
        self.ageBand = ageBand
        self.gender = gender
        self.botCast = botCast
        self.botFill = botFill
        self.botSlot = botSlot
        self.hosts = hosts
        self.worlds = worlds
    }

    /// What runs a `node` card: its `node` field, or for one from before 2.7, the default name it came with.
    public var nodeKind: String? {
        guard role == .node else { return nil }
        if let node { return node }
        if name.hasPrefix("Bikar relay") { return "relay" }
        if name.hasPrefix("Bikar Server") { return "server" }
        return nil
    }
}

/// Where a rider is and what they're doing: 39 bytes, sent up to four times a second to riders nearby.
public struct RiderState: Sendable, Equatable {
    public struct Flags: OptionSet, Sendable, Equatable {
        public let rawValue: UInt8
        public static let drafting = Flags(rawValue: 1)
        public static let sittingIn = Flags(rawValue: 2)
        public static let tucked = Flags(rawValue: 4)
        public static let sprinting = Flags(rawValue: 8)
        public static let finished = Flags(rawValue: 16)
        public static let paused = Flags(rawValue: 32)
        public static let eliminated = Flags(rawValue: 64)
        public static let inPen = Flags(rawValue: 128)

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }
    }

    public var seq: UInt32 = 0
    /// Map index (1-based; 0 = not riding).
    public var map: UInt8 = 0
    public var mode: UInt8 = 0
    /// In the pen of a race that waits for its riders, and has pressed Ready. Sent as the mode byte's top bit (the
    /// modes go up to 10), so older readers see the same mode.
    public var ready = false
    /// First 8 bytes of the race id; 0 = free ride.
    public var race: UInt64 = 0
    public var lap: UInt16 = 0
    /// -1 = main road, otherwise the fork id whose alternative the rider is on.
    public var line: Int8 = -1
    /// Metres along that line.
    public var s: Float = 0
    /// Main-road-equivalent metres since the start of lap 0: what standings compare.
    public var progress: Float = 0
    public var speed: Float = 0
    public var power: UInt16 = 0
    public var cadence: UInt8 = 0
    /// Where across the road, in tenths of a metre from the middle, + right (±12.7 m). Fine enough to draw a bunch
    /// as it is; `laneIndex` gives the five drafting lanes.
    public var lane: Int8 = 0

    /// The road is ridden in five lanes this wide (`LaneDraft`): -2 … +2, left to right.
    public static let laneWidth: Float = 1.6
    /// Metres across the road.
    public var across: Float {
        get { Float(lane) / 10 }
        set { lane = Int8(clamping: Int((newValue * 10).rounded())) }
    }
    /// The drafting lane that's in, -2 … +2.
    public var laneIndex: Int { Swift.min(Swift.max(Int((across / Self.laneWidth).rounded()), -2), 2) }
    public var flags: Flags = []
    /// W′ balance, 0 … 255.
    public var matches: UInt8 = 255
    /// Seconds since the race started (negative before).
    public var raceTime: Float = 0
    /// When this state was made, in network time (milliseconds, the low 32 bits: they wrap every 49 days, and only the
    /// difference from now is used). Appended after the first `size` bytes, which every version reads and the ones
    /// before it ignore beyond. With it a receiver knows how old a state really is: Wi-Fi delivers some late in a
    /// clump, and judged by when it arrived a late one would look fresh, drawing the rider metres behind until the
    /// next. Nil from a version that doesn't send it.
    public var sentAt: UInt32?

    public static let size = 39

    /// `sentAt` for a network time (seconds since 1970).
    public static func stamp(_ networkTime: Double) -> UInt32 {
        // The network's time can't be out of all reason (the mesh leaves wild clocks out), but a time no Int64 holds
        // would stop the app, so it stamps 0 (an age nobody believes) instead.
        let ms = (networkTime * 1000).rounded()
        guard ms.isFinite, ms.magnitude < 9e18 else { return 0 }
        return UInt32(truncatingIfNeeded: Int64(ms))
    }

    /// How old a state stamped `sentAt` is at this network time, in seconds, if the stamp is believable (0 … 5 s; a
    /// clock off by more, or a stamp from the future, isn't used).
    public static func age(of sentAt: UInt32, at networkTime: Double) -> Double? {
        let ms = Int32(bitPattern: stamp(networkTime) &- sentAt)
        guard ms >= -150, ms <= 5000 else { return nil }
        return max(Double(ms), 0) / 1000
    }

    public func encoded() -> Data {
        var d = Data(capacity: Self.size)
        d.appendBE(seq)
        d.append(map)
        d.append(mode & 0x7F | (ready ? 0x80 : 0))
        d.appendBE(race)
        d.appendBE(lap)
        d.append(UInt8(bitPattern: line))
        d.appendBE(s.bitPattern)
        d.appendBE(progress.bitPattern)
        d.appendBE(speed.bitPattern)
        d.appendBE(power)
        d.append(cadence)
        d.append(UInt8(bitPattern: lane))
        d.append(flags.rawValue)
        d.append(matches)
        d.appendBE(raceTime.bitPattern)
        if let sentAt { d.appendBE(sentAt) }
        return d
    }

    public init() {}

    public init?(_ d: Data) {
        guard d.count >= Self.size else { return nil }
        seq = d.readBE(UInt32.self, at: 0)
        map = d[d.startIndex + 4]
        mode = d[d.startIndex + 5] & 0x7F
        ready = d[d.startIndex + 5] & 0x80 != 0
        race = d.readBE(UInt64.self, at: 6)
        lap = d.readBE(UInt16.self, at: 14)
        line = Int8(bitPattern: d[d.startIndex + 16])
        s = Float(bitPattern: d.readBE(UInt32.self, at: 17))
        progress = Float(bitPattern: d.readBE(UInt32.self, at: 21))
        speed = Float(bitPattern: d.readBE(UInt32.self, at: 25))
        power = d.readBE(UInt16.self, at: 29)
        cadence = d[d.startIndex + 31]
        lane = Int8(bitPattern: d[d.startIndex + 32])
        flags = Flags(rawValue: d[d.startIndex + 33])
        matches = d[d.startIndex + 34]
        raceTime = Float(bitPattern: d.readBE(UInt32.self, at: 35))
        if d.count >= Self.size + 4 { sentAt = d.readBE(UInt32.self, at: Self.size) }
        // Finite, and within what any real ride could reach: code that turns these into whole numbers would
        // otherwise stop the app on a hostile peer's 10^30.
        guard s.isFinite, progress.isFinite, speed.isFinite, raceTime.isFinite,
              abs(s) < 1e8, abs(progress) < 1e8, speed > -1, speed < 200, abs(raceTime) < 1e7 else { return nil }
    }
}

/// A rider crossing something that scores: a lap line, a sprint banner, a climb's summit, the finish.
public struct CrossingMsg: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case lap, sprint, kom, finish }
    public var race: UInt64
    public var kind: Kind
    /// Which banner (segment id) for sprints and KOMs; the lap number for laps.
    public var index: Int
    public var lap: Int
    /// Race time at the crossing, seconds.
    public var time: Double

    public init(race: UInt64, kind: Kind, index: Int, lap: Int, time: Double) {
        self.race = race
        self.kind = kind
        self.index = index
        self.lap = lap
        self.time = time
    }
}

public struct ThumbsMsg: Codable, Sendable, Hashable {
    public var to: String
    public var race: UInt64

    public init(to: String, race: UInt64) {
        self.to = to
        self.race = race
    }
}

/// A private race that waits for its riders is starting, at `at` (network time, seconds since 1970): sent by a rider
/// in its pen who saw everyone ready, or enough riders in. Everyone in the pen goes by the earliest they hear of, so
/// riders who saw it at slightly different moments still start together.
public struct StartMsg: Codable, Sendable, Hashable {
    public var race: UInt64
    public var at: Double

    public init(race: UInt64, at: Double) {
        self.race = race
        self.at = at
    }
}

public struct ReportMsg: Codable, Sendable, Hashable {
    public enum Reason: String, Codable, Sendable, CaseIterable { case offensive, impersonation, advertising }
    public var target: String
    public var nameHash: String
    public var reason: Reason

    public init(target: String, nameHash: String, reason: Reason) {
        self.target = target
        self.nameHash = nameHash
        self.reason = reason
    }
}

/// A finished race or ride, signed by the rider.
public struct ResultMsg: Codable, Sendable, Hashable {
    public var race: UInt64
    public var map: String
    public var mode: String
    public var name: String
    public var flag: String
    public var category: String
    /// Race time at the finish (nil if they didn't finish).
    public var time: Double?
    public var laps: Int
    /// Where the rider's phone placed them (its standings, from everyone's signed crossings).
    public var place: Int?
    public var points: Int
    public var avgPower: Int
    public var best20: Int
    public var best5: Int
    public var series: String?
    /// Set by bots (optional; older versions ignore it), so results tables can tell people from bots.
    public var bot: Bool? = nil
    /// The same age band as the rider's card (optional, only if given), so riders who finished and left still count in
    /// the age rankings. `gender` comes only from versions before 0.9, as on the card.
    public var ageBand: String? = nil
    public var gender: String? = nil

    public init(
        race: UInt64, map: String, mode: String, name: String, flag: String, category: String, time: Double? = nil,
        laps: Int, place: Int? = nil, points: Int, avgPower: Int, best20: Int, best5: Int, series: String? = nil,
        bot: Bool? = nil, ageBand: String? = nil, gender: String? = nil) {
        self.race = race
        self.map = map
        self.mode = mode
        self.name = name
        self.flag = flag
        self.category = category
        self.time = time
        self.laps = laps
        self.place = place
        self.points = points
        self.avgPower = avgPower
        self.best20 = best20
        self.best5 = best5
        self.series = series
        self.bot = bot
        self.ageBand = ageBand
        self.gender = gender
    }
}

/// A completed lap, for the map's lap records.
public struct LapMsg: Codable, Sendable, Hashable {
    public var map: String
    public var lapTime: Double
    public var at: Double
    public var name: String
    public var flag: String
    public var category: String
    public var avgPower: Int
    /// The rider's best lap of the course so far (2.6, optional; older versions leave it out and ignore it). Only these
    /// are ledger records: a record replaces the one before it in its slot, and every lap is gossiped, so a slower
    /// lap kept from the gossip would put the best out.
    public var best: Bool? = nil

    public init(map: String, lapTime: Double, at: Double, name: String, flag: String, category: String, avgPower: Int, best: Bool? = nil) {
        self.map = map
        self.lapTime = lapTime
        self.at = at
        self.name = name
        self.flag = flag
        self.category = category
        self.avgPower = avgPower
        self.best = best
    }
}

/// Signed by a maintainer: names (and keys) to hide on every phone, and since 2.3 maps riders add (`maps`, by ID).
///
/// `signature` covers the version, the date and the entries, exactly as before 2.3, so older versions still take a list
/// that names maps: they check that signature and ignore the two fields they don't know. The maps have a signature of
/// their own, `mapsSignature`, over `mapsSignedBytes` (docs/protocol.md section 9).
public struct HideList: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable {
        public enum Action: String, Codable, Sendable { case hideName, bar }
        public var key: String
        public var nameHash: String?
        public var action: Action
        /// The maintainer's own reminder of why. `signature` doesn't cover it, so it never travels: `JSONWire` leaves it
        /// out of what it writes, and drops one it reads. (A list kept with plain `JSONEncoder` keeps its notes.)
        public var note: String?

        public init(key: String, nameHash: String? = nil, action: Action, note: String? = nil) {
            self.key = key
            self.nameHash = nameHash
            self.action = action
            self.note = note
        }

        private enum CodingKeys: String, CodingKey { case key, nameHash, action, note }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            nameHash = try c.decodeIfPresent(String.self, forKey: .nameHash)
            action = try c.decode(Action.self, forKey: .action)
            note = decoder.userInfo[JSONWire.onTheWire] == nil ? try c.decodeIfPresent(String.self, forKey: .note) : nil
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key)
            try c.encodeIfPresent(nameHash, forKey: .nameHash)
            try c.encode(action, forKey: .action)
            if encoder.userInfo[JSONWire.onTheWire] == nil { try c.encodeIfPresent(note, forKey: .note) }
        }
    }
    public var version: Int
    public var issued: Double
    public var entries: [Entry]
    /// Hex Ed25519 signature by the maintainer key over `signedBytes`.
    public var signature: String
    public var maintainer: String
    /// Maps to hide on every phone, by their IDs (64 lower-case hex digits): refused at install and in races, and taken
    /// off any phone that has them (2.3). Nil in a list without maps, whose JSON is then the same as before 2.3.
    public var maps: [String]?
    /// Hex Ed25519 signature by the same key over `mapsSignedBytes` (2.3).
    public var mapsSignature: String?

    /// The maintainers' public keys (hex), whose lists the network carries. A fork with its own network lists its own.
    public static let maintainerKeys: [String] = [
        "9833ac799e04f8ac4249c74b7f6a53260e80baffb60a00e005bdbe06048c43bb", // the project's maintainer
    ]

    public var signedBytes: Data {
        var s = "bikar-hidelist|\(version)|\(Int(issued))"
        for e in entries { s += "|\(e.key):\(e.nameHash ?? ""):\(e.action.rawValue)" }
        return Data(s.utf8)
    }

    /// What `mapsSignature` signs: the list's version and date (so the maps can't be moved to another list) and the
    /// maps, in order. Its own prefix, so it can never be read as `signedBytes`.
    public var mapsSignedBytes: Data {
        var s = "bikar-hidelist-maps|\(version)|\(Int(issued))"
        for m in maps ?? [] { s += "|\(m)" }
        return Data(s.utf8)
    }

    /// The signed bytes run the fields together with `|` and `:`, so a field holding either could be cut up another way
    /// under the same signature (a list of bars read as one entry with a long name, say), and an empty name hash signs
    /// the same as none. No list a maintainer signs has either: one that does isn't as it was signed.
    private var entriesReadOneWay: Bool {
        entries.allSatisfy { !$0.key.contains(where: Self.isSeparator) && $0.nameHash.map { !$0.isEmpty && !$0.contains(where: Self.isSeparator) } != false }
    }

    private static func isSeparator(_ c: Character) -> Bool { c.unicodeScalars.contains { $0 == "|" || $0 == ":" } }

    /// Whether `maps` carries the signature of the list's maintainer (whose key `isValid` checks is trusted). A list
    /// from before 2.3, or one that lost its maps on the way, has none.
    public var mapsAreSigned: Bool {
        guard issued.isFinite, abs(issued) < 1e15, !(maps ?? []).contains(where: { $0.contains(where: Self.isSeparator) }), let mapsSignature, let key = Data(hex: maintainer), let sig = Data(hex: mapsSignature) else { return false }
        return Identity.verify(sig, mapsSignedBytes, key: key)
    }

    public func isValid(trusting keys: [String]) -> Bool {
        // `signedBytes` takes Int(issued), which traps on a non-finite or out-of-range value from the network.
        guard issued.isFinite, abs(issued) < 1e15, entriesReadOneWay else { return false }
        guard keys.contains(maintainer), let key = Data(hex: maintainer), let sig = Data(hex: signature) else { return false }
        return Identity.verify(sig, signedBytes, key: key)
    }

    public init(version: Int, issued: Double, entries: [Entry], signature: String, maintainer: String,
                maps: [String]? = nil, mapsSignature: String? = nil) {
        self.version = version
        self.issued = issued
        self.entries = entries
        self.signature = signature
        self.maintainer = maintainer
        self.maps = maps
        self.mapsSignature = mapsSignature
    }

    /// Signs the list with `key` (a maintainer's): the entries as every version checks them, and the maps, if it has
    /// any, with their own signature.
    public mutating func sign(by key: Identity) {
        maintainer = key.publicKey.hex
        signature = key.sign(signedBytes).hex
        if let maps, !maps.isEmpty {
            mapsSignature = key.sign(mapsSignedBytes).hex
        } else {
            maps = nil
            mapsSignature = nil
        }
    }

    /// The next version of the list (`bikar hide`): with a rider's entry added (replacing any for the same key) and maps
    /// added (each once), dated `at` and signed by `key`.
    public func next(adding entry: Entry? = nil, maps add: [String] = [], at: Date = Date(), by key: Identity) -> HideList {
        var list = self
        if let entry {
            list.entries.removeAll { $0.key == entry.key }
            list.entries.append(entry)
        }
        var ids = list.maps ?? []
        for id in add where !ids.contains(id) { ids.append(id) }
        list.maps = ids
        list.version += 1
        list.issued = at.timeIntervalSince1970.rounded()
        list.sign(by: key)
        return list
    }
}

// MARK: Plausible values

/// What a peer sends is a claim, checked before it's used: every number finite and within what a real ride could
/// reach, every string short. Code that turns a number into a whole one (`Int(seconds)`), or adds points up, would
/// otherwise stop the app on a hostile peer's 1e300 or Int.max, and anyone could stop every app on a map.
public protocol Plausible { var isPlausible: Bool { get } }

private func within(_ x: Double, _ r: ClosedRange<Double>) -> Bool { x.isFinite && r.contains(x) }
private func short(_ s: String?, _ n: Int = 200) -> Bool { (s?.utf8.count ?? 0) <= n }
private let seconds = 0.0...1e7          // a race or lap time: under four months
private let watts = 0...5_000
private let epoch = 0.0...1e11           // seconds since 1970

extension PeerCard: Plausible {
    public var isPlausible: Bool {
        short(name, 64) && short(flag, 16) && short(pattern, 64) && short(category, 8) && short(app, 64) && short(network, 64)
            && (0...500).contains(massKg) && within(nameSince, -1...1e11) && within(botWkg ?? 0, 0...30)
            && (0...1_000_000).contains(categoryPoints ?? 0) && short(botOperator, 64) && short(botStyle, 32)
            && short(ageBand, 16) && short(gender, 16) && short(botCast, 32) && short(botFill, 32) && (0...1000).contains(botSlot ?? 0) && short(node, 16)
            && (worlds?.count ?? 0) <= PeerCard.maxWorldClaims && (worlds ?? []).allSatisfy { short($0, 16) }
    }
}

extension CrossingMsg: Plausible {
    /// A crossing is timed from the start, so its time is never negative.
    public var isPlausible: Bool { (0...100_000).contains(index) && (0...100_000).contains(lap) && within(time, seconds) }
}

extension ThumbsMsg: Plausible { public var isPlausible: Bool { short(to) } }
extension StartMsg: Plausible { public var isPlausible: Bool { within(at, epoch) } }
extension ReportMsg: Plausible { public var isPlausible: Bool { short(target) && short(nameHash) } }

/// A map's name in a result or lap record: a built-in map's id, or an added map's route with its map's whole ID
/// (`CustomMapNet.name`, up to 105 bytes; 0.9.0 took 64, so it leaves those out, as it does any map it doesn't have).
private let mapNameBytes = 128

extension ResultMsg: Plausible {
    public var isPlausible: Bool {
        within(time ?? 0, seconds) && (0...100_000).contains(laps) && (1...10_000_000).contains(place ?? 1)
            && (0...1_000_000).contains(points) && watts.contains(avgPower) && watts.contains(best20) && watts.contains(best5)
            && short(map, mapNameBytes) && short(mode, 32) && short(name, 64) && short(flag, 16) && short(category, 8) && short(series)
            && short(ageBand, 16) && short(gender, 16)
    }
}

extension LapMsg: Plausible {
    public var isPlausible: Bool {
        within(lapTime, seconds) && within(at, epoch) && watts.contains(avgPower)
            && short(map, mapNameBytes) && short(name, 64) && short(flag, 16) && short(category, 8)
    }
}

extension HideList: Plausible {
    public var isPlausible: Bool {
        within(issued, epoch) && (0...1_000_000_000).contains(version) && entries.count <= 100_000 && (maps?.count ?? 0) <= 100_000
    }
}

public enum JSONWire {
    /// Set while encoding or decoding for the network: what no signature covers is left out (`HideList.Entry.note`).
    static let onTheWire = CodingUserInfoKey(rawValue: "bikar.wire")!

    public static func encode<T: Encodable>(_ v: T) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.userInfo[onTheWire] = true
        return (try? e.encode(v)) ?? Data()
    }

    public static func decode<T: Decodable>(_ t: T.Type, _ d: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.userInfo[onTheWire] = true
        return try? decoder.decode(t, from: d)
    }
}
