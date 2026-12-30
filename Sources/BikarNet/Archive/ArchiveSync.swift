import Foundation

/// An archive server comparing its ledger with others' and pulling what it lacks (docs/ledger.md, "The digest tree").
///
/// A **round** compares with one other archive server, starting at the root of the digest tree:
///
/// 1. Ask for the 16 digests under the root. For each that differs from ours, ask for the 16 under it, and so on
///    down to the leaves (two levels of 16 below the root, then 4,096 leaves).
/// 2. For a leaf that differs, ask for its entries, 40 at a time from a cursor, and compare: get the slots where the
///    other's version is newer (or we have none), and offer the other the ones where ours is.
///
/// Two servers that agree exchange one packet each way. When many parts of the tree differ (a server that's new, or
/// back from a week offline), the round shares them out among up to three servers, a different part each. Rounds
/// follow each other at once while the last one found differences and pulled records, and otherwise come once a
/// minute.
///
/// The puller sets the pace: a few requests out at once (`catchUpWindow`), so many a second (`catchUpPerSecond`),
/// and a get only when its own intake budget has room for the records. Each server it pulls from answers only as fast
/// as its serve budget allows, and says busy when it can't; that server is then left alone for as long as it says,
/// and what was out to it goes back on its list.
///
/// A pure value: it decides what to ask whom, and the node sends and receives (`MeshNode+ArchiveServer`).
struct ArchiveSync {
    enum Ask: Equatable {
        case digests(level: UInt8, node: UInt16)
        case entries(leaf: UInt16, cursor: ArchiveSlot)
        case get([ArchiveSlot])

        /// The link kind it's sent as (and that a busy answer to it names).
        var kind: Wire.LinkKind {
            switch self {
            case .digests: .ledgerDigests
            case .entries: .ledgerEntries
            case .get: .ledgerWant
            }
        }
    }

    struct Flight {
        var peer: Data
        var ask: Ask
        /// When it was sent, or a get last had a record come in answer.
        var at: Double
        /// A get's slots still to come.
        var waiting: Set<ArchiveSlot>
        var tries: Int
    }

    struct Pending {
        var ask: Ask
        var tries = 0
    }

    /// One server pulled from in a round: what's still to ask it (gets first, then entries, then digests, each taken
    /// newest first, so the walk goes deep before it goes wide and its lists stay short). Slots to get gather in
    /// `gather` until there are enough for a whole get (or nothing else is left to ask), so a ledger spread thinly over
    /// many leaves doesn't cost a get for each.
    struct Source {
        var gets: [Pending] = []
        var entries: [Pending] = []
        var digests: [Pending] = []
        var gather: [ArchiveSlot] = []
        var busyUntil: Double = -1e9

        var count: Int { gets.count + entries.count + digests.count + (gather.isEmpty ? 0 : 1) }

        mutating func push(_ p: Pending) {
            switch p.ask {
            case .get: gets.append(p)
            case .entries: entries.append(p)
            case .digests: digests.append(p)
            }
        }
    }

    private(set) var sources: [Data: Source] = [:]
    private var order: [Data] = []
    private var turn = 0
    private(set) var flights: [Flight] = []
    private(set) var running = false
    private(set) var primary: Data?
    /// This round's first server disagreed with us at the root.
    private(set) var differed = false
    /// Records this round pulled in, and all rounds.
    private(set) var pulled = 0
    private(set) var totalPulled = 0
    private(set) var rounds = 0
    private(set) var mostInFlight = 0
    /// Requests sent, in all.
    private(set) var sent = 0
    var nextRound: Double = 0
    private var rate = TokenBucket(rate: 20, burst: 4, now: 0)

    var queued: Int { sources.values.reduce(0) { $0 + $1.count } }
    var sourceKeys: [Data] { order }

    mutating func configure(_ b: ArchiveBudgets, now: Double) {
        rate = TokenBucket(rate: b.catchUpPerSecond, burst: max(1, min(Double(b.catchUpWindow), b.catchUpPerSecond)), now: now)
        nextRound = now + b.firstSync
    }

    /// Starts a round with `peer`: its root first.
    mutating func begin(with peer: Data) {
        running = true
        primary = peer
        differed = false
        pulled = 0
        sources = [:]
        order = []
        flights = []
        add(peer)
        sources[peer]?.push(Pending(ask: .digests(level: 0, node: 0)))
    }

