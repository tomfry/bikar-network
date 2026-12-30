import Foundation

// The ledger: records kept for good (docs/ledger.md).
//
// A record is a signed item of one of the ledger's topics (`ArchivePolicy`), and fills a slot: a writer's one for a
// subject (a course, a map, a race). A newer record replaces the older in its slot. Two kinds of node take part:
//
// - A **device** (`archive` set, `archives` off) keeps its own records in an outbox, on disk, and offers them to the
//   archive servers it links to (`+ArchiveClient`): after a random wait, a few dozen slots and versions at a time,
//   then the records the server asks for, a few packets a second. A server's ack marks a record taken; one taken by
//   two servers (or one, for a week) isn't offered again until a newer one replaces it. Nothing waits for any of
//   this: with no server about, records simply stay in the outbox.
// - An **archive server** (`archives` on) keeps every valid record it's offered or hears as gossip, the newest of
//   each slot, on disk and in memory, and copies other archive servers' (`+ArchiveServer`): what's new every few
//   seconds, the digest tree once a minute, and catching up at its own pace after time away.
//
// Nobody can be overloaded. A server takes records in only as fast as its intake budget, answers requests only as
// fast as its serve budget, and says busy (with how long to wait) beyond either. Nor can one machine fill a ledger with
// records of keys it made up: a device's records are its own, each place fills only so many new slots a day, and a full
// ledger lets go strangers' records before those of riders it has met (`known`). Busy is an honest answer and never
// held against anyone; a malformed packet or a forged record is, as elsewhere (`+Guard`).
//
// The ledger's link messages (`ArchiveWire`) go only to peers whose greeting says they understand them, so older
// versions never see one.
extension MeshNode {
    // MARK: For the app

    /// A record's slot (16 bytes): where it lives in the ledger. The app works out the subject (the same way its
    /// `ArchivePolicy.subject` does) to fetch the records it wants to show.
    public static func slot(writer: Data, topic: UInt8, subject: Data) -> Data { ArchiveSlot(writer: writer, topic: topic, subject: subject).data }

    /// Signs an item as this node and keeps it as a record: a device puts it in its outbox (it replaces the older
    /// record in its slot, and goes to archive servers when there are some), an archive server in its ledger.
    /// Returns the signed record, nil if it isn't one (no ledger, not a ledger topic, no subject, too big). Hand the
    /// same bytes on as gossip (`forward`) where the topic is gossiped too, so the record and the message are one.
    public func record(_ item: GossipItem) -> Data? {
        guard let policy = config.archive, policy.topics.contains(item.topic), item.body.count <= policy.limits.maxRecord,
              policy.subject(item.topic, item.body, identity.publicKey) != nil else { return nil }
        let raw = Self.sign(item, identity: identity, time: wallMs)
        guard raw.count <= policy.limits.maxRecord else { return nil }
        queue.async { self.keepOwn(raw) }
        return raw
    }

    /// Keeps a record this node signed earlier (a rating signed offline, say) exactly as it is: in a device's outbox, or
    /// a server's ledger, so the record and the gossip it was sent as are one signature. False if it isn't one: not
    /// an item this node signed, no ledger, not a ledger topic, no subject, too big, or a signature that fails.
    @discardableResult
    public func keep(signed raw: Data) -> Bool {
        guard let policy = config.archive, let (record, _, _) = policy.open(raw), record.writer == identity.publicKey,
              let env = Wire.peek(raw), Wire.verify(env) else { return false }
        queue.async { self.keepOwn(raw) }
        return true
    }

    /// The slot and version of every record this node holds (on a device, its own records in the outbox): what the app
    /// compares with what it means to have recorded. `done` is called on the node's queue.
    public func archivedEntries(_ done: @escaping @Sendable ([ArchiveStore.Entry]) -> Void) {
        queue.async {
            let store = self.archive.store
            done(self.archive.started ? store.slots.compactMap { s in store.record(at: s).map { ArchiveStore.Entry(slot: s, version: $0.time) } } : [])
        }
    }

