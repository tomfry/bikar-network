import Foundation

// A device and its outbox (docs/ledger.md, "Who does what").
//
// Its own records wait in the outbox until archive servers take them. For each linked archive server:
//
//   device → server   OFFER    up to 40 slots and versions, after a random wait (10–90 s) once linked
//   server → device   ACK      the ones it already holds; WANT the ones it lacks (as its intake allows)
//   device → server   RECORDS  what it wanted, a few packets a second
//   server → device   ACK      the ones it kept
//
// then the next 40, and so on, until there's nothing left that server hasn't taken. A record taken by two servers (or
// one, a week ago) isn't offered again until a newer one replaces it in its slot. A server that says busy is left
// alone for as long as it says, stretched a little at random. Writing a record while linked offers it after a random
// wait too, so thousands finishing a race at once don't all offer at once.
extension MeshNode {
    func clientTick(_ now: Double) {
        let b = archive.budgets
        // A session for each linked archive server.
        for key in linkedArchives where archive.sessions[key] == nil {
            archive.sessions[key] = ArchiveRun.Session(nextOffer: now + Double.random(in: b.offerWait))
        }
        for key in archive.sessions.keys where !(peers[key].map { $0.linked && $0.archives } ?? false) { archive.sessions[key] = nil }
        let wallNow = wall()
        for key in archive.sessions.keys {
            guard let s = archive.sessions[key], now >= s.nextOffer, now >= s.busyUntil, s.sending.isEmpty else { continue }
            let list = offerable(to: key, session: s, now: now, wall: wallNow)
            guard !list.isEmpty else {
                // Nothing for it now. Look again when what was offered and not taken may be offered again.
                let waiting = archive.store.slots.contains { slot in
                    !archive.store.isSettled(slot, now: wallNow, copies: b.settleCopies, alone: b.settleAlone)
                        && archive.store.deliveries[slot]?.takenBy[key] == nil
                }
                archive.sessions[key]?.nextOffer = waiting ? now + b.reofferAfter / 2 : .infinity
                continue
            }
            var entries: [ArchiveStore.Entry] = []
            for slot in list {
                guard let r = archive.store.record(at: slot) else { continue }
                entries.append(ArchiveStore.Entry(slot: slot, version: r.time))
                archive.sessions[key]?.offered[slot] = now
                archive.store.noteOffered(slot, at: wallNow)
            }
            archive.acksDirty = true
            sendLedger(.ledgerOffer, ArchiveWire.offer(entries), to: key)
            archive.sessions[key]?.nextOffer = now + b.offerGap
        }
        sendWanted(now)
    }

    /// What to offer a server: records it hasn't taken, not yet settled, and not offered to it lately, those offered
    /// longest ago first.
    private func offerable(to key: Data, session s: ArchiveRun.Session, now: Double, wall wallNow: Double) -> [ArchiveSlot] {
        let b = archive.budgets
        let store = archive.store
        let open = store.slots.filter { slot in
            guard store.deliveries[slot]?.takenBy[key] == nil, (s.offered[slot].map { now - $0 >= b.reofferAfter } ?? true) else { return false }
            return !store.isSettled(slot, now: wallNow, copies: b.settleCopies, alone: b.settleAlone)
        }
        return open.sorted { a, c in
            let la = store.deliveries[a]?.lastOffered ?? 0, lc = store.deliveries[c]?.lastOffered ?? 0
            return la != lc ? la < lc : (store.record(at: a)?.time ?? 0) < (store.record(at: c)?.time ?? 0)
        }.prefix(max(1, min(b.offerSize, ArchiveWire.maxOffer))).map { $0 }
    }

    /// Sends the records servers asked for, a packet at a time, a few a second in all, each server in turn.
    private func sendWanted(_ now: Double) {
        let keys = archive.sessions.keys.sorted { $0.lexicographicallyPrecedes($1) }
        var turn = 0
        while archive.sendBucket.available(now: now) >= 1 {
            guard let key = (0..<keys.count).lazy.map({ keys[(turn + $0) % keys.count] })
                .first(where: { !(self.archive.sessions[$0]?.sending.isEmpty ?? true) }) else { return }
            turn = (keys.firstIndex(of: key) ?? 0) + 1
            guard var s = archive.sessions[key] else { return }
            // Slots replaced or let go since they were asked for are skipped.
            let live = s.sending.filter { archive.store.record(at: $0) != nil }
            let (data, used) = ArchiveWire.records(live.compactMap { archive.store.record(at: $0)?.raw })
            s.sending = used > 0 ? Array(live.dropFirst(used)) : []
            archive.sessions[key] = s
            guard data.first != 0 else { continue }
            _ = archive.sendBucket.take(now: now)
            sendLedger(.ledgerRecords, data, to: key)
        }
    }

    /// A server wants these of our records: they go on its list to send.
    func answerWant(_ slots: [ArchiveSlot], from key: Data) {
        guard var s = archive.sessions[key] else { return }
        for slot in slots where archive.store.record(at: slot) != nil && !s.sending.contains(slot) && s.sending.count < 4 * ArchiveWire.maxOffer {
            s.sending.append(slot)
        }
        archive.sessions[key] = s
    }

    /// A server took these records of ours.
    func receiveAck(_ ids: [Data], from key: Data) {
        let wallNow = wall()
        let got = ids.filter { archive.store.noteTaken(id: $0, by: key, at: wallNow) != nil }
        guard !got.isEmpty else { return }
        archive.acksDirty = true
        onArchive?(.delivered(ids: got, by: key))
    }

    /// A server holds a newer version of our slots than we offered (written on another device with our key, or before
    /// a restore): ours needn't go to it.
    func receiveHeldOffer(_ list: [ArchiveStore.Entry], from key: Data) {
        let wallNow = wall()
        var any = false
        for e in list where archive.store.noteHeld(e.slot, version: e.version, by: key, at: wallNow) { any = true }
        if any { archive.acksDirty = true }
    }

    /// A server was too busy for our offer: nothing more to it until it says, and what it didn't take is offered again then.
    func offeredBusy(_ key: Data, until: Double) {
        guard var s = archive.sessions[key] else { return }
        s.busyUntil = until
        s.nextOffer = max(s.nextOffer == .infinity ? until : s.nextOffer, until)
        s.offered = [:]
        archive.sessions[key] = s
    }

    /// A record was written: each linked server is offered it after a random wait (sooner if one is due anyway).
    func newRecordToOffer() {
        let now = clock(), wait = archive.budgets.offerWait
        for key in archive.sessions.keys {
            guard let s = archive.sessions[key] else { continue }
            archive.sessions[key]?.nextOffer = min(s.nextOffer, max(now + Double.random(in: wait), s.busyUntil))
        }
    }
}
