import Foundation

/// A token bucket: `rate` tokens a second, holding at most `burst`. Each thing allowed takes one (or `cost`).
public struct TokenBucket: Sendable {
    public var rate: Double
    public var burst: Double
    public private(set) var tokens: Double
    private var at: Double

    public init(rate: Double, burst: Double, now: Double) {
        self.rate = rate
        self.burst = burst
        tokens = burst
        at = now
    }

    /// Takes `cost` tokens if there are that many. False (and nothing taken) if not.
    public mutating func take(_ cost: Double = 1, now: Double) -> Bool {
        refill(now)
        guard tokens >= cost else { return false }
        tokens -= cost
        return true
    }

    /// Puts tokens back, to at most a full bucket.
    public mutating func refund(_ cost: Double, now: Double) {
        refill(now)
        tokens = min(burst, tokens + cost)
    }

    /// Full again: nothing has been taken for a while, so the bucket carries no information worth keeping.
    public func isFull(now: Double) -> Bool { tokens + max(now - at, 0) * rate >= burst }

    /// The tokens there are to take now, without taking any (to check two budgets before spending either).
    public func available(now: Double) -> Double { min(burst, tokens + max(now - at, 0) * rate) }

    private mutating func refill(_ now: Double) {
        tokens = min(burst, tokens + max(now - at, 0) * rate)
        at = now
    }
}

/// A token bucket for each of many keys (addresses, identities), in bounded memory. When the table is full, the
/// buckets that have refilled are forgotten; if that frees nothing, the table starts again. That can only ever
/// let more through, never block an honest key, and the node's overall limits still hold.
public struct RateTable<Key: Hashable & Sendable>: Sendable {
    public let rate: Double
    public let burst: Double
    public let capacity: Int
    private var buckets: [Key: TokenBucket] = [:]

    public init(rate: Double, burst: Double, capacity: Int) {
        self.rate = rate
        self.burst = burst
        self.capacity = capacity
    }

    public var count: Int { buckets.count }

    public mutating func take(_ key: Key, cost: Double = 1, now: Double) -> Bool {
        if buckets[key] == nil, buckets.count >= capacity {
            buckets = buckets.filter { !$0.value.isFull(now: now) }
            if buckets.count >= capacity { buckets = [:] }
        }
        var b = buckets[key] ?? TokenBucket(rate: rate, burst: burst, now: now)
        let ok = b.take(cost, now: now)
        buckets[key] = b
        return ok
    }

    /// Whether `key` has a token to spend, without spending it.
    public func peek(_ key: Key, now: Double) -> Bool {
        guard var b = buckets[key] else { return true }
        return b.take(now: now)
    }

    /// Puts `key`'s tokens back, to at most a full bucket.
    public mutating func refund(_ key: Key, _ cost: Double, now: Double) { buckets[key]?.refund(cost, now: now) }

    /// Drops buckets that have refilled (call now and then).
    public mutating func tidy(now: Double) { buckets = buckets.filter { !$0.value.isFull(now: now) } }
}