    /// Asks for the records in these slots (`slot`): a tally server's totals, say. Each arrives as an `.archived`
    /// event; one this node already holds is reported at once, and the rest are asked of linked archive servers
    /// (when there are some), three times at most.
    public func fetch(slots: [Data]) {
        let list = slots.compactMap(ArchiveSlot.init)
        queue.async { self.fetchOnQueue(list) }
    }

    /// Every record this node holds (a server's ledger, a device's outbox), as signed, in no particular order: what a
    /// tally server adds up. `done` is called on the node's queue, so hand anything slow to another queue.
    public func archivedRecords(_ done: @escaping @Sendable ([Data]) -> Void) {
        queue.async { done(self.archive.started ? self.archive.store.records.map(\.raw) : []) }
    }

    /// What the ledger is doing (also in `snapshot().archive`), as of the last snapshot.
    public var archiveStatus: ArchiveStatus { snapshot().archive }

    // MARK: Starting and stopping

    /// Loads the ledger or outbox from disk (each record checked again, as if it had just arrived) when the node starts.
    func archiveStart() {
        let early = archive.early
        guard let policy = config.archive else {
            archive = ArchiveRun()
            return
        }
        let run = ArchiveRun(policy: policy, server: config.archives, now: startedAt)
        archive = run
        if run.server {
            run.store.maxPerWriter = policy.limits.perWriter
            run.store.maxPerExempt = policy.limits.perExempt
            run.store.exempt = policy.exempt
            run.store.maxRecords = policy.limits.maxRecords
            run.store.maxBytes = policy.limits.maxBytes
        } else {
            run.store.tracksDeliveries = true
        }
        if let base = config.archiveDirectory {
            do { run.log = try ArchiveLog(base: base, network: config.network) } catch { run.stats.diskError = true }
        }
        if let log = run.log {
            if run.server { run.known = log.loadKnown() }
            for raw in log.load() {
                if let e = ArchiveLog.gone(raw) {
                    if run.store.record(at: e.slot)?.time == e.version { run.store.remove(e.slot) }
                    continue
                }
                guard let (record, slot, _) = policy.open(raw), run.server || record.writer == identity.publicKey,
                      let env = Wire.peek(raw), Wire.verify(env) else { continue }
                run.store.insert(record, at: slot)
            }
            if !run.server {
                trimOutbox()
                for d in log.loadAcks() { run.store.restore(d.delivery, slot: d.slot, id: d.id) }
            }
            compactIfNeeded()
        }
        run.started = true
        for raw in early { keepOwn(raw) }
    }

    /// Makes everything safe on disk when the node stops.
    func archiveStop() {
        guard archive.started else { return }
        if archive.isDevice { saveAcks() }
        archive.log?.close()
    }

    // MARK: Every tick

    func archiveTick(_ now: Double) {
        guard archive.started else { return }
        if archive.server {
            intakeTick(now)
            inventoryTick(now)
            syncTick(now)
        } else {
            clientTick(now)
        }
        fetchTick(now)
        if now - archive.lastTidy > 10 {
            archive.lastTidy = now
            archiveTidy(now)
        }
        if now - archive.lastFlush > 5 {
            archive.lastFlush = now
            archive.log?.flush()
            if archive.isDevice, archive.acksDirty { saveAcks() }
        }
    }

    private func archiveTidy(_ now: Double) {
        if archive.server { noteRiders(now) }
        let keep = archive.budgets.awaitFor
        archive.awaiting = archive.awaiting.compactMapValues { asked in
            let live = asked.filter { now - $0.value < keep }
            return live.isEmpty ? nil : live
        }
        archive.busyFrom = archive.busyFrom.compactMapValues { kinds in
            let live = kinds.filter { $0.value > now }
            return live.isEmpty ? nil : live
        }
        for key in archive.awaiting.keys where peers[key]?.linked != true { archive.awaiting[key] = nil }
        if archive.refused.count > max(20_000, archive.store.maxRecords / 20) { archive.refused = [:] }
        if archive.expected.count > 50_000 { archive.expected = [:] }
    }

