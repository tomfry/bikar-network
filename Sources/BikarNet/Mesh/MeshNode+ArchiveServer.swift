import Foundation

// An archive server (docs/ledger.md, "Who does what").
//
// - **Intake.** An offer (slots and versions, from a device or another server) is answered at once with what's
//   already held: an ack for the same version, and an offer back of a newer one. What it lacks waits its turn, and is
//   asked for (want) only as fast as the intake budget allows: so many records a second in all, and from any one link.
//   With too many offers waiting (in all, or from one place), an offer is told busy, with a wait worked out from the
//   queue. So is one from a link that hasn't sent what it was asked for before.
// - **Serving.** Requests (digests, a leaf's entries, wants) are answered only as fast as the serve budget allows, in
//   packets a second in all and to any one link. Beyond it, the rest of the answer is busy.
// - **News.** Every few seconds, the slots newly kept go to the other linked archive servers as offers, and they ask
//   for what they lack.
// - **Comparing and catching up** (`ArchiveSync`): once a minute with one other archive server, by the digest tree,
//   and back to back while catching up, at this server's own pace.
extension MeshNode {
    // MARK: Intake

    /// An offer: ack and answer at once what's held; queue what isn't (or say busy).
    func receiveOffer(_ list: [ArchiveStore.Entry], from key: Data, now: Double) {
        var acks: [Data] = [], newer: [ArchiveStore.Entry] = [], lack: [ArchiveSlot: UInt64] = [:]
        for e in list {
            if let r = archive.store.record(at: e.slot) {
                if r.time == e.version {
                    acks.append(r.id)
                } else if r.time > e.version {
                    newer.append(ArchiveStore.Entry(slot: e.slot, version: r.time))
                } else {
                    lack[e.slot] = e.version
                }
            } else if archive.refused[e.slot] != e.version, archive.awaiting[key]?[e.slot] == nil {
                lack[e.slot] = e.version
            }
            if lack[e.slot] != nil { archive.expected[e.slot] = e.version }
        }
        let device = peers[key]?.archives == false
        if device, !acks.isEmpty { sendLedger(.ledgerAck, ArchiveWire.ack(acks), to: key) }
        // They hold an older version: tell them of ours (a server asks for it; a device knows its record is superseded).
        if !newer.isEmpty { sendLedger(.ledgerOffer, ArchiveWire.offer(newer), to: key) }
        guard !lack.isEmpty else { return }
        // Its place has filled its day's slots: it keeps its records, and offers them again later. (Newer versions of
        // records held are always taken.)
        if !hasDayLeft(key, now: now) {
            lack = lack.filter { archive.store.record(at: $0.key) != nil }
            if lack.isEmpty { return sendBusy(.ledgerOffer, seconds: 3600, to: key) }
        }
        guard archive.offerCredit.peek(key, now: now) else { return sendBusy(.ledgerOffer, seconds: 60, to: key) }
        if let i = archive.waiting.firstIndex(where: { $0.from == key }) {
            // One offer waiting per link: a later one joins it.
            var w = archive.waiting[i]
            for (s, v) in lack where w.versions[s] == nil && w.slots.count < 4 * ArchiveWire.maxOffer {
                w.slots.append(s)
                w.versions[s] = v
            }
            for (s, v) in lack where (w.versions[s] ?? 0) < v { w.versions[s] = v }
            archive.waiting[i] = w
            return
        }
        let most = archive.budgets.maxWaitingOffers, here = place(of: key)
        guard archive.waiting.count < most, archive.waiting.filter({ place(of: $0.from) == here }).count < max(most / 4, 1) else {
            sendBusy(.ledgerOffer, seconds: intakeWait(), to: key)
            return
        }
        archive.waiting.append(ArchiveRun.Waiting(from: key, slots: lack.keys.sorted(), versions: lack))
    }

    /// How long a busy server asks to be left: long enough for what's waiting to be taken in, and a second more.
    func intakeWait() -> Double {
        let queued = archive.waiting.reduce(0) { $0 + $1.slots.count }
        return (Double(queued) / max(archive.budgets.intakePerSecond, 0.1)).rounded(.up) + 1
    }

