import Foundation

/// What the app tells the network about the ledger (docs/ledger.md): which topics are records, and the subject of
/// each record, which with its writer and topic gives its slot. BikarNet knows nothing of what a record means; the
/// app's rules (`LedgerRules` in BikarCore) check a record's body when they work out its subject, and a nil subject
/// refuses it.
public struct ArchivePolicy: Sendable {
    /// The topics whose items are records.
    public var topics: Set<UInt8>
    /// A record's subject from its topic, body and writer's key; nil if it isn't a record the app accepts (an unknown
    /// shape, a body that doesn't check out). Called for every record offered, heard or loaded, so keep it cheap.
    public var subject: @Sendable (_ topic: UInt8, _ body: Data, _ writer: Data) -> Data?
    /// Writers allowed far more slots than anyone else (`ArchiveLimits.perExempt`): the keys an app trusts to write a
    /// slot per course, map and rider every day (Bikar's tally servers). Asked only when a writer reaches the usual
    /// allowance, so it may look the key up in a set the app keeps current (a gallery that changes while it runs).
    public var exempt: (@Sendable (_ writer: Data) -> Bool)?
    public var limits = ArchiveLimits()
    public var budgets = ArchiveBudgets()

    public init(topics: Set<UInt8>, subject: @escaping @Sendable (_ topic: UInt8, _ body: Data, _ writer: Data) -> Data?) {
        self.topics = topics
        self.subject = subject
    }

    /// A record's slot and what's in it, if it's a record of this policy: a signed item, no bigger than a record may
    /// be, of a ledger topic, with a subject. The signature isn't checked here (it's the costly part, and goes last).
    func open(_ raw: Data) -> (record: ArchiveStore.Record, slot: ArchiveSlot, item: GossipItem)? {
        guard raw.count <= limits.maxRecord, let env = Wire.peek(raw), env.kind == .item, let item = GossipItem(env.payload),
              topics.contains(item.topic), let subject = subject(item.topic, item.body, env.sender) else { return nil }
        return (ArchiveStore.Record(raw: raw, writer: env.sender, topic: item.topic, time: env.time),
                ArchiveSlot(writer: env.sender, topic: item.topic, subject: subject), item)
    }
}

/// How big the ledger may get, and what a record may be.
public struct ArchiveLimits: Sendable {
    /// The largest signed record, in bytes: with its length it fits one link packet with room to spare.
    public var maxRecord = 1_100
    /// A record signed further ahead of our clock than this (seconds) is refused.
    public var maxAhead: Double = 600
    /// The most slots one writer may fill on a server (a rider has a few hundred).
    public var perWriter = 5_000
    /// The most an exempt writer (`ArchivePolicy.exempt`) may fill: a tally server writes one per course, map and
    /// rider with results, and one a day for its chain. Still a bound, so a trusted key gone wrong can't fill the disk.
    public var perExempt = 2_000_000
    /// The most new slots a day a server fills from devices at any one place (an IPv4 address, an IPv6 /48: a home, or a
    /// mobile network's riders), and with records copied from the archive servers
    /// at one that its operator named (`MeshConfig.archivePeers`; any other's count as a device's). Keys cost little to make, so
    /// `perWriter` alone doesn't stop one machine filling a ledger.
    public var newPerSiteDay: Double = 10_000
    public var newPerServerDay: Double = 500_000
    /// The most records, and bytes of them, a server keeps (about 10 million records and 4 GB for a million riders).
    public var maxRecords = 20_000_000
    public var maxBytes = 8_000_000_000
    /// A device's outbox: the most records in all, and of any topic named here (the oldest go first). Bikar keeps the
    /// newest 2,000 race results; older ones are still in the ride's history.
    public var outboxMax = 10_000
    public var outboxPerTopic: [UInt8: Int] = [:]

    public init() {}
}

/// The ledger's budgets and waits (docs/ledger.md, "Who does what"). Every one is a plain number so tests can shrink
/// the waits; an app keeps the defaults.
public struct ArchiveBudgets: Sendable {
    // An archive server taking records in.
    /// Records a second asked for in all, and from any one link; and the most offers waiting their turn.
    public var intakePerSecond: Double = 200
    public var intakePerLink: Double = 20
    public var maxWaitingOffers = 64
    /// Records a link may have been asked for and not sent: past that its offers aren't taken up. Each it sends pays for
    /// two, and one is forgiven every ten seconds (packets do get lost).
    public var unansweredPerLink: Double = 80
    public var forgivenPerSecond: Double = 0.1