    /// Riders this server has met: linked to it, and out on a road, for five minutes. Their records come before those of
    /// keys it has only ever seen on records (`ArchiveStore.makeRoom`).
    private func noteRiders(_ now: Double) {
        let met = linkedPeers.filter { $0.role == .peer && $0.channel > 0 && now - $0.linkedAt >= 300 && !archive.known.contains($0.key) }.map(\.key)
        guard !met.isEmpty, archive.known.count < 2_000_000 else { return }
        archive.known.formUnion(met)
        archive.log?.appendKnown(met)
    }

    // MARK: How much is taken from where

    /// Where a peer's records come from, for its day's allowance (a peer behind a relay counts as the relay's place).
    func place(of key: Data) -> Endpoint? {
        guard let p = peers[key] else { return nil }
        return (p.relay.flatMap { peers[$0] }?.endpoint ?? p.endpoint)?.area
    }

    /// An archive server the operator named (`MeshConfig.archivePeers`): its greeting's word alone gets it no more than a
    /// device.
    private func isTrustedArchive(_ key: Data) -> Bool { peers[key]?.archives == true && config.archivePeers.contains(key) }

    /// Whether a record for a slot that's empty may be taken from a peer, as far as its place's day goes.
    func hasDayLeft(_ key: Data, now: Double) -> Bool {
        guard let site = place(of: key) else { return true }
        return isTrustedArchive(key) ? archive.newFromServers.peek(site, now: now) : archive.newFromSite.peek(site, now: now)
    }

    func chargeDay(_ key: Data, now: Double) {
        guard let site = place(of: key) else { return }
        if isTrustedArchive(key) { _ = archive.newFromServers.take(site, now: now) } else { _ = archive.newFromSite.take(site, now: now) }
    }

    // MARK: Sending

    /// Sends a ledger message to a linked peer whose greeting says it understands them. False if it doesn't.
    @discardableResult
    func sendLedger(_ kind: Wire.LinkKind, _ payload: Data, to key: Data) -> Bool {
        guard let p = peers[key], p.linked, p.archives || p.ledgerClient else { return false }
        return sendLink(kind, payload, to: key)
    }

    /// "Not now": the request of `kind` can be made again in `seconds`.
    func sendBusy(_ kind: Wire.LinkKind, seconds: Double, to key: Data) {
        let s = seconds.isFinite ? min(max(seconds.rounded(.up), 1), 3600) : 60
        if sendLedger(.ledgerBusy, ArchiveWire.busy(answering: kind, seconds: UInt16(s)), to: key) { archive.stats.busySent += 1 }
    }

    /// Whether a peer has told us it's busy for a kind of request, and not yet said how long is up.
    func isBusy(_ key: Data, _ kind: Wire.LinkKind, now: Double) -> Bool { (archive.busyFrom[key]?[kind.rawValue] ?? 0) > now }

    /// Asks a peer for records, noting what's open: only records asked for are taken from it.
    func want(_ slots: [ArchiveSlot], from key: Data, now: Double) {
        guard !slots.isEmpty else { return }
        for s in slots { archive.awaiting[key, default: [:]][s] = now }
        archive.stats.wanted += slots.count
        sendLedger(.ledgerWant, ArchiveWire.want(slots), to: key)
    }

    var linkedArchives: [Data] { linkedKeys.filter { peers[$0]?.archives == true } }

    // MARK: Receiving

