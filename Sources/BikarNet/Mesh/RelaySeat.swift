import Foundation

/// A relay's promise to one peer: "I'll carry your traffic, up to this much". A relay has a fixed number of seats
/// (its budget divided by the allowance each seat gets), so the peers it does carry get a ride that works, and the
/// ones it can't are told so at once instead of everyone's packets being dropped at random.
///
/// A seat is a token bucket: it fills at the allowance, holds two seconds' worth, and each packet carried takes
/// its size out. Position updates stop being carried when a quarter of the bucket is left, so what remains is kept
/// for the packets that matter more: greetings, and the messages that make up a race. Packets are counted too
/// (one for every `bytesPerPacket` of allowance), so a stream of tiny ones can't cost the relay more than its bytes say.
public struct RelaySeat: Sendable {
    /// Bytes a second this seat may use.
    public let allowance: Double
    public private(set) var tokens: Double
    private var packets: Double
    private var filledAt: Double
    /// Who the holder has sent to through this seat lately, and when: they may answer on it.
    private var sentTo: [Data: Double] = [:]
    /// When the peer last asked to keep the seat.
    public var renewedAt: Double
    public private(set) var carried = 0
    public private(set) var dropped = 0
    public let givenAt: Double
    /// When it last carried anything (or was given).
    public private(set) var lastCarriedAt: Double

    /// How long a seat is held without the peer asking again, in seconds.
    public static let lifetime = 90.0
    /// The packet allowance: one packet a second for every this many bytes a second.
    public static let bytesPerPacket = 64.0
    /// A seat that has carried nothing for this long, in seconds, gives way to a peer that asks when all are taken.
    public static let idle = 60.0

    public init(allowance: Double, now: Double) {
        self.allowance = allowance
        tokens = allowance * 2
        packets = allowance * 2 / Self.bytesPerPacket
        filledAt = now
        renewedAt = now
        lastCarriedAt = now
        givenAt = now
    }

    var capacity: Double { allowance * 2 }
    var packetCapacity: Double { capacity / Self.bytesPerPacket }

    /// Whether a packet of `bytes` may be carried now; if so it's paid for. `important` packets may use the whole
    /// bucket, the rest only the part above the reserve.
    public mutating func admit(bytes: Int, important: Bool, now: Double) -> Bool {
        let elapsed = max(now - filledAt, 0)
        tokens = min(capacity, tokens + elapsed * allowance)
        packets = min(packetCapacity, packets + elapsed * allowance / Self.bytesPerPacket)
        filledAt = now
        let cost = Double(bytes)
        let reserve = important ? 0 : 0.25
        guard tokens - cost >= capacity * reserve, packets - 1 >= packetCapacity * reserve else {
            dropped += 1
            return false
        }
        tokens -= cost
        packets -= 1
        carried += bytes
        lastCarriedAt = now
        return true
    }

    /// The holder sent a packet to `key` through this seat.
    public mutating func noteSent(to key: Data, now: Double) {
        if sentTo[key] == nil, sentTo.count >= 256 { sentTo = sentTo.filter { now - $0.value < 60 } }
        if sentTo[key] == nil, sentTo.count >= 256 { return }
        sentTo[key] = now
    }

    /// Whether the holder has sent to `key` through this seat in the last minute (so `key` may answer on it).
    public func hasSent(to key: Data, now: Double) -> Bool { sentTo[key].map { now - $0 < 60 } ?? false }

    public func isExpired(now: Double) -> Bool { now - renewedAt > Self.lifetime }
}

/// What a peer knows of its standing with one relay.
struct RelayLease: Sendable {
    /// We've decided we need a seat here (see `MeshNode.relayUpkeep`).
    var wanted = false
    /// Times this relay has said neither end of a link had a seat, and when it last said anything.
    var unseated = 0
    var heardAt: Double = -1e9
    var granted = false
    var askedAt: Double = -1e9
    /// A granted lease runs until here; the peer asks again at half time.
    var until: Double = 0
    /// The relay said it was full: don't ask again before this.
    var refusedUntil: Double = -1e9

    func isLive(_ now: Double) -> Bool { granted && now < until }
    func isRefused(_ now: Double) -> Bool { now < refusedUntil }
}

/// Why a relay didn't carry a packet.
enum RelayRefusal: UInt8, Sendable {
    /// It isn't linked directly to the peer the packet is for.
    case notLinked = 1
    /// Neither end has a seat. The sender may ask for one.
    case noSeat = 2
    /// Every seat is taken.
    case full = 3
}

/// A relay's seats, for the snapshot.
public struct RelayStats: Sendable, Equatable {
    /// How many peers this node will carry at once, and how many it's carrying.
    public var seats = 0
    public var taken = 0
    /// Requests turned away because every seat was taken, since the node started.
    public var refused = 0
    /// Packets not carried because a seat's allowance had run out.
    public var dropped = 0
    /// Each seat's holder (its key) and the bytes its seat has carried since it was given: a seat whose count stops
    /// moving is held but carrying nothing.
    public var carriedBy: [Data: Int] = [:]
    public init() {}
}
