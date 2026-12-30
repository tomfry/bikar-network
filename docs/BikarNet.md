# BikarNet

Bikar's peer-to-peer network, as a Swift package with no cycling in it. It gives an app three things, with no
servers of its own:

- **Peers.** It finds other nodes and links to them, through home routers, mobile networks and IPv6-only networks.
- **Presence.** Each peer says where it is, and the peers nearest it hear most often.
- **Messages.** Signed messages spread to everyone they concern, and the ones marked durable reach peers who
  were offline, late or unlucky.

The app decides what a "place" is (for Bikar, a map and a distance round it) and what the bytes mean. Bikar's own
half is BikarWire, beside it in this repository (`Sources/BikarWire`), and the game on top is the Bikar app's.

## Using it

```swift
import BikarNet

let identity = Identity.generate()                       // keep `identity.exported` somewhere safe
var config = MeshConfig(network: "my-network-1")
let card = NodeCard(role: .peer, network: config.network, app: "myapp/1.0", pow: identity.nonce, profile: myProfileBytes)
let node = try MeshNode(identity: identity, card: card, config: config)
node.onEvent = { event in /* .joined, .left, .item */ }
node.start()

node.setLocal(channel: 3, position: 1250, presence: myStateBytes)     // several times a second
node.publish(topic: 1, body: resultBytes, scope: [.durable])          // must reach everyone on the channel
let picture = node.snapshot()                                         // peers, their presence, and `health`
```

## How it's laid out

Each folder is one concern and depends only on the ones above it.