    /// A ledger message from a linked peer that speaks them (`admitLinkPacket` has checked). A malformed one is held
    /// against the sender, as a malformed item is: no honest node sends one.
    func receiveLedger(_ kind: Wire.LinkKind, _ payload: Data, from key: Data) {
        guard archive.started, let p = peers[key], p.archives || p.ledgerClient else { return }
        let now = clock()
        let server = archive.server
        switch kind {
        case .ledgerOffer:
            guard let list = ArchiveWire.readOffer(payload) else { return penalise(key, 10, now: now) }
            if server { receiveOffer(list, from: key, now: now) } else if p.archives { receiveHeldOffer(list, from: key) }
        case .ledgerWant:
            guard let slots = ArchiveWire.readWant(payload) else { return penalise(key, 10, now: now) }
            if server { serveWant(slots, from: key, now: now) } else if p.archives { answerWant(slots, from: key) }
        case .ledgerRecords:
            guard let raws = ArchiveWire.readRecords(payload) else { return penalise(key, 10, now: now) }
            receiveRecords(raws, from: key, now: now)
        case .ledgerAck:
            guard let ids = ArchiveWire.readAck(payload) else { return penalise(key, 10, now: now) }
            if !server, p.archives { receiveAck(ids, from: key) }
        case .ledgerDigests:
            guard let d = ArchiveWire.readDigests(payload) else { return penalise(key, 10, now: now) }
            guard server else { return }
            switch d {
            case .ask(let level, let node): serveDigests(level: level, node: node, to: key, now: now)
            case .answer(let level, let node, let digests): syncDigests(level: level, node: node, digests: digests, from: key)
            }
        case .ledgerEntries:
            guard let e = ArchiveWire.readEntries(payload) else { return penalise(key, 10, now: now) }
            guard server else { return }
            switch e {
            case .ask(let leaf, let cursor): serveEntries(leaf: leaf, cursor: cursor, to: key, now: now)
            case .answer(let leaf, let cursor, let more, let entries): syncEntries(leaf: leaf, cursor: cursor, more: more, entries: entries, from: key)
            }
        case .ledgerBusy:
            guard let b = ArchiveWire.readBusy(payload) else { return penalise(key, 10, now: now) }
            receiveBusy(kind: b.kind, seconds: b.seconds, from: key, now: now)
        default:
            return
        }
    }

    /// Records from a peer: only ones we asked it for are looked at, and each is checked before it's kept (its size,
    /// its subject, its date, its signature). A server keeps them and acks a device's; a device hands the app the ones
    /// it fetched.
    func receiveRecords(_ raws: [Data], from key: Data, now: Double) {
        guard let policy = archive.policy else { return }
        var acks: [Data] = []
        for raw in raws {
            // Bigger than any record may be: no honest node sends one.
            guard raw.count <= policy.limits.maxRecord else {
                archive.stats.refused += 1
                penalise(key, 10, now: now)
                if peers[key] == nil { return }
                continue
            }
            // Not a record the app takes (a version that knows other topics, say, or one whose rules are stricter):
            // dropped, not held against anyone, and not asked for again.
            guard let (record, slot, item) = policy.open(raw) else {
                archive.stats.refused += 1
                if archive.server { refuseUnopened(raw, from: key, now: now) }
                continue
            }
            guard archive.awaiting[key]?.removeValue(forKey: slot) != nil else { continue }
            archive.expected[slot] = nil
            // A device sends only its own records.
            guard !archive.server || peers[key]?.archives == true || record.writer == key else {
                archive.stats.refused += 1
                continue
            }
            guard Double(record.time) / 1000 <= wall() + policy.limits.maxAhead else {
                archive.stats.refused += 1
                continue
            }
            guard let env = Wire.peek(raw), Wire.verify(env) else {
                archive.stats.refused += 1
                penalise(key, 50, now: now)
                if peers[key] == nil { return }
                continue
            }
            if archive.server { archive.offerCredit.refund(key, 2, now: now) }
            let fetched = archive.fetches.removeValue(forKey: slot) != nil
            if archive.server {
                let isNew = archive.store.record(at: slot) == nil
                if isNew, !hasDayLeft(key, now: now) {
                    // That place has filled its day's slots. Another server there isn't compared with for a while either.
                    archive.stats.refused += 1
                    archive.sync.arrived(slot, from: key, now: now, stored: false)
                    if peers[key]?.archives == true {
                        archive.busyFrom[key, default: [:]][Wire.LinkKind.ledgerDigests.rawValue] = now + 3600
                        archive.sync.drop(key)
                    }
                    continue
                }
                if isNew { chargeDay(key, now: now) }
                let outcome = keep(record, at: slot, item: item, from: key)
                archive.sync.arrived(slot, from: key, now: now, stored: outcome.isStored)
                // Kept, or already held at this version or newer: either way the device needn't send it again.
                if outcome.isStored || outcome == .held { acks.append(record.id) }
            } else if fetched {
                // A device keeps nobody else's records: it hands the app the ones it asked for.
                onArchive?(.archived(raw: raw, item: item, writer: record.writer, time: record.time))
            }
        }
        // Only a device needs to know its records were taken.
        if !acks.isEmpty, peers[key]?.archives == false { sendLedger(.ledgerAck, ArchiveWire.ack(acks), to: key) }
    }