    // An archive server answering others' requests.
    /// Packets a second sent in answer to digests, entries and gets, in all and to any one link.
    public var servePerSecond: Double = 100
    public var servePerLink: Double = 20

    // A device offering its records.
    /// Records in one offer.
    public var offerSize = 40
    /// Packets a second a device sends records at (and asks for tally records at).
    public var clientPacketsPerSecond: Double = 5
    /// How long after linking to an archive server (or writing a record while linked) a device waits before offering,
    /// at random in this range: thousands finishing a race don't all offer at once.
    public var offerWait: ClosedRange<Double> = 10...90
    /// A busy server's wait is stretched by a random factor in this range, so those told the same don't come back
    /// together.
    public var busyStretch: ClosedRange<Double> = 1...1.5
    /// Seconds between one offer to a server and the next, while there's more to offer it.
    public var offerGap: Double = 5
    /// A record offered to a server that didn't take it is offered to it again after this many seconds.
    public var reofferAfter: Double = 120
    /// A record taken by this many servers isn't offered again; nor one taken by one, `settleAlone` seconds ago.
    public var settleCopies = 2
    public var settleAlone: Double = 7 * 86_400
    /// Seconds to wait for an answer to a fetch before asking again (three times at most).
    public var fetchTimeout: Double = 10

    // Archive servers copying each other.
    /// Seconds between telling other archive servers what's new, and the most packets of it each time.
    public var inventoryEvery: Double = 5
    public var inventoryPackets = 25
    /// Seconds between comparing the ledger with another archive server, and before the first comparison.
    public var antiEntropyEvery: Double = 60
    public var firstSync: Double = 5
    /// Catching up: requests out at once, requests a second, servers pulled from at once, and slots in one get.
    public var catchUpWindow = 4
    public var catchUpPerSecond: Double = 20
    public var catchUpSources = 3
    public var getSize = 16
    /// Seconds without an answer before a request is made again (twice at most).
    public var requestTimeout: Double = 5
    /// Seconds a want stays open: records that come later than this are ignored.
    public var awaitFor: Double = 120

    public init() {}
}

/// What the ledger is doing on this node, for the apps' screens (`MeshSnapshot.archive`).
public struct ArchiveStatus: Sendable, Equatable {
    /// The node keeps a ledger or an outbox (`MeshConfig.archive`), and is an archive server (`MeshConfig.archives`).
    public var enabled = false
    public var server = false
    /// Records held: a server's ledger, or a device's outbox; and their bytes.
    public var stored = 0
    public var bytes = 0
    /// A device's outbox: records still to be taken by two servers, and records that have been.
    public var outboxPending = 0
    public var outboxDelivered = 0
    /// Linked archive servers.
    public var archivePeers = 0
    /// A server: offers waiting their turn.
    public var waitingOffers = 0
    /// Records taken in from others (offered, heard as gossip, pulled), and refused (forged, too big, dated ahead, no
    /// subject, over a writer's allowance).
    public var received = 0
    public var refused = 0
    /// Records asked for (by want), and packets of records sent in answer to others' requests.
    public var wanted = 0
    public var served = 0
    /// Comparing with or catching up from other archive servers: whether a round is on, from how many, requests
    /// waiting and out, records pulled in all, rounds finished, and the most requests that were ever out at once.
    public var syncing = false
    public var syncSources = 0
    public var syncQueued = 0
    public var syncInFlight = 0
    public var syncPulled = 0
    public var syncRounds = 0
    public var syncMostInFlight = 0
    /// Busy answers sent and received.
    public var busySent = 0
    public var busyReceived = 0
    /// The ledger's files couldn't be written (it carries on in memory).
    public var diskError = false
    /// The log's size on disk (it holds old versions until it's rewritten), records held by topic, and how many
    /// writers they're from: for a server's screens.
    public var diskBytes = 0
    public var byTopic: [UInt8: Int] = [:]
    public var writers = 0

    public init() {}
}

/// What the ledger tells the app (`MeshNode.onArchive`).
public enum ArchiveEvent: Sendable {
    /// A record arrived and checked out: on a server, kept (new, or newer than what it held); on a device, one it
    /// asked for (`MeshNode.fetch`). `raw` is the signed record, for keeping or handing on.
    case archived(raw: Data, item: GossipItem, writer: Data, time: UInt64)
    /// An archive server took records of ours (by id).
    case delivered(ids: [Data], by: Data)
}
