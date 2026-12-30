# Bikar's network

The peer-to-peer network that [Bikar](https://www.bikar.app)'s riders race on, as a Swift package you can build on.
There are no company servers: riders' devices find each other on BitTorrent's public DHT, link directly through their
routers, and pass signed messages to everyone they concern. Volunteers' relays carry riders whose networks are too
strict to link directly.

The network is kept apart from the game. Bikar's app (its maps, physics, graphics and race rules) is one app on this
network; anything that speaks the protocol can ride alongside it, and anyone can run the parts that keep it going.

| | What it is |
|---|---|
| **BikarNet** | The network itself, with no cycling in it: finding peers (Mainline DHT, Bonjour, peer exchange), linking through NATs (hole punching, relays through other peers, IPv6 and NAT64), each peer's presence to the peers near it, signed messages that reach everyone they concern (and the durable ones, peers who were offline), and an archive for records. Identities are keys with a proof of work, links are authenticated, and everything a peer says is signed. Nothing is encrypted: what riders share is meant for the riders around them ("What others can see", below). |
| **BikarWire** | What Bikar's apps say over it: a rider's card, their state on the road, the signed messages that make up races (crossings, results, laps, starts, reports, ratings, the maintainers' hide list), how far each kind travels, what a plausible one looks like, and the ledger's records and the slots they fill. Speak it to ride with Bikar's riders. |
| **bikar-relay** | A relay for a server with a public address (Linux or a Mac): it links to anyone who greets it and carries riders who can't link to each other, and with `--archive` keeps the ledger as an archive server. `RelayKit` is its library. |

[`docs/protocol.md`](docs/protocol.md) is the specification: every packet, message and rule a client applies.

## Building an app on it

```swift
.package(url: "https://github.com/tomfry/bikar-network", branch: "main")   // then the BikarNet product
```

No version is tagged yet, so depend on `main` (or pin a commit with `revision:`) until one is.

```swift
import BikarNet

let identity = Identity.generate()                        // keep identity.exported somewhere safe
var config = MeshConfig(network: "my-network-1")          // your own network, or bikar-main-2 to ride with Bikar
let card = NodeCard(role: .peer, network: config.network, app: "myapp/1.0", pow: identity.nonce, profile: myProfile)
let node = try MeshNode(identity: identity, card: card, config: config)
node.onEvent = { event in /* .joined, .left, .item … */ }
node.start()
node.setLocal(channel: 1, position: 1250, presence: myState)     // where you are, and what peers near you should hear
node.publish(topic: 7, body: myMessage, scope: [.durable])       // a signed message to everyone it concerns
```

[`docs/BikarNet.md`](docs/BikarNet.md) has the rest. To ride with Bikar's riders, use the network `bikar-main-2` and
speak BikarWire (`PeerCard`, `RiderState`, `GameTopic` and the messages): a card your riders' devices accept, and the
messages that make up races. A fork with rules of its own should use a network name of its own, so it never meets
riders it doesn't agree with.

## What others can see

Riders' devices talk to each other directly, so taking part means being seen:

- **Your IP address.** Every device yours links to sees it, as it would on any direct connection, and tells other devices
  so that they can link to you too. It's also announced on BitTorrent's public DHT, where anyone who looks up Bikar's
  network can find it, with nothing to say whose it is.
- **Your card and your ride.** Devices you're linked to get your name, flag, kit, category and weight (rider and bike,
  rounded to 2 kg), your age band if you gave one, and, as you ride, your position, speed, power and cadence.
- **Your results.** Results, best laps, ratings and ride totals are signed with your key and passed on. Volunteers'
  archive servers keep them for good and copy them to each other: once sent, there's no way to call them back.
- **Nothing is encrypted.** Packets are signed or coded, so nobody can change them, but anyone on the path (a relay, a Wi-Fi
  network, an internet provider) can read them.

An app built on this package decides what goes in its card, its presence and its messages. Put nothing in them you
wouldn't show a stranger.

## Running a relay

A relay is most use where anyone can reach it: a server with a public IPv4 address and UDP 46881 open. Oracle Cloud's
Always Free tier is enough. [`docs/relay.md`](docs/relay.md) has every step; in short, on the server:

```
tar xzf bikar-relay-<version>-linux-arm64.tar.gz && cd bikar-relay
sudo sh deploy/install.sh
journalctl -u bikar-relay -f        # until it says "reachability open"
```

Ready-built packages are on [bikar.app/utilities](https://www.bikar.app/utilities#relay). `Tools/package-relay.sh`
builds them.

## Building and testing

```
swift build
swift test          # BikarNet on a simulated internet, BikarWire, the relay
```

On Linux, `swift build` fetches Apple's swift-crypto in place of CryptoKit. From a Mac, the swift.org toolchain and its
Static Linux SDK build a static Linux binary (`docs/relay.md`).

## Who uses it

Bikar's app (iPhone, iPad and Mac), Bikar Server (a Mac app that relays, watches the network and runs bots), Bikar's
`bikar` command-line tool, and bikar-relay. Bikar's own repository takes this one in as a submodule.

## Contributing, and security

Bikar's [CONTRIBUTING.md](https://github.com/tomfry/bikar/blob/main/CONTRIBUTING.md) covers this repository too. Please
report a security problem privately, as [SECURITY.md](SECURITY.md) says, never in a public issue.

## Status

Protocol version 2 (`docs/protocol.md` lists its revisions). The network is young: expect the protocol to change as it
grows, with every change kept compatible within a version or given a new version and network name.

Apache License 2.0 (`LICENSE`). Packages built for distribution include `Tools/THIRD-PARTY-NOTICES.txt`.