    /// The peer is busy for a kind of request: leave it alone that long (stretched a little at random, so those told
    /// the same don't all come back at once), and put back what was waiting on it.
    private func receiveBusy(kind: UInt8, seconds: UInt16, from key: Data, now: Double) {
        archive.stats.busyReceived += 1
        let until = now + Double(seconds) * Double.random(in: archive.budgets.busyStretch)
        archive.busyFrom[key, default: [:]][kind] = until
        if kind == Wire.LinkKind.ledgerWant.rawValue {
            for (s, f) in archive.fetches where f.asked == key { archive.fetches[s] = ArchiveRun.Fetch(tries: f.tries, asked: nil, at: until) }
        }
        if archive.server {
            archive.sync.busy(kind, from: key, until: until)
        } else if kind == Wire.LinkKind.ledgerOffer.rawValue {
            offeredBusy(key, until: until)
        }
    }

    /// A record asked of `key` that this node can't file (no subject by its rules: a topic it doesn't know, or a body
    /// its rules refuse). Without a subject it has no slot, so it's matched to the slot asked for by its writer's time
    /// (the version the peer said it holds there), and that version is refused: no offer of it, and no comparison
    /// with a server that holds it, asks for it again.
    private func refuseUnopened(_ raw: Data, from key: Data, now: Double) {
        guard let asked = archive.awaiting[key], let env = Wire.peek(raw), env.kind == .item else { return }
        let matches = asked.keys.filter { archive.expected[$0] == env.time }
        guard matches.count == 1, let slot = matches.first, Wire.verify(env) else { return }
        archive.awaiting[key]?[slot] = nil
        archive.expected[slot] = nil
        archive.refused[slot] = env.time
        archive.offerCredit.refund(key, 2, now: now)
        archive.sync.arrived(slot, from: key, now: now, stored: false)
    }

    // MARK: Keeping

    /// Keeps a checked record in a server's ledger: on disk, in the next news for other archive servers (unless
    /// `news` is off), and told to the app. `from`: the peer it came from (nil: written or loaded here).
    @discardableResult
    func keep(_ record: ArchiveStore.Record, at slot: ArchiveSlot, item: GossipItem, from: Data?, news: Bool = true) -> ArchiveStore.Outcome {
        var outcome = archive.store.insert(record, at: slot)
        if outcome == .full, makeRoom(for: record.writer) { outcome = archive.store.insert(record, at: slot) }
        switch outcome {
        case .stored:
            archive.log?.append(record.raw)
            compactIfNeeded()
            if news { archive.noteFresh(ArchiveStore.Entry(slot: slot, version: record.time), from: from) }
            if from != nil { archive.stats.received += 1 }
            onArchive?(.archived(raw: record.raw, item: item, writer: record.writer, time: record.time))
        case .writerFull, .full:
            archive.refused[slot] = record.time
            archive.stats.refused += 1
        case .held:
            break
        }
        return outcome
    }

