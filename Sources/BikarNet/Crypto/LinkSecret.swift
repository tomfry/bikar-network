#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A node's half of a key exchange (an X25519 key pair). There's one for each link session with a peer it knows, and
/// one kept for the whole run for greetings to addresses it can't yet put a name to.
public struct LinkExchange: Sendable {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() { privateKey = Curve25519.KeyAgreement.PrivateKey() }

    /// What goes in the greeting: 32 bytes.
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }
}

/// The secret two linked peers share, and the short code it puts on every packet between them.
///
/// Signing each packet (64 bytes, and slow to check) is right for messages that strangers must be able to verify.
/// For the stream of position updates between two peers who have already proved who they are, a 12-byte code made
/// from a shared secret does the same job at a fraction of the size and the cost. The secret comes from an X25519
/// exchange inside the signed greetings, so only those two peers can make or check the codes.
///
/// The codes authenticate packets; they don't hide them. Nothing here encrypts.
public struct LinkSecret: Sendable {
    public static let codeSize = 12

    private let key: SymmetricKey
    /// Mixed into every code so a packet can't be bounced back at its sender and pass.
    private let outbound: UInt8

    /// Nil if `theirExchange` isn't a valid public key.
    public init?(mine: LinkExchange, theirExchange: Data, myID: Data, theirID: Data) {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirExchange),
              let shared = try? mine.privateKey.sharedSecretFromKeyAgreement(with: theirs) else { return nil }
        // Both sides must derive the same key, so everything goes in a fixed order: the lower identity first.
        let iAmFirst = myID.lexicographicallyPrecedes(theirID)
        let (a, b) = iAmFirst ? (myID, theirID) : (theirID, myID)
        let (ax, bx) = iAmFirst ? (mine.publicKey, theirExchange) : (theirExchange, mine.publicKey)
        key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("bikar-link-2".utf8), sharedInfo: a + b + ax + bx, outputByteCount: 32)
        outbound = iAmFirst ? 0 : 1
    }

    /// The code for a packet this side is sending.
    public func code(for packet: Data) -> Data { code(packet, direction: outbound) }

    /// Whether `code` is the other side's code for `packet`.
    public func verify(_ code: Data, for packet: Data) -> Bool {
        if NetSimulation.skipsCrypto { return true }
        let expected = self.code(packet, direction: outbound ^ 1)
        guard code.count == expected.count else { return false }
        // Constant time: no early exit on the first byte that differs.
        return zip(code, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func code(_ packet: Data, direction: UInt8) -> Data {
        if NetSimulation.skipsCrypto { return Data(count: Self.codeSize) }
        var mac = HMAC<SHA256>(key: key)
        mac.update(data: [direction])
        mac.update(data: packet)
        return Data(mac.finalize().prefix(Self.codeSize))
    }
}

/// Refuses packets it has seen before. Each packet on a link carries a counter that only goes up; this remembers
/// the highest seen and which of the 64 before it have arrived, so a recorded packet played back is dropped while
/// packets that merely arrive out of order are let through.
public struct ReplayWindow: Sendable {
    private var highest: UInt32 = 0
    private var seen: UInt64 = 0
    private var started = false

    public init() {}

    /// True the first time a counter is offered, false for a repeat or one too old to judge.
    public mutating func accept(_ counter: UInt32) -> Bool {
        guard started else {
            started = true
            highest = counter
            seen = 1
            return true
        }
        if counter > highest {
            let shift = counter - highest
            seen = shift >= 64 ? 1 : (seen << UInt64(shift)) | 1
            highest = counter
            return true
        }
        let back = highest - counter
        guard back < 64 else { return false }
        let bit = UInt64(1) << UInt64(back)
        guard seen & bit == 0 else { return false }
        seen |= bit
        return true
    }
}
