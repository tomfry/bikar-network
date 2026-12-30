import Foundation

// Presence: telling peers where this one is and what it's doing.
//
// The nearer a peer is, the more it matters and the more often it hears: four times a second for those right
// alongside, less for those further up the road, and an occasional update for peers on other channels (so
// anyone can count who's where). This is what keeps traffic per peer flat as the network grows.
extension MeshNode {
    /// Seconds between presence packets to a peer, or nil for none.
    func presenceInterval(_ p: Peer) -> Double? {
        guard presence != nil, channel > 0, p.isReached else { return nil }
        if p.isObserver { return 2 }
        if p.role == .relay { return 10 }
        // A peer reached through a relay costs someone a seat: it hears half as often, and beyond the nearest dozen
        // only now and then.
        if p.relay != nil {
            guard p.channel == channel else { return 12 }
            guard nearRelayed.contains(p.key) else { return 3 }
            return gap(to: p.position) < 60 ? 0.5 : 1
        }
        if p.channel == channel {
            let d = gap(to: p.position)
            if d < 60 { return 0.25 }
            if d < 400 { return 0.5 }
            return 1.5
        }
        return 6
    }

    func fanOut(_ now: Double) {
        guard let presence else { return }
        var body: Data?
        for key in Array(linkedKeys) {
            guard let p = peers[key], let every = presenceInterval(p), now - p.lastPresenceSent >= every else { continue }
            if body == nil {
                var w = ByteWriter(capacity: 5 + presence.count)
                w.u8(channel)
                w.float(position)
                w.bytes(presence)
                body = w.data
            }
            peers[key]!.lastPresenceSent = now
            sendLink(.presence, body!, to: key)
        }
    }

    func receivePresence(_ payload: Data, counter: UInt32, from key: Data) {
        // One is kept for every link: no more of it than a real one needs.
        guard payload.count <= 5 + config.maxPresence else { return }
        var r = ByteReader(payload)
        guard var p = peers[key], let channel = r.u8(), let position = r.float() else { return }
        // Packets can overtake each other: an older one than we've shown is dropped.
        guard p.presence == nil || counter > p.presenceCounter else { return }
        p.presenceCounter = counter
        p.channel = channel
        p.position = position
        p.presence = r.rest()
        p.presenceAt = clock()
        peers[key] = p
    }
}