    /// Makes room in a full ledger for a writer's record (`ArchiveStore.makeRoom`), remembering what goes, so that it
    /// isn't copied back from a server that still has it. It means going through the whole ledger, so when there's nothing
    /// to let go it isn't tried again for ten minutes.
    private func makeRoom(for writer: Data) -> Bool {
        let now = clock(), isKnown = archive.known.contains(writer)
        guard now >= (isKnown ? archive.nextRoomForKnown : archive.nextRoom) else { return false }
        let gone = archive.store.makeRoom(for: writer) { archive.known.contains($0) }
        guard !gone.isEmpty else {
            if isKnown { archive.nextRoomForKnown = now + 600 } else { archive.nextRoom = now + 600 }
            return false
        }
        for e in gone {
            archive.refused[e.slot] = e.version
            archive.log?.appendGone(e)
        }
        return true
    }

    /// One of this node's own records (`record`).
    func keepOwn(_ raw: Data) {
        guard archive.started else {
            if archive.early.count < 1000 { archive.early.append(raw) }
            return
        }
        guard let policy = archive.policy, let (record, slot, item) = policy.open(raw) else { return }
        if archive.server {
            keep(record, at: slot, item: item, from: nil)
            return
        }
        guard case .stored = archive.store.insert(record, at: slot) else { return }
        archive.log?.append(raw)
        trimOutbox()
        compactIfNeeded()
        archive.acksDirty = true
        newRecordToOffer()
    }

    /// Keeps records signed elsewhere in a server's ledger, each checked as if it had just arrived, without news to
    /// other servers (they find them by comparing): a copy being loaded, or a test's. How many were kept.
    @discardableResult
    func archiveImport(_ raws: [Data]) -> Int {
        guard archive.server, let policy = archive.policy else { return 0 }
        var kept = 0
        for raw in raws {
            guard let (record, slot, item) = policy.open(raw), let env = Wire.peek(raw), Wire.verify(env) else { continue }
            if keep(record, at: slot, item: item, from: nil, news: false).isStored { kept += 1 }
        }
        return kept
    }

    /// An outbox keeps the newest of each topic it's told to, and so many in all.
    func trimOutbox() {
        guard let limits = archive.policy?.limits else { return }
        for (topic, n) in limits.outboxPerTopic {
            for s in archive.store.oldest(topic: topic, beyond: n) { archive.store.remove(s) }
        }
        for s in archive.store.oldest(beyond: limits.outboxMax) { archive.store.remove(s) }
    }

    /// Rewrites the log without old versions once it's twice the size of what's live.
    func compactIfNeeded() {
        guard let log = archive.log, log.needsCompacting(liveBytes: archive.store.bytes + 4 * archive.store.count) else { return }
        log.compact(archive.store.records.map(\.raw))
    }

    func saveAcks() {
        guard let log = archive.log else { return }
        archive.acksDirty = false
        let list = archive.store.deliveries.compactMap { slot, d -> ArchiveLog.SavedDelivery? in
            guard let r = archive.store.record(at: slot), !d.takenBy.isEmpty || d.lastOffered > 0 else { return nil }
            return ArchiveLog.SavedDelivery(slot: slot, id: r.id, delivery: d)
        }
        log.saveAcks(list)
    }

    // MARK: Fetching

    func fetchOnQueue(_ list: [ArchiveSlot]) {
        guard archive.started else { return }
        for s in list.prefix(4096) {
            if let r = archive.store.record(at: s), let (_, _, item) = archive.policy?.open(r.raw) {
                onArchive?(.archived(raw: r.raw, item: item, writer: r.writer, time: r.time))
            } else if archive.fetches[s] == nil, archive.fetches.count < 4096 {
                archive.fetches[s] = ArchiveRun.Fetch()
            }
        }
    }

