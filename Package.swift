// swift-tools-version: 6.0
import PackageDescription

// Bikar's network: the peer-to-peer layer every Bikar app rides on, the wire format its apps speak over it, and a relay
// for servers. No game in it: maps, physics and race rules are the apps'. See README.md and docs/protocol.md.
//
//   BikarNet     finding peers (BitTorrent's DHT, Bonjour, peer exchange), linking through NATs (hole punching,
//                relays), presence, signed messages and the record archive. Knows nothing about cycling.
//   BikarWire    what Bikar's apps say over it: a rider's card, their state on the road, races' signed messages,
//                the topics' rules. Speak it to ride with Bikar's riders.
//   bikar-relay  a relay for a server with a public address (RelayKit is its library).
//
// It builds on Linux too. There's no CryptoKit there: Apple's swift-crypto has the same API, and only a Linux build
// fetches it (building on Linux, or for Linux from a Mac with BIKAR_LINUX=1 set), so Apple apps never depend on it.
#if os(Linux)
let linux = true
#else
let linux = Context.environment["BIKAR_LINUX"] != nil
#endif

let package = Package(
    name: "BikarNetwork",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "BikarNet", targets: ["BikarNet"]),
        .library(name: "BikarWire", targets: ["BikarWire"]),
        .executable(name: "bikar-relay", targets: ["bikar-relay"]),
    ],
    dependencies: linux ? [.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")] : [],
    targets: [
        .target(name: "BikarNet", dependencies: linux ? [.product(name: "Crypto", package: "swift-crypto")] : []),
        .target(name: "BikarWire", dependencies: ["BikarNet"]),
        .target(name: "RelayKit", dependencies: ["BikarNet", "BikarWire"]),
        .executableTarget(name: "bikar-relay", dependencies: ["RelayKit", "BikarNet", "BikarWire"]),
        .testTarget(name: "BikarNetTests", dependencies: ["BikarNet"]),
        .testTarget(name: "BikarWireTests", dependencies: ["BikarWire"]),
        .testTarget(name: "RelayKitTests", dependencies: ["RelayKit", "BikarWire"]),
    ]
)