| Folder | What's in it |
|---|---|
| `Support/` | Reading and writing bytes; token buckets for rate limits. |
| `Addressing/` | `Endpoint` (IPv4 or IPv6, one type), and `NAT64Prefix` for IPv6-only networks. |
| `Transport/` | `PacketTransport`: a real dual-stack `UDPSocket`, or `MemorySwitch`, an in-memory internet for tests. |
| `Crypto/` | `Identity` (Ed25519 and proof of work), `LinkSecret` (the code on link packets), `ReplayWindow`. |
| `Wire/` | The two packet forms and every message's bytes. |
| `Discovery/` | The Mainline DHT client (IPv4 and IPv6), Bonjour. |
| `Gossip/` | `GossipStore`: what's been seen, what's kept, and how two peers work out what the other lacks. |
| `Archive/` | The ledger (docs/ledger.md in Bikar's own repository): `ArchiveStore` (records by slot, the digest tree, a device's deliveries), `ArchiveLog` (on disk), `ArchivePolicy` (the app's rules and the budgets), `ArchiveSync` (comparing and catching up). |
| `Mesh/` | `MeshNode` and its parts: links, discovery, relays, presence, gossip, health, defences (`+Guard`), the ledger (`+Archive`, `+ArchiveServer`, `+ArchiveClient`). |

`MeshNode` is split by concern into extensions (`MeshNode+Links.swift` and so on). Each file opens with a
comment that explains its part of the design, so the code is the reference. `protocol.md`, beside this file,
specifies the bytes for anyone writing another client.

## What it does about the hard parts

| Problem | What happens |
|---|---|
| A phone with no IPv4 (many mobile networks) | The socket is dual-stack. IPv6 peers are reached directly; IPv4 peers through the carrier's gateway, whose prefix is looked up from DNS. |
| Two home routers | A mutual peer introduces them and both send at once, which opens both routers ("hole punching"). |
| A network that gives every destination a different port (many mobile and office networks) | Links go through a relay: any peer both ends can reach directly. If the relay goes, another takes over. |
| More peers needing a relay than it can carry | A relay has a fixed number of seats, each with a fair share. Peers with a seat get a ride that works; the rest are told at once and try elsewhere. Race messages are carried ahead of position updates, and relayed peers send less. Peers on ordinary networks never need a seat. |
| Changing network mid-ride | The next packet from the new address carries the link over. Peers behind routers are told the new address by a mutual peer. |
| Lost packets, late joiners | Durable messages are kept for twenty minutes, and linked peers compare what they hold every three seconds. |
| Forged or replayed packets | Greetings are signed; everything after carries a code only the two peers can make and a counter that only goes up. A replay changes nothing. |
| Being used to flood someone else | A node answers a stranger with one packet no bigger than the one it got (a 27-byte cookie when the greeting is small or the node is busy). The addresses a stranger gives for itself aren't greeted until it's linked. Greetings to addresses a linked peer names are limited by address, by place, in all, and by the peer that named them (2 a second), so a false peer list gets a trickle. Everything else needs a proven link. |
| Floods of greetings, many from forged addresses | Cheap checks first (proof of work, rate limits per address, place and identity), then a budget of key exchanges a second. Past it, strangers must return a cookie, which forged addresses never do. Peers known only from a greeting are forgotten after a minute. |
| One identity spamming messages | Every node allows each writer 40 at once and one every 2 s, and each link only so many. Spam dies one hop out; a writer that keeps on is muted for ten minutes. A link can bring only so many writers a node has never met (4 a second), so making up a new one for each message is slower still. |
| A peer that misbehaves | Points for what no honest node does (forged items, floods). At 100 it's cut off and ignored for ten minutes. Only authenticated packets count, so nobody can frame an honest peer. |
| Junk packets | Every reader is bounds-checked, and `FuzzTests` throws mutated and random packets at all of them, and at a running node from strangers and from a linked peer. |
| A network that blocks all this | Nothing can fix it without servers. `NetHealth.state` becomes `.blocked`, so the app can say so. |

Position updates are 67 bytes on the wire.

## What it needs from the outside world

- **The BitTorrent DHT** for finding the first peers. Its public routers are run by other people; after the
  first run a node starts from the DHT nodes and relay-capable peers it remembers (`NetCache`).
- **A few peers the internet can reach.** Hole punching and relaying both need one. Any device with an open or
  forwarded UDP port does it (it sets `relays` in its greeting), and `bikar node` exists to be exactly that. With
  none on the network, peers behind strict networks can't join.

It does not encrypt. Packets are authenticated, not hidden, and anyone can look up the network's DHT topic and see
the addresses announcing it. Peers pass on each other's addresses too: that's how they meet.

## Tests

```sh
# in this repository
swift test
```

No Xcode project, simulator or network needed. `MemorySwitch` plays the internet: each test host gets the kind of
network it asks for (open, an ordinary router, a strict one, IPv6 only with a gateway, blocked), with latency,
jitter and loss. The suites:

- `WireTests`: addresses, envelopes, link codes, greetings, peer lists.
- `GossipStoreTests`: how peers reconcile what they hold.
- `ArchiveStoreTests`: the ledger's parts: slots, the newest of each, the digest tree, its messages' bytes, the log.
- `ArchiveTests`: the ledger on a network: no server, devices and servers, servers copying and catching up (and its
  pace), 200 devices at once, bad records and packets, older versions, fetching.
- `MeshTests`: nodes linking through each kind of network, relays, IPv6, blocked networks.
- `RelayTests`: seats, fair shares, priorities, a full relay, changing the budget while running.
- `DefenceTests`: greeting floods from forged addresses, cookies, amplification, introductions aimed at a third
  party, message spam, forged messages, packet floods, and a busy honest race that's never held back.
- `FuzzTests`: junk at every decoder, at a node from strangers and from a linked peer, and at the DHT client.
- `RobustnessTests`: 25% packet loss, late joiners, changing network, restarts, replayed and forged packets, a
  mixed crowd of 36.
- `SocketTests`: the real socket on this machine's loopback, IPv4 and IPv6.

## Trying it on real networks

The simulator covers the logic. It can't cover what real routers and carriers do, so before relying on it:

1. `bikar doctor` on each machine and network you care about. It joins for 40 seconds and prints what it found:
   IPv4 and IPv6, the kind of router, the DHT, direct and relayed links, and a verdict.
2. Run `bikar node --port 6881` somewhere with that port forwarded, until it says "reachable from the internet".
   That's the relay everything else can fall back on.
3. Two devices on different connections (home Wi-Fi and a phone on mobile data). In the app's "With others" card,
   each should show the other within a minute. "Connected through relays" on the phone is expected on many
   carriers.
4. Turn Wi-Fi off on one device mid-ride. The other rider should stay on the road with a gap of a second or two.