    /// Asks linked archive servers for what the app wants to fetch, a few packets a second, a server at a time; asks
    /// again (of the next server) when one doesn't answer.
    private func fetchTick(_ now: Double) {
        guard !archive.fetches.isEmpty else { return }
        let b = archive.budgets
        for (s, f) in archive.fetches where f.asked != nil && now - f.at > b.fetchTimeout {
            archive.fetches[s] = f.tries >= 3 ? nil : ArchiveRun.Fetch(tries: f.tries, asked: nil, at: now)
        }
        let servers = linkedArchives.filter { !isBusy($0, .ledgerWant, now: now) }.sorted { $0.lexicographicallyPrecedes($1) }
        guard !servers.isEmpty else { return }
        let due = archive.fetches.filter { $0.value.asked == nil && now >= $0.value.at }.keys.sorted()
        var start = 0
        while start < due.count, archive.sendBucket.take(now: now) {
            let chunk = Array(due[start ..< min(start + ArchiveWire.maxWant, due.count)])
            let tries = archive.fetches[chunk[0]]?.tries ?? 0
            let server = servers[(tries + start / ArchiveWire.maxWant) % servers.count]
            for s in chunk { archive.fetches[s] = ArchiveRun.Fetch(tries: tries + 1, asked: server, at: now) }
            want(chunk, from: server, now: now)
            start += chunk.count
        }
    }

    // MARK: Status

    func archiveStatus(_ now: Double) -> ArchiveStatus {
        guard archive.started else { return ArchiveStatus() }
        var s = archive.stats
        s.enabled = true
        s.server = archive.server
        s.stored = archive.store.count
        s.bytes = archive.store.bytes
        if archive.isDevice {
            // Counted again only when it may have changed (an outbox can hold thousands).
            if archive.acksDirty || now - archive.settledAt > 5 {
                let w = wall(), b = archive.budgets
                archive.settledAt = now
                archive.settled = archive.store.slots.filter { archive.store.isSettled($0, now: w, copies: b.settleCopies, alone: b.settleAlone) }.count
            }
            s.outboxDelivered = min(archive.settled, s.stored)
            s.outboxPending = s.stored - s.outboxDelivered
        }
        s.archivePeers = linkedArchives.count
        s.waitingOffers = archive.waiting.count
        s.syncing = archive.sync.running
        s.syncSources = archive.sync.sourceKeys.count
        s.syncQueued = archive.sync.queued
        s.syncInFlight = archive.sync.flights.count
        s.syncPulled = archive.sync.totalPulled
        s.syncRounds = archive.sync.rounds
        s.syncMostInFlight = archive.sync.mostInFlight
        s.diskError = s.diskError || (archive.log?.failed ?? false)
        s.diskBytes = archive.log?.fileBytes ?? 0
        s.byTopic = archive.store.perTopic
        s.writers = archive.store.writerCount
        return s
    }
}

/// The ledger's state on a node (`MeshNode+Archive`). A class, so its parts (the store, the budgets, the sync) can be
/// worked on together; used only on the node's queue.
final class ArchiveRun {
    let policy: ArchivePolicy?
    let server: Bool
    let budgets: ArchiveBudgets
    var started = false
    var store = ArchiveStore()
    var log: ArchiveLog?
    /// Records written before the node started.
    var early: [Data] = []

    // Both kinds of node.
    /// The records asked of each peer, and when: only these are taken from it.
    var awaiting: [Data: [ArchiveSlot: Double]] = [:]
    /// Peers that said busy, by the kind of request, and until when.
    var busyFrom: [Data: [UInt8: Double]] = [:]
    struct Fetch {
        var tries = 0
        var asked: Data?
        var at: Double = 0
    }
    /// What the app asked to fetch.
    var fetches: [ArchiveSlot: Fetch] = [:]
    /// A device's packets of records (and of fetches) a second.
    var sendBucket: TokenBucket