    /// Asks for what's waiting, as far as the intake budget goes: in turn, so many a second from each link.
    func intakeTick(_ now: Double) {
        var i = 0
        while i < archive.waiting.count {
            var w = archive.waiting[i]
            guard peers[w.from]?.linked == true else {
                archive.waiting.remove(at: i)
                continue
            }
            var asked: [ArchiveSlot] = [], outOfBudget = false
            var k = 0
            while k < w.slots.count, asked.count < ArchiveWire.maxWant {
                let s = w.slots[k]
                // Arrived some other way meanwhile.
                if let r = archive.store.record(at: s), r.time >= (w.versions[s] ?? 0) {
                    k += 1
                    continue
                }
                guard archive.intakeLink.peek(w.from, now: now) else { break }
                // It hasn't sent what it was asked for: its place goes to another, and it can offer the rest again.
                guard archive.offerCredit.peek(w.from, now: now) else {
                    k = w.slots.count
                    break
                }
                guard archive.intake.take(now: now) else {
                    outOfBudget = true
                    break
                }
                _ = archive.intakeLink.take(w.from, now: now)
                _ = archive.offerCredit.take(w.from, now: now)
                asked.append(s)
                k += 1
            }
            w.slots.removeFirst(k)
            want(asked, from: w.from, now: now)
            if w.slots.isEmpty {
                archive.waiting.remove(at: i)
            } else {
                archive.waiting[i] = w
                i += 1
            }
            if outOfBudget { return }
        }
    }

    /// A ledger topic heard as gossip (its signature checked, `receiveGossip`): kept too, if it's new to us and the
    /// intake budget has room (otherwise its writer offers it later). Only a peer's whose card we've seen: a key costs
    /// nothing to sign with, but one that greets has done its proof of work.
    func archiveHeard(_ raw: Data, from key: Data) {
        guard let policy = archive.policy, let (record, slot, item) = policy.open(raw) else { return }
        guard archive.store.record(at: slot).map({ record.isNewer(than: $0) }) ?? true, archive.refused[slot] != record.time else { return }
        guard Double(record.time) / 1000 <= wall() + policy.limits.maxAhead else {
            archive.stats.refused += 1
            return
        }
        guard peers[record.writer]?.card != nil else { return }
        let now = clock(), isNew = archive.store.record(at: slot) == nil
        guard !isNew || hasDayLeft(record.writer, now: now), archive.intake.take(now: now) else { return }
        if isNew { chargeDay(record.writer, now: now) }
        keep(record, at: slot, item: item, from: key)
    }

    // MARK: Serving

    /// A packet of answer out of the serve budget, in all and for this link.
    private func takeServe(_ key: Data, now: Double) -> Bool {
        guard archive.serveLink.peek(key, now: now), archive.serve.available(now: now) >= 1 else { return false }
        _ = archive.serve.take(now: now)
        _ = archive.serveLink.take(key, now: now)
        return true
    }

    /// A want (a get): the records held in those slots, packed into as few packets as they fit, as far as the serve
    /// budget goes. What's left is answered busy.
    func serveWant(_ slots: [ArchiveSlot], from key: Data, now: Double) {
        var rest = slots.compactMap { archive.store.record(at: $0)?.raw }[...]
        while !rest.isEmpty {
            guard takeServe(key, now: now) else {
                let packets = Double(rest.count) / 2
                sendBusy(.ledgerWant, seconds: packets / max(archive.budgets.servePerLink, 0.1), to: key)
                return
            }
            let (data, used) = ArchiveWire.records(Array(rest))
            guard used > 0 else { return }
            if data.first != 0 {
                sendLedger(.ledgerRecords, data, to: key)
                archive.stats.served += 1
            }
            rest = rest.dropFirst(used)
        }
    }

    func serveDigests(level: UInt8, node: UInt16, to key: Data, now: Double) {
        guard let digests = archive.store.digests(level: Int(level), node: Int(node)) else { return }
        guard takeServe(key, now: now) else { return sendBusy(.ledgerDigests, seconds: 1, to: key) }
        sendLedger(.ledgerDigests, ArchiveWire.digests(.answer(level: level, node: node, digests: digests)), to: key)
        archive.stats.served += 1
    }