    private mutating func add(_ peer: Data) {
        guard sources[peer] == nil else { return }
        sources[peer] = Source()
        order.append(peer)
    }

    /// The next request to send, if the window, the rate and the servers allow. A get is sent only when `intake` has
    /// room for all its records, and they're taken from it.
    mutating func next(now: Double, window: Int, intake: inout TokenBucket) -> (peer: Data, ask: Ask)? {
        guard running, flights.count < window, !order.isEmpty, rate.available(now: now) >= 1 else { return nil }
        for step in 0..<order.count {
            let key = order[(turn + step) % order.count]
            guard var s = sources[key], s.busyUntil <= now, s.count > 0 else { continue }
            if s.gets.isEmpty, s.entries.isEmpty, s.digests.isEmpty, !s.gather.isEmpty {
                s.gets.append(Pending(ask: .get(s.gather)))
                s.gather = []
            }
            var pick: Pending?
            // (Never more than the budget can hold at once, or a small budget would hold a big get back for ever.)
            if let g = s.gets.last, case .get(let slots) = g.ask, case let cost = min(Double(slots.count), intake.burst),
               intake.available(now: now) >= cost {
                _ = intake.take(cost, now: now)
                pick = s.gets.removeLast()
            } else if !s.entries.isEmpty {
                pick = s.entries.removeLast()
            } else if !s.digests.isEmpty {
                pick = s.digests.removeLast()
            }
            guard let p = pick else { continue }
            sources[key] = s
            _ = rate.take(now: now)
            turn = (turn + step + 1) % order.count
            var waiting: Set<ArchiveSlot> = []
            if case .get(let slots) = p.ask { waiting = Set(slots) }
            flights.append(Flight(peer: key, ask: p.ask, at: now, waiting: waiting, tries: p.tries))
            mostInFlight = max(mostInFlight, flights.count)
            sent += 1
            return (key, p.ask)
        }
        return nil
    }

    /// A peer's 16 digests under a node: ask on down where they differ from ours. Under the root, many differing
    /// parts are shared out with `helpers` (other archive servers), up to `maxSources` in all. False if it answers
    /// nothing we asked.
    @discardableResult
    mutating func answered(level: UInt8, node: UInt16, digests theirs: [ArchiveStore.Digest], from peer: Data, store: ArchiveStore,
                           helpers: [Data], maxSources: Int) -> Bool {
        guard let i = flights.firstIndex(where: { $0.peer == peer && $0.ask == .digests(level: level, node: node) }) else { return false }
        flights.remove(at: i)
        let diff = store.differing(level: Int(level), node: Int(node), theirs: theirs)
        guard !diff.isEmpty, sources[peer] != nil else { return true }
        switch level {
        case 0:
            if peer == primary { differed = true }
            let room = max(0, maxSources - sources.count)
            let extra = diff.count > 1 ? Array(helpers.filter { $0 != peer && sources[$0] == nil }.prefix(room)) : []
            for h in extra { add(h) }
            let crew = [peer] + extra
            for (k, child) in diff.enumerated() { sources[crew[k % crew.count]]?.push(Pending(ask: .digests(level: 1, node: UInt16(child)))) }
        case 1:
            for child in diff { sources[peer]?.push(Pending(ask: .digests(level: 2, node: node * 16 + UInt16(child)))) }
        default:
            for child in diff { sources[peer]?.push(Pending(ask: .entries(leaf: node * 16 + UInt16(child), cursor: .zero))) }
        }
        return true
    }