    // An archive server.
    var intake: TokenBucket
    var intakeLink: RateTable<Data>
    /// What a link may still be asked for before it sends some of it (`ArchiveBudgets.unansweredPerLink`).
    var offerCredit: RateTable<Data>
    var serve: TokenBucket
    var serveLink: RateTable<Data>
    /// Offers waiting their turn: who from, the slots still to ask for, and the versions offered.
    struct Waiting {
        var from: Data
        var slots: [ArchiveSlot]
        var versions: [ArchiveSlot: UInt64]
    }
    var waiting: [Waiting] = []
    /// What's new since the last news to other archive servers, and who it came from.
    var fresh: [ArchiveSlot: (version: UInt64, from: Data?)] = [:]
    var lastInventory: Double = 0
    /// Versions refused (a writer over its allowance, a full ledger, a record its rules can't file): not asked for again.
    var refused: [ArchiveSlot: UInt64] = [:]
    /// The version a peer said it holds of each slot asked for, by an offer or a page of entries: what tells which slot
    /// a record this node can't file was sent for.
    var expected: [ArchiveSlot: UInt64] = [:]
    var sync = ArchiveSync()
    /// Riders this server has met, and new slots filled today by place (`ArchiveLimits.newPerSiteDay`).
    var known: Set<Data> = []
    var newFromSite: RateTable<Endpoint>
    var newFromServers: RateTable<Endpoint>
    /// When a full ledger may next be gone through for something to let go.
    var nextRoom: Double = -1e9
    var nextRoomForKnown: Double = -1e9

    // A device.
    struct Session {
        /// When to offer next (infinity: nothing to offer until a record is written).
        var nextOffer: Double
        var busyUntil: Double = -1e9
        /// What's been offered to it lately, and when.
        var offered: [ArchiveSlot: Double] = [:]
        /// Records it asked for, still to send.
        var sending: [ArchiveSlot] = []
    }
    /// Each linked archive server's.
    var sessions: [Data: Session] = [:]
    var acksDirty = false
    /// Its records that need no more offering, as last counted.
    var settled = 0
    var settledAt: Double = -1e9

    var stats = ArchiveStatus()
    var lastTidy: Double = 0
    var lastFlush: Double = 0

    init(policy: ArchivePolicy? = nil, server: Bool = false, now: Double = 0) {
        self.policy = policy
        self.server = server && policy != nil
        let b = policy?.budgets ?? ArchiveBudgets()
        budgets = b
        sendBucket = TokenBucket(rate: b.clientPacketsPerSecond, burst: max(1, b.clientPacketsPerSecond), now: now)
        intake = TokenBucket(rate: b.intakePerSecond, burst: max(1, b.intakePerSecond), now: now)
        intakeLink = RateTable(rate: b.intakePerLink, burst: max(1, b.intakePerLink), capacity: 8192)
        offerCredit = RateTable(rate: b.forgivenPerSecond, burst: max(1, b.unansweredPerLink), capacity: 8192)
        serve = TokenBucket(rate: b.servePerSecond, burst: max(1, b.servePerSecond), now: now)
        serveLink = RateTable(rate: b.servePerLink, burst: max(1, b.servePerLink), capacity: 8192)
        let l = policy?.limits ?? ArchiveLimits()
        newFromSite = RateTable(rate: l.newPerSiteDay / 86_400, burst: max(1, l.newPerSiteDay), capacity: 65_536)
        newFromServers = RateTable(rate: l.newPerServerDay / 86_400, burst: max(1, l.newPerServerDay), capacity: 1024)
        sync.configure(b, now: now)
        lastInventory = now
    }

    /// A node with a ledger policy that isn't an archive server: it sends its own records (greeting flag 64).
    var isDevice: Bool { policy != nil && !server }

    /// Notes a slot as news for other archive servers (as much as the next news can carry).
    func noteFresh(_ e: ArchiveStore.Entry, from: Data?) {
        guard fresh.count < budgets.inventoryPackets * ArchiveWire.maxOffer * 2 || fresh[e.slot] != nil else { return }
        fresh[e.slot] = (e.version, from)
    }
}
