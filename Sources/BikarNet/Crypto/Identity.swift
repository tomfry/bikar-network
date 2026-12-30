#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(macOS)
import Synchronization
#endif

/// A peer's identity on the network: an Ed25519 key pair, plus a proof-of-work nonce that makes minting throwaway
/// identities cost real compute. The public key is the peer's address: it's what others link to, and what signs
/// everything the peer says.
public struct Identity: Sendable {
    /// Leading zero bits required of SHA-256(publicKey ‖ nonce): about a second's work on a phone, once per install.
    /// Raise it as the network grows; identities made under a lower figure keep their key and find a new nonce
    /// (`meetingWork`), so nobody's identity changes.
    public static let powBits = 20

    public let privateKey: Curve25519.Signing.PrivateKey
    public let nonce: UInt64

    public var publicKey: Data { privateKey.publicKey.rawRepresentation }
    public var shortID: String { Self.shortID(publicKey) }

    /// Generates a key and searches for a nonce that meets the proof of work (a second or so).
    public static func generate(bits: Int = powBits) -> Identity {
        let key = Curve25519.Signing.PrivateKey()
        return Identity(privateKey: key, nonce: findNonce(for: key.publicKey.rawRepresentation, bits: bits))
    }

    public init(privateKey: Curve25519.Signing.PrivateKey, nonce: UInt64) {
        self.privateKey = privateKey
        self.nonce = nonce
    }

    /// Restores from `exported` (32 bytes of key, 8 bytes of nonce).
    public init?(exported: Data) {
        guard exported.count == 40, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: exported.prefix(32)) else { return nil }
        privateKey = key
        nonce = Data(exported.suffix(8)).readBE(UInt64.self, at: 0)
    }

    public var exported: Data {
        var d = privateKey.rawRepresentation
        d.appendBE(nonce)
        return d
    }

    /// The same key, with a nonce that meets `bits` of proof of work: itself if it already does, otherwise after
    /// a search (a second or so per two bits more). Call off the main thread.
    public func meetingWork(bits: Int = powBits) -> Identity {
        if Self.checkWork(key: publicKey, nonce: nonce, bits: bits) { return self }
        return Identity(privateKey: privateKey, nonce: Self.findNonce(for: publicKey, bits: bits))
    }

    public func meetsWork(bits: Int = powBits) -> Bool { Self.checkWork(key: publicKey, nonce: nonce, bits: bits) }

    public func sign(_ data: Data) -> Data { (try? privateKey.signature(for: data)) ?? Data(count: 64) }

    public static func verify(_ signature: Data, _ data: Data, key: Data) -> Bool {
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return pk.isValidSignature(signature, for: data)
    }

    // MARK: Proof of work

    public static func findNonce(for key: Data, bits: Int) -> UInt64 {
        var n = UInt64.random(in: 0...(UInt64.max / 2))
        while !checkWork(key: key, nonce: n, bits: bits) { n &+= 1 }
        return n
    }

    public static func checkWork(key: Data, nonce: UInt64, bits: Int = powBits) -> Bool {
        var input = key
        input.appendBE(nonce)
        var remaining = bits
        for byte in SHA256.hash(data: input) {
            if remaining <= 0 { return true }
            if remaining >= 8 {
                if byte != 0 { return false }
                remaining -= 8
            } else {
                return byte >> (8 - remaining) == 0
            }
        }
        return remaining <= 0
    }

    /// Four characters from the key, to tell peers with the same name apart ("Rider 3F2A").
    public static func shortID(_ key: Data) -> String {
        SHA256.hash(data: key).prefix(2).map { String(format: "%02X", $0) }.joined()
    }
}

/// For `bikar scale`, which runs thousands of nodes on one machine: signatures and link codes skipped (packets carry
/// zeros, and every packet is accepted as genuine).
///
/// Nothing that can reach the network can turn it on. It's compiled out of everything but native Mac code (so the iPhone,
/// iPad and Mac Catalyst apps, and the relay on Linux, haven't got it), and a process either skips or has real
/// sockets, never both: once it has opened one it can't skip, and once it skips it can't open one.
@_spi(Simulation) public enum NetSimulation {
    #if os(macOS) && !targetEnvironment(macCatalyst)
    nonisolated(unsafe) private(set) static var skipsCrypto = false
    private static let choice = Mutex(Choice())

    /// Skips signatures and link codes from now on, before any node is made. False, and nothing changes, if this process
    /// has opened a real socket.
    public static func skipCrypto() -> Bool {
        choice.withLock {
            guard $0.simulate() else { return false }
            skipsCrypto = true
            return true
        }
    }

    /// A real socket is about to be opened: false if this process skips its checks.
    static func mayOpenSocket() -> Bool { choice.withLock { $0.openSocket() } }
    #else
    static let skipsCrypto = false
    static func mayOpenSocket() -> Bool { true }
    #endif

    /// Which of the two a process is: the first asked for, for good.
    struct Choice {
        private var simulated: Bool?
        mutating func simulate() -> Bool { settle(true) }
        mutating func openSocket() -> Bool { settle(false) }
        private mutating func settle(_ s: Bool) -> Bool {
            simulated = simulated ?? s
            return simulated == s
        }
    }
}