    /// A page of a peer's entries for a leaf: get what's newer there (in gets of `getSize`; not a version in `refused`,
    /// which this node won't keep), carry on from the page's end if there's more, and return ours that are newer, for
    /// the caller to offer the peer. Nil if it answers nothing we asked.
    mutating func answered(leaf: UInt16, cursor: ArchiveSlot, more: Bool, entries: [ArchiveStore.Entry], from peer: Data,
                           store: ArchiveStore, getSize: Int, refused: [ArchiveSlot: UInt64] = [:]) -> [ArchiveStore.Entry]? {
        guard let i = flights.firstIndex(where: { $0.peer == peer && $0.ask == .entries(leaf: leaf, cursor: cursor) }) else { return nil }
        flights.remove(at: i)
        let page = entries.filter { $0.slot.leaf == Int(leaf) && $0.slot >= cursor }
        // "More" with nothing on the page would ask for the same page for ever.
        let more = more && !page.isEmpty
        var (want, offer) = store.compare(page, leaf: Int(leaf), from: cursor, more: more)
        if !refused.isEmpty {
            let theirs = Dictionary(page.map { ($0.slot, $0.version) }, uniquingKeysWith: max)
            want.removeAll { s in theirs[s].map { refused[s] == $0 } ?? false }
        }
        guard sources[peer] != nil else { return offer }
        if more, let next = page.map(\.slot).max()?.next { sources[peer]?.push(Pending(ask: .entries(leaf: leaf, cursor: next))) }
        let size = max(1, min(getSize, ArchiveWire.maxWant))
        for slot in want {
            sources[peer]?.gather.append(slot)
            if let g = sources[peer]?.gather, g.count >= size {
                sources[peer]?.push(Pending(ask: .get(g)))
                sources[peer]?.gather = []
            }
        }
        return offer
    }

    /// A record came from `peer`: the get it answers is done once all its slots have come. True if it answered one.
    /// `stored`: it was kept, which counts towards the round's progress.
    @discardableResult
    mutating func arrived(_ slot: ArchiveSlot, from peer: Data, now: Double, stored: Bool) -> Bool {
        if stored, running, sources[peer] != nil {
            pulled += 1
            totalPulled += 1
        }
        guard let i = flights.firstIndex(where: { $0.peer == peer && $0.waiting.contains(slot) }) else {
            // A get put back (after a busy answer, say) whose record came anyway: it needn't be asked for again.
            if var s = sources[peer] {
                for k in s.gets.indices.reversed() {
                    guard case .get(let slots) = s.gets[k].ask, slots.contains(slot) else { continue }
                    let left = slots.filter { $0 != slot }
                    if left.isEmpty { s.gets.remove(at: k) } else { s.gets[k].ask = .get(left) }
                    sources[peer] = s
                    break
                }
            }
            return false
        }
        flights[i].waiting.remove(slot)
        flights[i].at = now
        if flights[i].waiting.isEmpty { flights.remove(at: i) }
        return true
    }

    /// The peer said busy to a kind of request: it's left alone until `until`, and what was out to it of that kind goes
    /// back on its list.
    mutating func busy(_ kind: UInt8, from peer: Data, until: Double) {
        guard let was = sources[peer]?.busyUntil else { return }
        sources[peer]?.busyUntil = max(was, until)
        for f in flights where f.peer == peer && f.ask.kind.rawValue == kind { requeue(f) }
        flights.removeAll { $0.peer == peer && $0.ask.kind.rawValue == kind }
    }

    private mutating func requeue(_ f: Flight, again: Bool = false) {
        var ask = f.ask
        if case .get = ask {
            guard !f.waiting.isEmpty else { return }
            ask = .get(f.waiting.sorted())
        }
        sources[f.peer]?.push(Pending(ask: ask, tries: f.tries + (again ? 1 : 0)))
    }

    /// Requests out longer than `timeout` without an answer are asked again (twice at most), then given up: the next
    /// round finds whatever is still missing.
    mutating func expire(now: Double, timeout: Double) {
        let late = flights.filter { now - $0.at > timeout }
        guard !late.isEmpty else { return }
        flights.removeAll { now - $0.at > timeout }
        for f in late where f.tries < 2 { requeue(f, again: true) }
    }

    /// A server went away: nothing more is asked of it this round.
    mutating func drop(_ peer: Data) {
        sources[peer] = nil
        order.removeAll { $0 == peer }
        flights.removeAll { $0.peer == peer }
        if !order.isEmpty { turn %= order.count } else { turn = 0 }
    }

    /// Ends the round once nothing is left to ask or waiting for: the next one at once while catching up (it found
    /// differences and pulled records), otherwise `every` seconds on. True when a round ended.
    mutating func finishIfDone(now: Double, every: Double) -> Bool {
        guard running, flights.isEmpty, queued == 0 else { return false }
        running = false
        rounds += 1
        nextRound = differed && pulled > 0 ? now : now + every
        sources = [:]
        order = []
        turn = 0
        return true
    }
}