    func serveEntries(leaf: UInt16, cursor: ArchiveSlot, to key: Data, now: Double) {
        guard takeServe(key, now: now) else { return sendBusy(.ledgerEntries, seconds: 1, to: key) }
        let (list, more) = archive.store.entries(leaf: Int(leaf), from: cursor, limit: ArchiveWire.maxEntries)
        sendLedger(.ledgerEntries, ArchiveWire.entries(.answer(leaf: leaf, cursor: cursor, more: more, entries: list)), to: key)
        archive.stats.served += 1
    }

    // MARK: News for other archive servers

    /// Every few seconds: what's new goes to each other linked archive server (but not back to the one it came from),
    /// as much as a few dozen packets carry. The rest is found by comparing the digest tree.
    func inventoryTick(_ now: Double) {
        guard now - archive.lastInventory >= archive.budgets.inventoryEvery else { return }
        archive.lastInventory = now
        guard !archive.fresh.isEmpty else { return }
        let fresh = archive.fresh
        archive.fresh = [:]
        for key in linkedArchives where !isBusy(key, .ledgerOffer, now: now) {
            let list = fresh.filter { $0.value.from != key }.map { ArchiveStore.Entry(slot: $0.key, version: $0.value.version) }.sorted { $0.slot < $1.slot }
            sendOffers(list, to: key)
        }
    }

    /// Offers in packets, as many as the news may carry.
    private func sendOffers(_ list: [ArchiveStore.Entry], to key: Data) {
        var start = 0, packets = 0
        while start < list.count, packets < archive.budgets.inventoryPackets {
            let chunk = Array(list[start ..< min(start + ArchiveWire.maxOffer, list.count)])
            sendLedger(.ledgerOffer, ArchiveWire.offer(chunk), to: key)
            start += chunk.count
            packets += 1
        }
    }

    // MARK: Comparing and catching up

    func syncTick(_ now: Double) {
        let b = archive.budgets
        let servers = linkedArchives.sorted { $0.lexicographicallyPrecedes($1) }
        for gone in archive.sync.sourceKeys where !servers.contains(gone) { archive.sync.drop(gone) }
        if !archive.sync.running {
            guard now >= archive.sync.nextRound, !servers.isEmpty else { return }
            // One archive server each round, in turn.
            let free = servers.filter { !isBusy($0, .ledgerDigests, now: now) }
            guard !free.isEmpty else { return }
            archive.sync.begin(with: free[archive.sync.rounds % free.count])
        }
        archive.sync.expire(now: now, timeout: b.requestTimeout)
        while let (peer, ask) = archive.sync.next(now: now, window: b.catchUpWindow, intake: &archive.intake) {
            switch ask {
            case .digests(let level, let node):
                sendLedger(.ledgerDigests, ArchiveWire.digests(.ask(level: level, node: node)), to: peer)
            case .entries(let leaf, let cursor):
                sendLedger(.ledgerEntries, ArchiveWire.entries(.ask(leaf: leaf, cursor: cursor)), to: peer)
            case .get(let slots):
                want(slots, from: peer, now: now)
            }
        }
        _ = archive.sync.finishIfDone(now: now, every: b.antiEntropyEvery)
    }

    func syncDigests(level: UInt8, node: UInt16, digests: [ArchiveStore.Digest], from key: Data) {
        let now = clock()
        let helpers = linkedArchives.filter { $0 != key && !isBusy($0, .ledgerDigests, now: now) }.shuffled()
        archive.sync.answered(level: level, node: node, digests: digests, from: key, store: archive.store, helpers: helpers,
                              maxSources: archive.budgets.catchUpSources)
    }

    func syncEntries(leaf: UInt16, cursor: ArchiveSlot, more: Bool, entries: [ArchiveStore.Entry], from key: Data) {
        guard let offer = archive.sync.answered(leaf: leaf, cursor: cursor, more: more, entries: entries, from: key, store: archive.store,
                                                getSize: archive.budgets.getSize, refused: archive.refused) else { return }
        // The versions it holds of what's asked of it.
        for e in entries where (archive.store.record(at: e.slot)?.time ?? 0) < e.version && archive.refused[e.slot] != e.version {
            archive.expected[e.slot] = e.version
        }
        // Ours that are newer, or that they lack: offered, and they ask for them at their own pace.
        if !offer.isEmpty, !isBusy(key, .ledgerOffer, now: clock()) { sendOffers(offer, to: key) }
    }
}
