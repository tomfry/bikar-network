# Bikar network protocol, version 2

Bikar riders find each other and race with no servers. This is everything a client needs to join: how peers
meet, the packet formats, every message, how often each is sent, and the rules every client applies.

The implementation is in two layers, both in this repository (bikar-network):
- `Sources/BikarNet/` is the network itself, and knows nothing about cycling. It has channels, positions,
  presence and signed items. Sections 1 to 6 describe it.
- `Sources/BikarWire/` is what Bikar's apps say over it: a map is a channel, a rider's progress round it is their
  position, their state is their presence, and crossings, results and the rest are items. Sections 5 and 7 to 9
  describe it. The rules that need the game (which riders rank where, what a map's laps are, the ledger's tallies) are
  the Bikar app's (its BikarCore). AGENTS.md, docs/ledger.md and docs/map-gallery.md, named below, are in Bikar's own
repository.

Version 2 (11 November 2026) is not compatible with version 1: the packet formats changed, and so did the network
names, so the two never meet.

**Revisions within version 2.** A change that every version-2 client can live with keeps the version byte and the
network names, and is listed here. Clients ignore flags and keys they don't know, so old and new keep meeting.

| Revision | Date | What changed | With the revision before |
|---|---|---|---|
| 2.0 | 11 Nov 2026 | Version 2 (the 0.9.0 app) | |
| 2.1 | 13 Nov 2026 | Greetings to unproved addresses withhold the card (flag 16), which follows once the link is proved (section 4); a fresh key exchange for each link session; tighter checks on cookies, WELCOMEs, items, peer lists, observers, relays and race messages (sections 4 to 7) | No packet changed. A 2.0 peer sees a 2.1 rider once they've linked (the card comes in a HELLO over the link, which 2.0 takes like any greeting from a linked peer), and a 2.1 peer sends a linked 2.0 peer its card in every greeting, as 2.0 does, so 2.0 never sees it disappear. |
| 2.2 | 13 Nov 2026 | Private races on maps riders add (`.bikarwad`): their riders go by channels 64–127, worked out from the map's ID (section 7.3); such a race's ID ends with the map's whole ID (`\|wad <id>`); its code is 31 letters, versioned, and its link carries the map's ID and a download address (section 7); RESULT and LAP name such a map `<route>@<map ID>`, so names may be up to 128 bytes | No packet's layout changed. 2.1 and earlier know no map at 64–127, so they draw none of its riders, and Bikar Server lists them as "Map 64" and so on but keeps none of their results or lap records; they refuse the longer code and the longer names (2.0 and 2.1 took names up to 64 bytes) as they do any they can't read. |
| 2.3 | 13 Nov 2026 | A HIDELIST may name maps riders add, by ID (`maps`), signed apart (`mapsSignature`, section 9): every device refuses them and takes them off | No packet changed, nor what `signature` signs. 2.2 and earlier take such a list as before (its entries checked and used) and ignore its maps; when they pass it on without its maps, a 2.3 client keeps (or takes) the list of that version that has them. |
| 2.4 | 13 Nov 2026 | A card's `pattern` names any jersey design in the kit's catalogue (`cadence-cola`, `night-ride`…), and a card may claim world titles (`worlds`, section 5); the World Championships take the calendar's 18:00 UTC race on the last Saturday of every month, their race ID ending `\|worlds <month>` (section 7.4) | No packet changed. 2.3 and earlier draw a design they don't know as a plain jersey in the card's `jersey` colour, and ignore `worlds`. They don't have the Worlds on their calendar, so in its slot they ride that hour's regular race instead (a different race ID): riders on either side of 2.4 don't meet in that one race. |
| 2.5 | 14 Nov 2026 | Map ratings: a rider who has ridden 5 km or more on a map riders add, a whole lap included, may give it 1–5 stars, signed as a RATING item (topic 8) that goes to every map and that phones keep for a year and hand on (section 7.5); a node may hand on an item it kept with hops left (as new), for a rating signed offline; an item handed on whose topic goes everywhere goes to every link | No packet changed. 2.4 and earlier don't know topic 8: they check its signature, pass it on once on its writer's map (channel 0, riders not on a map) and ignore it, and never keep it. It isn't durable (flag 4), so no summary offers it to them again and again. |
| 2.6 | 15 Nov 2026 | The ledger (section 7.6, docs/ledger.md): records kept for good by archive servers; greeting flags 32 (archive server) and 64 (ledger client); link kinds 19–25, sent only to peers with one of them; topics 9 RIDDEN and 10 TALLY, which travel only as records; LAP's optional `best` | No packet older versions read changed. They set neither flag, so they're never sent a ledger message; they're never sent topic 9 or 10; and they ignore LAP's `best`. An archive server keeps results, best laps and ratings it hears from them as gossip. |
| 2.7 | 16 Nov 2026 | Fill bots (section 8.1): Bikar Servers fill a category race to 24 and the chase to 30 (riders' devices still to 12, at most 8 each); a race has 40 places, the first 20 as before; `botSlot` runs to 40; a node's card says what runs it (`node`); heats: a calendar race joined late with nobody racing it is run again for that rider from the next minute (section 7) | No packet changed. Older versions don't know heats: a heat is a race they never see (its own ID). 2.6 and earlier know places 1–20: they race a fill bot in a later place but leave it out of their standings, and their own fill bots leave a pen over 12. |
| 2.8 | 22 Dec 2026 | Tighter defences: a link's address, new or changed, has to echo a random number before anything but pings goes there (section 4); answers to a linked peer come out of a budget, a relay node keeps to its limit of links, an idle or crowded relay seat gives way, a full store or ledger makes room fairly, items too old to count aren't passed on, only a maintainer's hide list is, and one copy of it (sections 5 to 7.6); the network clock is the median of everyone's, not half of it (section 6) | No packet changed, nor anything a node must send. Every earlier version echoes a PING, so its links are proved like any other's; it moves a link itself at once, as before. A 2.8 node goes on listing (in SUMMARY and IDS) the ids of durable items it has let go, so earlier versions don't offer them again; asked for one, it sends nothing. |
| 2.9 | 26 Dec 2026 | Limits on what one peer can have another do (section 6.1): introductions passed on and taken, summaries and ids, greetings a relay carries, greetings sent to one host; what a relay carries is counted by relay and sender together; a HIDELIST's fields can't hold its separators (section 9) | No packet changed, nor anything an honest node sends or must send. What's over a limit is dropped and never held against the peer it came by, so an earlier relay that passes on every INTRODUCE it's asked to isn't cut off. |
| 2.10 | 30 Dec 2026 | Tighter limits on what strangers and single peers can have a node do (section 6.1): greetings sent on a peer's word; items by writers not met; what a relay carries (section 6); a HIDELIST entry's `note` is dropped (section 9); an archive server's daily allowance is for keys its operator names, and an OFFER has to be followed by its records (section 7.6); links, relay seats and a ledger's day are shared out by IPv6 /48, not /64 | No packet changed, nor anything an honest node sends or must send. |

## 1. Identity

- An identity is an **Ed25519 key pair** (CryptoKit `Curve25519.Signing`). The 32-byte public key is the rider's
  address on the network.
- **Proof of work.** An identity is valid when `SHA-256(publicKey ‖ nonce as big-endian UInt64)` starts with
  `Identity.powBits` zero bits (currently 20: about a second on a phone, a third of a second on a Mac, once per
  install). Peers reject cards whose work doesn't check out, and check it before the signature, so minting
  thousands of throwaway identities costs real compute. When the figure is raised, an existing identity keeps its
  key and searches for a new nonce (`Identity.meetingWork`): nobody's identity changes.
- **Short ID:** the first two bytes of `SHA-256(publicKey)` in upper-case hex, e.g. `3F2A`. It tells apart riders with
  the same name, and stands in for hidden names ("Rider 3F2A").

## 2. Networks and topics

- **Network ID.** `bikar-main-2` is the real network; `bikar-test-2` is for the swarm simulator and tests. Peers drop
  anyone on a different network. A fork that changes the riding rules should change its network ID.
- **Rendezvous topics** are 20-byte BitTorrent info-hashes: `SHA-1("bikarnet/<network>/<name>")`.
  - `net` is everyone on the network.
  - `channel/<index>` is everyone on a channel (for Bikar, a map: indexes from `MapLibrary`, 1-based; 128–255 for maps
    bikar.app's status file offers; 64–127 for maps riders add, section 7.3).

## 3. Addresses and finding peers

**Addresses.** A node has one UDP socket for IPv4 and IPv6 together. On the wire an address is a family byte (4 or
6), the address (4 or 16 bytes) and the port (2 bytes), all big-endian. On a network with IPv6 only, IPv4 peers are
reached through the network's NAT64 gateway: the node looks up `ipv4only.arpa` to learn the gateway's prefix
(RFC 7050) and sends to prefix + IPv4 address. Other peers always see and name such a node by its IPv4 address.

Four sources of peers, all running at once:

1. **Seeds and remembered anchors.** Addresses given in the build (`BikarNetwork.seedHosts`, empty for now), and
   the relay-capable peers at public addresses the node kept from its last session (up to 24).
2. **The Mainline DHT** (BitTorrent's, BEP 5), as a read-only client (BEP 43 `"ro": 1`).
   - Nodes `get_peers` and then `announce_peer` (with `implied_port: 1`) on `net` and on their channel's topic.
   - The IPv4 and IPv6 DHTs are separate (BEP 32). A node runs a client for each family its network has, both on
     its one socket, and asks for nodes of that family (`want: ["n4"]` or `["n6"]`).
   - Lookups repeat every 20–120 s, more often while a node has few links.
   - Bootstrap nodes: `router.bittorrent.com:6881`, `dht.transmissionbt.com:6881`, `router.utorrent.com:6881` and
     `dht.libtorrent.org:25401`, plus up to 64 nodes per family cached from the last session.
   - Observers (the monitor) look up every channel's topic but never announce.
3. **Bonjour on the local network.** Each node advertises `_bikar._udp` with TXT keys:

   | Key | Value |
   |---|---|
   | `p` | UDP port |
   | `e` | Comma-separated addresses in full: `192.168.1.20:6881`, `[2001:db8::1]:6881` |
   | `n` | Network ID |
   | `v` | `2` |

   Browsers greet each address. On the same machine they also try `127.0.0.1`.
4. **Peer exchange.** Linked peers send each other PEERS lists: the peers they reach directly, nearest the
   receiver first, each with up to three addresses. This is the only source that carries IPv6 addresses to IPv4
   peers and back.
   - Every new link gets a list straight away.
   - An address on the local network goes only to a peer on that network (2.8), here as in greetings.
   - After that, lists go out every 2 s while the neighbourhood fills in, and every 6 s once it has. Relay nodes
     send every 2 s to more of their links: they're the meeting place.

DHT and Bikar traffic share the socket. A packet starting with `d` (0x64) is a bencoded DHT message; `B1 4B` is a
signed Bikar packet and `B1 4C` a link packet.

## 4. Packets

There are two forms. Both are kept under 1,200 bytes, but for a big item (a hide list may hold 8 KB).

**Signed packets** can be checked by anyone, however they arrived. Greetings and items are signed:

```
offset  size  field
0       2     magic 0xB1 0x4B
2       1     version (2)
3       1     kind: 1 HELLO, 2 WELCOME, 3 ITEM
4       32    sender's public key
36      8     sender's clock, milliseconds since 1970 (big-endian)
44      n     payload
44+n    64    Ed25519 signature over bytes 0 ..< 44+n
```

**Link packets** go between two peers who have exchanged greetings. Everything frequent is one:

```
offset  size  field
0       2     magic 0xB1 0x4C
2       1     kind (section 5)
3       4     link id
7       4     counter
11      n     payload
11+n    12    link code
```

- **The link secret.** Two peers' secret is `HKDF-SHA256(X25519(mine, theirs), salt: "bikar-link-2", info: idA ‖ idB ‖ xA
  ‖ xB)`, 32 bytes, where A is the peer whose identity key sorts first, and `x` are the exchange keys each put in its
  greetings.
  - Since 2.1 a node makes a fresh X25519 key pair for each **link session** with a peer, and a new one when the
    session ends (the link drops or says BYE), so no two sessions share a secret. A peer that has forgotten us and is
    played a recording of our old greeting makes a new secret, which the recorded link packets don't match. The old
    secret goes when the session ends: a late or recorded packet of it can't bring the link back, only a new greeting. Greetings
    to an address it can't yet put a name to carry one key pair kept for the run; if the answer turns out to be from
    a peer it had already greeted with that peer's session key (two greetings crossed), it greets again with the
    session key and links on that answer.
  - A 2.0 node uses one key pair for the whole run. The formula is the same, so the two derive the same secret.
- **The link code** is the first 12 bytes of `HMAC-SHA256(secret, direction ‖ bytes 0 ..< 11+n)`. `direction` is one
  byte: 0 when A sends, 1 when B sends, so a packet bounced back at its sender fails.
- **The link id** tells the receiver whose packet it is without a 32-byte key in each one. The id on packets *to*
  a node is the first 4 bytes of `SHA-256(salt ‖ receiver's key ‖ sender's key)`, where `salt` is a 4-byte number
  the receiver chose for this run and sent in its greeting.
- **The counter** rises by one with every link packet a node sends to that peer. A receiver accepts a counter
  once, and nothing more than 64 behind the highest it has seen.
- Codes authenticate; they don't encrypt.

Receivers drop anything malformed, of another version, with a bad signature or code, or with a counter already seen.

**Cookies** are the third form, and the only unsigned packet a node sends to an address it hasn't proved:

```
offset  size  field
0       2     magic 0xB1 0x43
2       1     version (2)
3       16    cookie: the first 16 bytes of HMAC-SHA256(node's secret, sender's address ‖ sender's key)
19      8     echo: the time on the HELLO this answers
```

The secret changes every minute and the previous one is still accepted, so a cookie lasts one to two minutes. A
node that gets a cookie for a HELLO it sent to that address (or another port on the same host) in the last 30 s greets
again with the cookie in it (flag 8), out of the same budget as any greeting (section 6.1). Each HELLO is answered
once, and a cookie from anywhere else gets nothing: a cookie forged from someone else's address can't make a node send
them anything.

### Making a link

```
A → B   HELLO     signed
B → A   WELCOME   signed; echoes the HELLO's time
A → B   any link packet (a PING, in practice)
```

- B answers a HELLO with one WELCOME and commits to nothing. It counts A as linked only when a link packet from A
  passes its code, which proves A received the WELCOME and holds the key it claims.
- **No answer is bigger than the greeting.** A HELLO sent straight to an address carries up to 128 bytes of padding
  after the profile (ignored by the reader). B answers an address it hasn't proved with a WELCOME only if the HELLO
  is at least as big; otherwise, and whenever B is busy (section 6.1), with a cookie. A HELLO carrying B's cookie
  has proved its address and gets a WELCOME whatever its size. A HELLO carried by a relay is never padded and never
  needs a cookie.
- A accepts a WELCOME only if `echo` is the time on a HELLO it sent in the last 30 s **to the address the WELCOME comes
  from** (or another port on the same host; through a relay, if it came through one), and only once.
- Both sides may send HELLO at once (that's how hole punching works); each answers the other and both link.
- **A peer's address has to be proved (2.8).** A genuine packet shows who sent it, not where they are: a peer can write
  someone else's address on its own packets. So when a link is made, and when a linked peer's packets start coming from
  an address the link isn't at, the node sends that address a PING whose 8 bytes are a random number, at once and then
  each second up to six times. The PONG that echoes the number, whichever way it comes, makes that address the link's.
  - Until then a link that has moved stays at its old address (or on its relay), and a new link sends the peer nothing
    but PINGs, PONGs and BYE, at most 8 in a burst and 4 a second to one address. A new link's card and first PEERS
    list go as soon as it's proved: one round trip later than before 2.8. A link never proved is let go after 15 s.
  - A PING from an address that isn't the link's proved one is answered to that address.
  - That is how a rider changes network mid-ride, and why neither a recorded packet nor a linked peer's own can point a
    link at anyone else. Versions before 2.8 move a link on the first genuine packet from a new address.
- A HELLO from a linked peer with a different exchange key means it restarted (or is a replay). The old link
  carries on until a link packet proves the new secret; then the new one takes over. A HELLO from a linked peer dated
  before another it has sent this session (by its own clock, never ours) is a recording: its card, flags, channel and
  addresses are ignored, and it doesn't replace a newer HELLO's secret for 10 s (2.8). It's still answered, so a peer
  whose clock was set back can always link.
- A HELLO or WELCOME whose link id (above) is the same as another linked peer's is dropped (2.8).

Greeting payload (HELLO and WELCOME), big-endian; strings and the profile carry a length first:

```
u8    role          0 peer, 1 observer, 2 relay
u64   pow           proof-of-work nonce
str8  network
str8  app
32    exchange key
u32   link salt
u8    channel       0 = none
u8    flags         1 has a position, 2 will relay, 4 `seen` follows, 8 `cookie` follows, 16 profile withheld (2.1),
                    32 archive server, 64 ledger client (2.6, section 7.6)
f32   position
u8    n, then n addresses (at most 4): where the sender might be reached
u64   echo          WELCOME: the HELLO's time. HELLO: 0
addr  seen          WELCOME, if flag 4: the address the HELLO came from
blob16 profile      the app's own card (for Bikar, a `PeerCard` as JSON)
16    cookie        HELLO, if flag 8: the receiver's cookie
...   padding       anything else, ignored
```

A profile over 1,024 bytes is refused (a Bikar card is a few hundred).

**The card only once a link is proved (2.1).** The profile (for Bikar, the rider's name, flag, age band, mass and
category) goes only to a peer whose link is proved:
- A greeting to an address that hasn't proved itself (a HELLO to an unlinked peer or a new address, a WELCOME to one,
  a HELLO through a relay to an unlinked peer) sets flag 16 and carries an empty profile. It's padded to the size it
  would have had with the card, so the cookie rule above still applies.
- As soon as a link is proved (a WELCOME answering our HELLO, or the peer's first genuine link packet), each side sends
  the other a HELLO with its card, the way its link packets go: to the peer's proved address, or through its relay.
  Every version takes a HELLO from a linked peer, so a 2.0 peer gets the card this way too.
- A receiver that sees flag 16 keeps the profile it holds for that peer. A 2.0 receiver takes the empty profile as
  empty (and shows nobody until the card comes), so a 2.1 node sends a **linked 2.0 peer** its card in every greeting,
  wherever it goes, as 2.0 does. A peer is 2.1 once a greeting from it has had flag 16.
- A card change goes to linked peers the same way (`updateCard`).

## 5. Messages

Link packet kinds:

| Kind | Name | Payload | Sent |
|---|---|---|---|
| 1 | PING | sender's clock (8) | When nothing has gone to a linked peer for 9 s, and to confirm a new link. With a random number for the clock, to an address that has to prove itself (2.8, section 4) |
| 2 | PONG | the PING's clock (8), sender's clock (8) | In reply, always the PING's first 8 bytes as they came; gives round trip and clock offset |
| 3 | PRESENCE | channel (1), position f32, then the app's bytes (for Bikar, `RiderState`) | By distance (§6) |
| 4 | PEERS | count (1), then entries: key 32, role with bit 7 "will relay" (1), channel (1), position f32, n (1), n addresses (≤ 3) | Peer exchange |
| 5 | GETPEERS | empty | Observers' crawl, a few peers a second: each link every 15 s, or 45 s once an observer has more than 500 (2.7). An observer keeps who each answers that it reaches, for a map of the network |
| 6 | INTRODUCE | target key (32) | To a mutual peer: tell them I want to link |
| 7 | INTRODUCED | PEERS-style entry for the requester | From the mutual peer to the target, who greets every address in it at once |
| 8 | RELAY | target key (32), then a whole packet for the target | To a peer directly linked to the target |
| 9 | RELAYED | source key (32), then the same packet | From the relay to the target |
| 10 | RELAYFAILED | target key (32), reason (1): 1 not linked to the target, 2 neither end has a seat, 3 every seat is taken | At most once a second to each sender |
| 11 | GOSSIP | hops left (1; more than 3 is read as 3), then a signed ITEM | Spreading an item |
| 12 | SUMMARY | channel (1), n (1), then n × {bucket u32, count u16, checksum u64} | Every 3 s, to two links (§6) |
| 13 | IDS | channel (1), bucket u32, from id (8), up-to id (8), n (1), n × id (8) | In reply to a SUMMARY that differs |
| 14 | WANT | n (1), n × id (8) | In reply to IDS |
| 15 | BYE | empty | Leaving, or dropping a link |
| 16 | RELAYREQUEST | empty | Asking a relay for a seat, or to keep one |
| 17 | RELAYGRANT | allowance in bytes a second u32, lifetime in seconds u16 | The relay's yes |
| 18 | RELAYDENIED | reason (1): 3 every seat is taken | The relay's no |
| 19–25 | OFFER, WANT, RECORDS, ACK, DIGESTS, ENTRIES, BUSY | The ledger's (section 7.6, docs/ledger.md) | Only to a peer whose greeting has flag 32 or 64 (2.6) |

**Items.** An ITEM is a signed packet whose payload is `topic (1) ‖ flags (1) ‖ channel (1) ‖ [to key (32)] ‖ body`.
Flags: 1 goes to every channel, 2 is addressed to one peer (`to` follows), 4 is durable. A node honours 1 and 4 only for
the topics whose scope (below) has them; an item that claims more is delivered and passed on as if it didn't. Bodies
are at most 1 KB (a hide list, 8 KB): the biggest real result or card is well under half that. A topic a client doesn't
know is passed on once, on its writer's map. Bikar's topics, with JSON bodies (UTF-8, sorted keys; clients ignore keys
they don't know):

| Topic | Name | Body | Scope |
|---|---|---|---|
| 1 | CROSSING | `CrossingMsg {race, kind: lap\|sprint\|kom\|finish, index, lap, time}` | The map, durable |
| 2 | THUMBS | `{to: hex key, race}` | Addressed to one rider |
| 3 | REPORT | `{target, nameHash, reason: offensive\|impersonation\|advertising}` | Every map |
| 4 | HIDELIST | `HideList` (signed inside by a maintainer key; since 2.3 it may name maps, section 9) | Every map, durable |
| 5 | RESULT | `ResultMsg {race, map, mode, name, flag, category, time?, laps, place?, points, avgPower, best20, best5, series?, bot?, ageBand?, gender?}` | The map, durable |
| 6 | LAP | `LapMsg {map, lapTime, at, name, flag, category, avgPower, best?}` (`best`: the rider's best lap of the course so far, 2.6) | The map; re-shared later as map records |
| 7 | START | `StartMsg {race, at}` | The map, durable: a private race that waits for its riders starts at `at` (section 7) |
| 8 | RATING | `RatingMsg {map, route, stars, rides, pow, proof: {distance, duration, laps, samples, at}}` | Every map, kept by phones for a year and handed on (2.5, section 7.5) |
| 9 | RIDDEN | `RiddenMsg {map, course, version, rides, laps, metres, days, proof}` (section 7.6) | None: a ledger record only, never gossiped (2.6) |
| 10 | TALLY | `TallyMsg {subject, issued, …}` (section 7.6) | None: a ledger record only, never gossiped (2.6) |

`map` in RESULT and LAP is the map's id (`london`), or for a map a rider added, its route and its map's whole ID,
`<route>@<64 hex>` (section 7.3), so records are kept per map ID: up to 128 bytes since 2.2 (64 before, so older
versions leave those out).

### RiderState (39 bytes, or 43 with `sentAt`; big-endian)

```
0  u32  seq          unused since version 2 (the link counter orders packets); sent as 0 or anything
4  u8   map          map index (0 = not riding; 64–127: a map a rider added, section 7.3)
5  u8   mode         RideMode raw value; top bit: ready, in the pen of a private race that waits for its riders
6  u64  race         first 8 bytes of the race ID (0 = free ride)
14 u16  lap
16 i8   line         -1 = main road, else the fork whose alternative the rider is on
17 f32  s            metres along that line
21 f32  progress     main-road-equivalent metres since the start of lap 0
25 f32  speed        m/s
29 u16  power        W (3-second average)
31 u8   cadence      rpm
32 i8   lane         across the road in tenths of a metre, + right (±12.7 m); drafting lanes are 1.6 m wide, -2 … +2
33 u8   flags        1 drafting, 2 sitting in, 4 tucked, 8 sprinting, 16 finished, 32 paused, 64 eliminated, 128 in pen
34 u8   matches      W′ balance, 0–255
35 f32  raceTime     seconds since the race started (negative before)
39 u32  sentAt       optional: when the state was made, network time in milliseconds, the low 32 bits
```

A reader takes the first 39 bytes and ignores any it doesn't know after them. With `sentAt` it can tell how old a state
is, however late it arrived; the value wraps every 49 days, so only its difference from now means anything.

### PeerCard (the profile in a greeting)

```
name, flag, role (rider | observer | node), jersey, accent, helmet, pattern, category ("A"–"D"),
massKg (rider + bike, to 2 kg), app, network, pow (the proof-of-work nonce), nameSince (last rename, seconds since 1970),
shorts?, socks?, shoes?, bike?, skin? (optional kit colours, 0xRRGGBB),
bot?, botOperator?, botStyle?, botWkg?, botCast?, botFill?, botSlot? (optional, bots only; see section 8),
categoryPoints? (optional, 0–9),
ageBand?, gender? (optional; see below),
hosts? (optional, people only: this rider's device fills races with bots; section 8.1),
worlds? (optional, people only: world titles claimed; section 7.4),
node? (optional, nodes only: what runs it, `server` | `relay` | `tool`; 2.7)
```

`pattern` is the jersey's design, by its id in the kit's catalogue (`Bikar/Resources/Kit/jerseys/jerseys.json`;
AGENTS.md, "Jerseys"): 1–40 of `a–z 0–9` in words joined by hyphens. 0.9.0 (2.0) knows `solid`, `stripes`, `chevrons`,
`checker`, `flames`, `lightning`, `rainbow`, `polka` and `green`, and draws any other id as a plain jersey in `jersey`;
so does any version for a design it doesn't have yet. A version with the catalogue draws the design in the card's
`jersey` and `accent` (its trim). The jerseys that are won (`neon`, `polka`, `green`) can't be claimed this way: from
2.4 a card that names one is drawn plain. So is `rainbow`, which only 0.9.0 has (a rider on it may still send it): its
bands are the UCI's, and the world champion's jersey is `neon`. A 0.9.0 phone draws `neon` as a plain jersey in the
card's colour, as it does any id it doesn't know. Bots wear only the six that every version draws.

Colours are 24-bit RGB numbers. The optional kit fields were added after version 1.0 shipped: older versions ignore
them, and a card without them draws with the default shorts, socks, shoes, bike and skin. A kit change while online
is sent as a fresh card to linked peers (`PeerNode.updateCard`), and so is a promotion.

`category` is the rider's **racing category** (section 7.1). For people it's earned: placed from their declared W/kg,
then promoted by results and by measured power, never demoted. For bots it comes from `botWkg`. It's a claim, like
everything on a card; peers check it against what they can see (section 10). `categoryPoints` is how many category
points the rider has towards the next category, for the rider sheet ("Cat C · 6/10"); older versions leave it out.

`ageBand` is for the age rankings inside every race (section 7.2). `gender` is sent only by versions before 0.9;
readers accept it, and no ranking uses it.

| Field | Values | Meaning |
|---|---|---|
| `ageBand` | `U30`, `30-39`, `40-49`, `50-59`, `60-69`, `70+` | The rider's age band by racing age: the age they turn this calendar year. |
| `gender` | `F`, `M` | Sent only before 0.9; not used. |

Both are optional. The app keeps a year of birth on the phone and sends only the band, never the year; a rider who
hasn't given a year of birth sends no `ageBand`. Clients treat a value they don't know as not given. RESULT carries the
same two fields, so riders who finished and left still rank. Bots send an `ageBand` too (section 8).

The bot fields:

| Field | Type | Meaning |
|---|---|---|
| `bot` | bool | `true` on every bot's card. Absent (or false) means a person. |
| `botOperator` | string | The short ID (section 1) of whoever runs the bot: their Mac app's or `bikar` tool's own identity. Lets anyone count bots per operator. It's a claim, not a proof. |
| `botStyle` | string | How it rides: `climber`, `sprinter`, `rouleur`, `puncheur`, `time-trialist`, `all-rounder` or `pace`. |
| `botWkg` | number | Its ability in W/kg: what a `pace` bot holds, otherwise its threshold. |
| `botCast` | string | The cast member it plays (`BotCast`, e.g. `mara`): its name, kit, voice and racing traits are the same on every device, whoever runs it. Bots outside the cast leave it out; their traits come from their key. |
| `botFill` | string | A fill bot (section 8.1): the first 8 bytes of the race it was made for, as 16 hex digits. |
| `botSlot` | integer | A fill bot's place in that race (1–40; 1–20 before 2.7). |
| `node` | string | What runs a `node` card (2.7): `server` (Bikar Server), `relay` (bikar-relay) or `tool` (the `bikar` tool), up to 16 bytes, so servers can count each other. Before 2.7 there's none, and a node is known by its default name ("Bikar Server …", "Bikar relay …"). |

## 6. Who sends what to whom

- **Linking.** A peer links to every peer within 600 m of it on its channel, up to twice `maxLinks` (40) in a dense
  bunch, plus two relay-capable peers wherever they are, plus about 10 others elsewhere to keep the network in one
  piece.
  - Over budget, it drops distant links first, never its two relays.
  - Observers and relay nodes link to everyone they can, a relay node up to its limit (`maxLinks`, 1,000 by default, and
    its few observers on top; 2.8): past it a HELLO goes unanswered, and a link that finds no room is sent BYE. Once
    three quarters are taken, an IPv4 address (or IPv6 /48) that already has a quarter of them, and at least 32, gets
    no more. A link that's made is never dropped for it.
  - A node links at most 4 observers at once (16 on a relay node), on top of its riders, and never greets one itself.
- **PRESENCE rates** depend on the distance along the channel (the short way round a loop):

  | How far the peer is | Rate |
  |---|---|
  | Under 60 m | 4 Hz |
  | Under 400 m | 2 Hz |
  | Elsewhere on the same channel | every 1.5 s |
  | On another channel | every 6 s |
  | Observer | every 2 s |
  | Relay node | every 10 s |

- **Getting through NATs**, in order, for a peer we want and don't have:
  1. HELLO to every address known for it (IPv6 and IPv4), once a second.
  2. On the second try, INTRODUCE through a mutual peer, so both sides greet at once.
  3. From the third try, also HELLO through a relay: a mutual peer, preferring ones that offer to relay, then the
     quickest. A direct answer, if one comes, wins.
  - After ten tries it gives up until the peer is heard of again.
  - A relayed link greets the peer's addresses again every 10 s (six times), then every 90 s, to become direct.
  - Linked over IPv4 when both have IPv6, a peer greets the other's IPv6 address; IPv6 is then kept while it's alive.
- **Relays.** A relay must be directly linked to both ends; packets never cross two. A node relays if it's a relay
  node, or isn't on mobile data (`MeshConfig.relays` overrides).
  - **Seats.** A relay carries `relayBudget ÷ relayAllowance` peers at once (32 KB/s ÷ 8 KB/s = 4 on a phone or Mac;
    Bikar Server, `bikar node` and bikar-relay default to 1 Mbit/s, 16 seats). A peer gets a seat with RELAYREQUEST and keeps it
    by asking again within 90 s; a full relay answers RELAYDENIED, and the peer tries its next relay and asks this
    one again a minute later.
  - **When every seat is taken** (2.8), a peer that asks gets the one that has carried nothing for longest, if that's a
    minute or more. Failing that, if one IPv4 address (or IPv6 /48) holds more than half the seats, and at least two
    more than the asker's, it gets the newest of those. Whoever had it is sent RELAYDENIED. Many riders on a mobile
    network share an address, so an address's count is never a reason to refuse a free seat.
  - **Who pays.** A RELAY packet is charged to its sender's seat. A sender without one rides on its target's seat
    only to answer it: a greeting (one a second from each sender to each holder), or anything once the holder has
    sent to that sender through the relay in the last minute. So a peer on a strict network takes one seat and its
    neighbours' replies ride on it, and nobody can spend a seat by sending its holder what it never asked for. (2.0
    relays charge the target's seat for anything; to a 2.0 peer the difference only shows as fewer packets carried
    for strangers.)
    A peer that knows it's on a strict network asks ahead of need; others ask only after RELAYFAILED reason 2 has
    come back several times (three for the peer of the pair whose key sorts first, seven for the other).
  - **What's carried** (2.10): link packets, and HELLOs and WELCOMEs signed by whoever sent the RELAY. Anything else is
    dropped.
  - **Each seat is a token bucket**: it fills at the allowance and holds two seconds' worth. Packets are counted as
    well as bytes, one a second for every 64 bytes a second of allowance. PRESENCE is carried only while more than a
    quarter of the bucket is left; greetings and every other link packet may use all of it, so a race's messages get
    through when position updates don't.
  - **Peers reached through a relay cost less.** They're sent PRESENCE half as often (2 Hz under 60 m, 1 Hz under
    400 m, for the nearest twelve; every 3 s beyond), no PEERS lists, and a node holds at most `maxRelayedLinks`
    (16) such links, keeping the nearest. From 2.8 a greeting that comes through a relay goes unanswered if its sender
    would only be let go again for a nearer one (earlier versions link it and drop it, over and over).
  - On RELAYFAILED reason 1 or 3, or when the relay's link dies, the sender moves that link to another mutual peer.
- **Repair.** A direct link silent for 12 s is greeted afresh and re-introduced; at 18 s it falls back to a relay.
  A node whose own network changes greets every linked peer and asks mutual peers to introduce it again.
- **Liveness.** A link dies after 30 s without a genuine packet.
- **Items.**
  - A new item is flooded with 3 hops: each node passes it once to every link it concerns (peers on the item's
    channel, or everyone for an every-channel item; observers and relay nodes get all of them). A frame claiming more
    hops is read as 3. Nodes deduplicate by the first 8 bytes of the SHA-256 of the signed packet, which is the item's
    id.
  - An item addressed to one peer goes straight there if linked, else is flooded, and only the addressee is told.
  - **Durable items** are kept for 20 minutes by everyone who receives them. Every 3 s a node sends two links a
    SUMMARY: for each 30-second bucket of the items' own timestamps, a count and the XOR of the ids. For each bucket
    that differs, the receiver replies with IDS (the ids it holds in a stretch of that bucket; a busy bucket is
    several stretches). The first node sends the items the other lacks and a WANT for the ones it lacks itself.
    An item a node didn't keep, or let go to make room, stays listed (in SUMMARY and IDS) until it's out of date, so
    nobody sends it again; a WANT for it gets nothing (2.8).
    Items dated more than 2 minutes ahead of the receiver's clock aren't kept.
- **Clocks.** WELCOME and PONG give round-trip and offset estimates. A node's network clock is the median of its linked
  peers' clocks and its own (its own plus the median of their offsets and 0), halfway between the middle two when there's
  an even number (2.8). So riders linked to one another agree on the time, a wrong clock is put wholly right by two or
  more right ones, and two riders alone meet halfway. Observers, and any peer more than 10 minutes out, are left out.
  - Whoever answered the greeting pings a new link once, as whoever greeted has timed it by the WELCOME (2.8).
  - Offsets are always between the peers' own clocks, never corrected ones, so no packet differs. Versions before 2.8
    move only half the median: one whose clock is out by `e` stays `e`/2 out among riders who are right, whatever they
    run. Riders whose clocks are right have the same time on either version.
- **Health.** A node reports `NetHealth`: offline, blocked (nothing at all has come back from the internet in 20 s),
  searching or connected; and the kind of NAT it's behind, from the addresses peers say they see it at (the same
  from two peers is an ordinary router, different ports a strict one, an unasked greeting an open one).

### 6.1 Defences

Every limit below is enforced by every node, so nobody has to trust anyone else to do it. Phones use the figures
given; relay nodes and monitors, which meet far more peers, answer ten times as many greetings, send twice as many, and
allow ten times as many item checks.

- **Greetings from strangers** (`MeshNode+Guard`). Cheap checks first: the network name and the proof of work
  (one hash), then at most 6 greetings in a burst and 1 a second per address, and 60 and 20 a second per IPv4 address or
  IPv6 /64 (a WELCOME answering our own HELLO, or a linked peer's HELLO: 20 and 5 a second per address). Only then the
  signature, and after it at most 10 and 1 a second per identity, so nobody can use up a rider's greetings by putting
  their key on forged ones (2.8). HELLOs no newer than the last from that identity, which may be recordings, have the
  same allowance again of their own. A greeting over 2,048 bytes is dropped. Key exchanges for addresses not yet proved
  (and for greetings carried by relays) are limited to 40 in a burst and 20 a second, and
  those one relay carries to 30 and 10 (2.9); past the first the node is
  **busy** for 10 s and answers every unproved greeting with a cookie (at most 200 a second). Forged addresses
  never come back with the cookie, so a flood of them costs a hash and a 27-byte packet each.
- **Peers known only from a greeting** are forgotten after 60 s if they haven't linked, and at most 512 are held
  (4,096 on a relay node or monitor), the oldest going first.
- **Peers known from peer lists and introductions** that aren't linked: at most 256 from any one peer's lists and
  4,096 in all (4,096 and 20,000 on a relay node or monitor); names past that are ignored. Private and loopback
  addresses are taken only from a peer on the same local network (a greeting's own addresses likewise), so nobody on
  the internet can have a node greet machines on its own network.
- **Greetings we send** to an address that isn't a linked peer's: at most 5 in a burst and 1 a second per address,
  40 and 5 to any one IPv4 address or IPv6 /64 on the internet, whatever the ports (2.9), and 120 in a burst and 60 a
  second in all, checked before anything is signed. At most 64 addresses of one such place are tried at a time. Answers to cookies count too.
  An address known only from what a peer said (a peer list, an introduction, or a linked peer's own greeting) also counts
  against whoever said it: 120 in a burst and 2 a second for each peer's word (2.10). The addresses a stranger's HELLO
  gives for itself are kept until it's linked and not greeted before, and a peer known only from its own HELLO is
  answered, never greeted (2.10). So what a node can be made to send a third party is a trickle. Nor can a linked peer
  aim its link at anyone: an address it hasn't proved gets only pings (section 4).
- **Answers to a linked peer** (2.8): IDS and the items sent for IDS and WANT come out of 128 KB in a burst and 32 KB a
  second per link, and 512 KB and 128 KB a second in all (ten times that in all on a relay node or monitor). What's over
  is asked for again at the next SUMMARY. An id named twice in a WANT is answered once. GETPEERS is answered 3 times in
  a burst and once every 5 s per link.
- **Introductions** (2.9). A node passes on an INTRODUCE 3 times in a burst and once every 5 s for the same two peers,
  200 and 5 a second for one asker, and 100 and 20 a second to one target: without that, a few peers could have a relay
  flood another, which would cut the relay off for it. INTRODUCED is taken 100 times in a burst and 10 a second from
  one introducer, and 4 and one every 2 s for the same peer introduced.
- **SUMMARY and IDS** (2.9): 8 in a burst and 1 a second, and 60 and 10 a second, from each link: each makes a node go
  through what it holds.
- **PRESENCE** over 256 bytes of the app's own is dropped (2.8): one is kept for every link.
- **DHT pings** are answered only with a reply no bigger than the ping, at most 20 a second. A node's DHT queries
  carry 4 random bytes of transaction id, and an answer counts only from the node it was sent to.
- **Linked peers**: at most 400 link packets in a burst and 200 a second each. Items: 200 in a burst and 40 a second
  per link, and 600 signature checks in a burst and 300 a second in all; items over these are dropped unchecked and
  arrive later through reconciliation. So are items by writers a node hasn't met (never greeted, no item taken from them
  in 20 minutes) over 200 in a burst and 4 a second per link (2.10): a key alone costs nothing to make. Duplicates are free. A link's GOSSIP frames (400 in a burst, 200 a second) and
  the packets a relay carries to us (400 in a burst and 200 a second from each sender by each relay, as who sent
  one is only the relay's word (2.9); 4,000 and 2,000 through each relay) are dropped over their limits but never earn the link points (nor do INTRODUCED, SUMMARY or IDS): what it passes on, or carries, isn't its doing.
- **Items that no longer count** (2.8): a CROSSING, RESULT or START signed over 21 minutes ago, a THUMBS or REPORT over 3,
  and a HIDELIST no maintainer signed, are dropped once their signature is checked: not delivered, kept, passed on or
  charged to their writer. The link they came by isn't blamed.
- **Writers**: 40 items in a burst and one every 2 s per writer, counted after the signature check (so nobody can
  spend someone else's allowance, or have a writer muted for what they never signed). Items dated more than 30 s from
  now (old ones being caught up on, or played back) have an allowance of their own, 100 and one every 2 s (2.8). Items
  over either are dropped. A writer with 30 dropped within 2 minutes from the first is **muted** for 10 minutes: its
  items are dropped unchecked.
- **The store** keeps at most 100 durable items and 64 KB per writer, 5,000 in all and 4 MB (50,000 and 40 MB on a relay
  node or monitor). When it's full it lets go a sixteenth: the oldest items of the writers who hold most (2.8; earlier
  versions keep nothing new). Of HIDELISTs with the same body it keeps the newest, and of two signed at the same moment
  the one with the larger id, so every node keeps the same one.
- **Points.** A linked peer gets points for what no honest node does: 50 for an item with a bad signature (honest
  nodes check before passing on), 20 for a malformed item, 5 for an empty gossip frame, 0.2 per link packet over its
  limit, 100 for being a muted writer. Points fade at 1 a second. At 100 the peer is sent BYE, forgotten, and
  ignored for 10 minutes (its greetings, its items, and mentions of it in peer lists). Only packets that passed their
  link code count, so nobody can get an honest peer cut off by forging packets in its name.

## 7. Races

- **Events.** An event (`EventSpec`) is pure data: mode, map, laps or minutes, start time, workout, private nonce,
  series and category.
- **Race ID:** `SHA-256("bikar-race|<network>|<rulesVersion>|<mapID>|<map physics hash>|<mode>|<laps>|<start>|<minutes>|<workout>|<nonce>|<series>|<category>")`,
  where `<category>` is `A`–`D` for a category race and `open` otherwise. Riders with a different map version or
  rules version get a different ID and never meet in a race. STATE, CROSSING, THUMBS and RESULT carry the first 8
  bytes of it. On a map a rider added, `<mapID>` is the route's id in the app (`<route>@<first 12 hex of the map's
  ID>`) and the string ends `|wad <the map's whole ID>` (2.2), after any `|waits`, `|special` and `|worlds`, so everyone
  in the race has exactly the same file: physics, gradients and finish lines. The World Championships add
  `|worlds <month>` ("2026-11"; section 7.4) after any `|special` (a race is never both). A heat (2.7) ends
  `|heat <the scheduled race's start>`, after everything else.
- **Heats** (2.7). A rider who joins a calendar race more than 20 s after its start, with no person racing it, races a
  heat of it instead: the same race (map, laps, mode, category) starting at the next whole minute at least 40 s away
  (`EventSpec.heatStart`), with `start` the heat's and `|heat <scheduled start>` in its ID. Bikar Servers fill it as
  any race (section 8.1), finding it among the few heats a race under way could have (`EventCalendar.heats`: one a
  minute over the next four). A heat can be started until the calendar's next race begins; its result counts, but it
  earns no category points. With a person already racing, a late rider rides along, out of the results.
- **The public calendar** (`EventCalendar`) is a function of UTC time: one event every 30 minutes, with a weekly
  series stage every day at 19:00 UTC. Every map is on it: London and Lakeside get three of every five races, the
  group workouts and the series; the other slots tour every map in turn, a group ride then a race to suit the road.
  On the last Saturday of every month the 18:00 UTC race is the World Championships (section 7.4).
- **Private races** travel as an 11-character Crockford base-32 code (e.g. `BK4Q-7MZ9-H2X`), a link
  `bikar://race/<code>` (which opens the race in the app), or a QR code holding the link. The code packs, from the
  top: whether the race waits for its riders (1 bit), the mode (4), map index (5), laps (6), a minute since
  2026-01-01 UTC (23) and a nonce (16). Private races are open to everyone; an older code's trailing category letter
  (`-C`) is read and ignored.
  - **At a set time** (the first bit clear): the minute is the start.
  - **Waiting for its riders** (the first bit set): the minute is when the code was made, and the code can be joined
    for three hours. The nonce's low 6 bits are how many riders it waits for (0: none, it waits for everyone to be
    ready). Riders gather in the pen, and each can press Ready (the top bit of RiderState's mode byte). When a rider
    in the pen sees everyone there ready (two or more riders), or as many riders in as the race waits for, it sends a
    durable START `{race, at}` with `at` 10 s ahead on the network clock. Everyone in the pen starts at the earliest
    `at` they hear of. A rider who only hears of a start more than 20 s after it rides along, out of the results.
  - The race ID adds `|waits <n>` for a race that waits.
  - **On a map a rider added** (2.2), the code is 31 letters, `BK4Q-7MZ9-H2X-2ABCD-EFGHJ-KMNPQ-RSTVW`: the 11 above
    (their map number being the route's place in the map's `map.json`, from 0), then 20 more, 100 bits: the code's
    version (4 bits, now 1) and the first 12 bytes of the map's ID (96). Versions 2.1 and earlier read only codes of
    11 letters, or 12 ending in a category, so they refuse it ("That code isn't right") rather than misreading it,
    and do nothing with its link. A version that meets a code longer than 12 letters whose version it doesn't know
    (the top 4 bits of the 12th letter) says to update Bikar to join the race. The code finds the map among those on
    the device by its 12 bytes; the race ID then uses the whole ID.
  - **The links.** The QR code holds `bikar://race/<code>`; the message the app shares carries
    `https://www.bikar.app/race?code=<code>` (0.9.0 writes `/race/<code>`, which works too), whose page offers the app
    and opens the race in it (bikar.app's hosting can't serve an `apple-app-site-association` file, so it isn't a
    universal link). On a map a rider added, both add `?map=<the map's 64-hex ID>&get=<download address,
    percent-encoded>`, `get` only if its
    maker gave one. The map ID must match the code's 12 bytes, or the link is refused. `get` must be `https`; the app
    shows its host, downloads only once the rider says so (up to 64 MB, counted as it arrives; within 2 minutes),
    refuses a file whose ID isn't the link's, and asks again, with the file's author, size and host and the warning for
    a map the maintainers haven't signed, before adding it. A map's file can also travel by itself (AirDrop,
    Messages); opening it adds it, after the same question.
- **Race time.** Starts, crossings and results are all measured by the network clock (section 6), so a rider whose own
  clock is wrong starts and finishes with the others.
- **Whose messages count.** A race's CROSSINGs, RESULTs and START count only from a rider seen riding in that race: a
  peer with a card (so its proof of work checked), whose RiderState carried the race. One from a rider not seen yet
  waits (up to 64 each, 512 in all) and counts once they are. CROSSING, RESULT and START count for 21 minutes after
  they were signed, THUMBS and REPORT for 3 (how long the network remembers passing them on), so a copy played back
  later is refused; LAP records, hide lists and ratings are re-shared for good and checked by what's inside them. A phone keeps
  lap records only for maps it knows, from the last year, and series results for the last 8 weeks' series, at most
  2,000 each.
- **Standings** come from `RaceScoring.standings`, run identically on every phone over everyone's signed CROSSINGs:
  - **Scratch, crit, chase and hill climb:** finish time, then distance ridden.
  - **Points:** 5-3-2-1 at every sprint banner and summit, plus 10-6-4-3-2-1 at the finish.
  - **Elimination:** at each lap line before the last, the last rider over is out (the last tenth in big fields). A
    lap is settled once everyone still in has crossed it, or 60 s after the first rider did.
  - **In a category race,** an entrant whose card category is stronger than the race's is racing down and is left
    out. Riders racing up (a weaker card category) are in.
- **The ride leader** in group rides and your own **ghost** are pure functions of the event and of your best lap, so
  every phone shows them with no traffic at all. Everyone else on the road, bots included, is a peer.

### 7.1 Categories

Every rider has a racing category, A (strongest) to D, by W/kg: A from 4.0, B 3.2–4.0, C 2.5–3.2, D under 2.5.

- **Category races.** Each race on the public calendar (scratch, points, elimination, time trial, hill climb, crit,
  and the series stages) runs as four races on the same road at the same time, one per category (`EventSpec.race(for:)`).
  Each has its own race ID, so a rider only races, scores and sees standings against their own category, while
  everyone rides together and sees each other. Drafting in a race is only off riders in the same race.
  - Group rides and workouts stay open. The **chase** is one open race: its head starts are by category.
  - Private races are open to everyone.
- **Racing up.** A rider may ride a stronger category's race instead of their own (a C rider in the A race); their
  card keeps their own category. Racing down isn't allowed, and standings drop anyone who does.
- **Pens.** Before the start, riders wait in their race's category pen (in a chase, their own category's): pens are
  24 m apart just before the line, A at the front, and each rider's spot and lane come from their key
  (`EventSpec.penSpot`). Everyone starts from the line together; in a chase each category at its own time.
- **Earning a category** happens on the rider's own devices and only shows on the network as their card's
  `category` (and `categoryPoints`). The reference rules (`CategoryLadder`):
  - placed from declared FTP and weight;
  - **by results:** a finish in a calendar category race (your own or one you raced up into) earns category points:
    3, 2 and 1 for the podium in a field of 8 or more (bots count), one fewer each with 5–7 riders, two fewer with
    2–4, and last place never scores. Ten points in a category promotes you; the next category starts at zero.
    Private races earn no points;
  - **by performance:** a best 20 minutes over 105% of your category's W/kg ceiling, or 5 minutes over 120%, from any
    ride (solo or with others) in the last 60 days, promotes you after that ride;
  - nothing demotes you.
- **Bots** ride their own category's race, from their W/kg, and never race up.

### 7.2 Rankings within a race

Everyone keeps their category race: its standings, places and category points are exactly as above. Within each
race, `RaceRankings` also ranks:

- **each age band:** the riders whose card gives that `ageBand`.

(Versions before 0.9 also rank women, by `gender`.)

A ranking is the race's standings with only its riders in, in the same order, numbered from 1, so it's a pure
function of the standings and the cards, and every phone agrees. Bots count, as they do in the race. Riders who
haven't given an age band are in their race only. Results say each place, e.g. "4th Cat B · 1st 40–49". Category points
come only from the place in the race, never from these rankings, and the race ID doesn't
change: versions without the rankings race the same races and agree on everything in them.

### 7.3 Maps riders add (2.2)

A `.bikarwad` a rider added (AGENTS.md) has no network number of its own, and is never on the calendar or in free
rides with others. Its routes can be raced in private races (section 7):

- **Its channel** (and RiderState's `map`) is 64 plus the low six bits of the first byte of the map's ID: 64–127,
  numbers no built-in map (1–31) or status-file map (128–255) has. Two added maps can share one, so a rider on an added
  map counts only the riders whose RiderState carries the same race, whose ID covers the map's whole ID. The DHT topic
  is `channel/<number>` as for any map; observers, which look up channels 1–48, don't look these up.
- **Its name** in RESULT and LAP is `<route>@<the map's 64-hex ID>`: no built-in map's id has an `@`, and status-file
  maps' ids have 12 hex digits after theirs. A phone keeps lap records for an added map it has.
- **Older versions** (2.1 and before) and Bikar Server know no map at 64–127: they don't draw its riders or keep its
  results or records (Bikar Server lists its riders as "Map 64" and so on, and calls a private race's finishes as
  it does any private race's).

### 7.4 The World Championships and the neon jersey (2.4)

- **When and what.** The last Saturday of every month, 18:00 UTC: a scratch race of about 36 km (laps rounded as for
  every calendar race) on London and Lakeside month about (`Worlds.event`), run as four category races like any other.
  It's in the calendar's own rules, a function of the clock, so every client works out the same races with no server.
  A special can't take the slot (`SpecialEvent.make` refuses it, and the calendar passes over one that's there), and a
  special can't be a Worlds: only the calendar sets `worlds`, which goes into the race ID (`|worlds 2026-11`).
- **The title.** In each category's race, the first person over the line by the standings (section 7: signed CROSSINGs
  and RESULTs, counted only from riders seen in the race) is that category's world champion. Bots ride it and are
  placed like anyone, but a bot can't hold a title, so if bots are ahead the title goes to the best-placed person who
  finished. They wear the neon jersey (the catalogue's `worn: worlds` design, `neon`: Bikar's own, never the UCI's
  rainbow bands) over their own kit from that Worlds until the next one starts; a race leader's jersey still goes over
  it while it's held. Anyone who has won a Worlds wears neon cuffs (bands on the sleeves and collar) on every jersey,
  for life.
- **The claim.** A title is written `<month>-<category>` ("2026-11-B"). The winner's app keeps its titles in the rider's
  progress (synced to their other devices) and puts the newest eight on the card as `worlds`, newest first.
- **What a phone believes.** Every client that rode a Worlds race keeps who won it by its own standings when it left
  (`WorldsWitness`: title → winner's key, the newest 96). It draws a card's neon jersey, or its cuffs, only for a
  claimed title it saw that card's key win. Anything else on `worlds` is a claim it can't check, and it draws nothing.

**How much is verified.** The title comes from the same signed messages and rules as every race's standings, so the
winner's phone and every phone in that race agree on who won, as far as they saw the same messages. A phone that
wasn't in the race has nothing to check a claim against: no other rider signs the winner's result, so a card's
`worlds` alone proves nothing, and it isn't drawn there. Bikar Server can check claims for any race it watches by
keeping a `WorldsWitness` of its own (the rules are in BikarCore); it doesn't pass on what it witnessed.
Power is trusted as in every race (section 10).

### 7.5 Map ratings (2.5)

Maps riders add (section 7.3) can be rated, and only by riding them. The rules are BikarCore's
(`Multiplayer/MapRatings.swift`); bikar.app's map gallery shows the result (docs/map-gallery.md).

- **Earning a rating.** A ride of 5 km or more on one of a map's routes, at least one whole lap of it included, offers
  1–5 stars on its results. Its proof (`RideProof`) is the ride's distance, moving time, whole laps, the SHA-256 of
  its samples as saved (the samples stay on the phone; the hash commits to them) and when it ended. A proof must be
  plausible: 5 km or more, a lap or more, a minute or more, at most 30 m/s on average. Like power, it's a claim
  (section 10).
- **The item.** RATING (topic 8), signed by the rider when they give the stars, online or not:

  ```
  {"map": "<the map's 64-hex ID>", "pow": <the key's proof-of-work nonce>,
   "proof": {"at": 1800000000, "distance": 8120.4, "duration": 1503.2, "laps": 1, "samples": "<64 hex>"},
   "rides": 2, "route": "inferno-run", "stars": 4}
  ```

  `rides` is how many qualifying rides the rider has had on that version (a claim). `pow` makes a rating's key cost
  what a card's does: the nonce must give 20 zero bits with the key that signed it (section 1; fixed at 20, so ratings
  signed before the figure rises still count). A receiver takes a rating only if it's plausible, its proof qualifies,
  it's at most 1,200 bytes signed, it was signed in the last year and not more than 10 minutes ahead of the
  receiver's clock, and its ride ended in the 30 days before it was signed. One counts per rider per map version: the
  latest they signed (the same moment twice keeps the one held). A new version of a map is a new ID and starts unrated.
- **How ratings travel.** Scope everywhere, not durable: every node passes a new rating to all its links, whatever
  their map, but nobody keeps it in the 20-minute store. Phones keep ratings themselves (`RatingBook`: one per rider
  per map, a year, 4,000 at most, the oldest going first) and hand them on unchanged, as lap records are. When the node
  starts, a phone sends its rider's own ratings (up to 20) as new items, with three hops, so a rating given offline goes
  out the next time the rider rides with others; and 10 others' from the last 90 days, chosen at random, with none. To
  a peer that has just linked it sends its rider's newest 3 and 2 others'. A node passing on a kept item whose topic
  goes everywhere sends it to every link, not only to its own map's. `freshFor` is nil: a rating counts whenever it
  arrives.
- **Older versions** (2.4 and before) don't know topic 8, so a rating is to them what any unknown topic is: they check
  the signature, pass it on once to riders on its writer's map (channel 0: riders not on a map) and to observers and
  relay nodes, and ignore it. Had ratings been durable, every summary that held one would offer it again to a peer that
  can't keep it, every few seconds; they aren't, so older versions see each rating once in a while, never a stream.
- **Whose rating counts for how much** (`RatingWeight`) is decided by each device from what it has seen itself
  (`RatingWitness`: for each key, the first and last day it was seen on the network as a rider, how many different
  days, and whether its card ever said bot). A bot's counts for nothing; a key never seen, or first seen today, for a
  twentieth; it rises to 1 with the identity's age (full at 30 days since first seen) times its days seen (full at 8).
  Nothing in it is the rider's claim, so a throwaway identity can't make itself look old or busy: only being seen, day
  after day, does that. A device counts its own rider's rating in full.
- **Adding up** (`RatingTally`). For each map: the weighted mean of the stars, and for ranking a Bayesian average that
  starts from three phantom 3-star votes of weight 1, `(3·3 + Σ w·s) / (3 + Σ w)`; how many riders counted (weight above
  0), riders per star, and rides (each rider's claim, capped at 20). The same per route.
- **The signed summary.** A tally node (`bikar node`, which keeps every rating it hears and what it sees of riders in
  `~/.bikar/ratings/`, or `bikar gallery ratings`, which can also listen for a while) adds up the gallery's maps, leaving
  out each map's author's own rating, and signs the summary into gallery.json as `ratings` (`GalleryRatings`;
  docs/map-gallery.md has its shape and who may sign it). `issued` says which ratings it counts: those signed up to that
  second. A phone shows a map's summary plus the ratings it holds that were signed after `issued`, at their weights;
  with no summary, its own tally. A rider who re-rates after a summary is counted twice until the next one.

### 7.6 The ledger (2.6)

Some things outlast a ride: how many people have ridden each course, a map's stars, who won which race, the best laps.
The **ledger** keeps them, on volunteers' archive servers, with no server of Bikar's own. docs/ledger.md has all of it;
in short:

- A **record** is a signed ITEM, kept as its writer signed it. It fills a slot, `SHA-256("bikar-slot" ‖ writer ‖ topic ‖
  subject)` (16 bytes), and a newer one replaces it there. Records are topics 5 RESULT, 6 LAP (only with `best`),
  8 RATING, 9 RIDDEN (a rider's completions of a course: running totals, the days of the last 14 rides, the latest
  ride's proof, and the key's proof-of-work nonce, as a rating's) and 10 TALLY (a tally server's signed totals and the day's chain). Topics 9 and 10 never travel as
  gossip: their bodies are refused as gossip, and a node never sends them that way.
- **Greeting flags.** 32: an archive server (Bikar Server's relay node, `bikar node`), which keeps everyone's records
  and copies other servers'. 64: a ledger client, a device that keeps its own records in an outbox and offers them.
- **Link kinds 19–25** (OFFER, WANT, RECORDS, ACK, DIGESTS, ENTRIES, BUSY) go only to a peer whose greeting has flag 32
  or 64, so older versions never see one. A device offers its records to archive servers after a random wait and sends
  those asked for, a few packets a second; servers take records in, and answer, only as fast as their budgets allow,
  and say BUSY (with how long to wait) beyond them; servers compare their ledgers by a digest tree and catch up at their
  own pace.
- **Nobody fills a ledger alone (2.8).** A server takes from a device (flag 64 and not 32) only records the device wrote,
  and from gossip only those of a writer whose greeting it has had. New slots are limited to 10,000 a day from the
  devices at one IPv4 address or IPv6 /48 (past it an OFFER gets BUSY for an hour) and 500,000 a day from the archive
  servers at one, if the operator has named their keys (2.10: flag 32 is only a peer's word, so an archive server that
  isn't named is copied from as far as a device's day goes). A full ledger lets go a hundredth to make room: for a rider it has met (linked for five minutes, on a
  road), strangers' records first, the busiest keys' first; otherwise only from writers with more records than the
  newcomer, at most half the difference. It remembers what it let go and doesn't ask for it again. Records carry no
  proof of work of their own: older apps' results and laps couldn't.
- **Offers have to be kept (2.10).** A link may leave 80 records it was asked for unsent; past that its OFFERs get BUSY
  for a minute. Each it sends pays for two, and one is forgiven every ten seconds. Of the 64 offers a server keeps
  waiting, one place has at most 16.
- **Tallies.** A tally server (a maintainer's key, or one the map gallery's signed index names in `tallies`) adds the
  ledger up once a day and signs the totals: per course, per map, per rider, and a day record that chains the days.
  Other servers check a day by counting it themselves and saying whether they agree. A device fetches the few tally
  records it shows by slot, and believes only those signed by a tally key.

Each topic's **subject** is the protocol's (BikarWire's `LedgerWire.subject`), at most 256 bytes:

| Topic | Subject |
|---|---|
| 5 RESULT | `race`, 8 bytes big-endian |
| 6 LAP | `map` (the course's name on the network), UTF-8 |
| 8 RATING | `map` (the map's ID), UTF-8 |
| 9 RIDDEN | `<map>:<course>:<version>`, UTF-8 |
| 10 TALLY | `subject`, UTF-8 |

So every archive server files a record where every other does, whether or not it knows the game: `bikar-relay
--archive` keeps every record with a subject (a result or a lap only if it's a record at all, BikarWire's
`isLedgerRecord`). Which records are worth keeping beyond that is the game's (BikarCore's `Ledger/LedgerRules.swift`:
plausible bodies, the key's proof of work on a rating or a ride, a course's name), and a game node refuses a record
whose subject by those rules isn't the protocol's. A server asks for a record it then can't keep only once: it's
matched to the slot it was asked for by the version the other said it holds there, and that version isn't asked for
again. BikarNet keeps no knowledge of cycling.

## 8. Bots

While the network is small, people run **bots** to keep the roads busy: from the Mac app's Bots pane or with
`bikar swarm` (both use the engine in `Packages/BikarCore/Sources/BikarCore/Bots`). A bot is an ordinary peer in every
respect:

- **Its own identity**, with the same proof of work, kept by its operator so the same bot comes back with the same ID
  and name. Names say so ("Mara Bot", "Ava Bot 2") and pass `NameRules` like anyone's.
- **Its own UDP socket and peer node.** It finds and links to riders the same ways (DHT, Bonjour, peer exchange), sends
  STATE at the same rates, and relays like a phone. On one machine, a few bots advertise on Bonjour (and, with the DHT
  on, every bot announces there); the rest are introduced through them.
- **It rides the same lap with the same physics** (`LapRider`, `LaneDraft`, `WPrimeBalance`): power from its W/kg and
  style, shaped by the gradient, the banners and the finish, with drafting, sitting in and a W′ reserve.
- **It races by the same rules.** It joins calendar events on its map (a share of an operator's bots, chosen by a
  hash of the bot and the event), each race in its own category's race (from `botWkg`): in its category's pen with
  the `inPen` flag before the start, then CROSSING for every lap,
  banner and the finish, eliminations from `RaceScoring`, and a RESULT with `bot: true`. Then it goes back to riding
  laps. Group rides and workouts: it rides the leader's pace, and leaves the group for a race's pen when one is due
  (group rides run into the next slot).
- **It doesn't send LAP records**, so map records stay people's.
- **An age band of its own**, on its card and results like anyone's: its operator sets the range of ages, and the
  share of women among the bots (each is a woman or a man for good, with a name to match and a lighter body if a
  woman; this isn't on its card), and its age is fixed by its key.

- **It races with a race brain** (`RaceBrain`): it reads the groups and moves around it from what anyone watching
  could see (positions and speeds, never another rider's reserve), and decides about once a second whether to sit
  in, take a turn on the front, attack, cover a move, chase, bridge, sit up, or sprint. How it decides comes from its
  style (where it's strong) and six traits (aggression, patience, nerve, work rate, grudge, race craft). It tires
  through a race (each reserve emptied costs it 1.5% of threshold), has a form of ±3% a day from its key and the date,
  and a craftless bot makes real mistakes. Nothing adds power: no rubber-banding.

What clients do with the bot fields:
- Draw bots so nobody mistakes one for a person (the app draws them as robots: silver, with a visor in their kind of
  racer's colour and a reserve light across the back, from the state's `matches`, in their own jersey) and mark
  them in lists and standings, with what they're doing (read off their power, flags and reserve: `BotLook`).
- Count people and bots separately. Bots still count in race standings, can be drafted, and take thumbs up, hide and
  report like anyone. Results also give a rider's place among the people alone.

### 8.1 Fill bots

So that anyone who turns up to a calendar race gets one, races are **filled** with bots made for that race
(`FieldFill`): by Bikar Servers to **24** in a category race and **30** in the chase (open to every category), so that
once the pack splits there are still riders round every person's level; by riders' own devices, when no server has,
to **12** (2.7; before, 12 everywhere).

- **Places.** Each race has 40 numbered places (20 before 2.7: the first 20 are the same). Which cast member rides place *n*, and at what W/kg, is a pure
  function of the race ID: a SplitMix64 stream seeded with `race64` shuffles the cast (Fisher–Yates, `next() % (i+1)`)
  and walks the category's band by the golden ratio (D 1.70–2.44, C 2.52–3.14, B 3.22–3.94, A 4.02–4.80; the chase,
  being open, 1.80–4.60), rounded to 0.01 W/kg. Any first few places spread over the band.
- **Honest by check.** A fill bot's card says its race (`botFill`), place (`botSlot`), cast member (`botCast`),
  style and W/kg; every client works out the place itself and leaves a fill bot out of the standings if any of
  them doesn't match (`FieldFill.isGenuine`). It's still a claim about how hard the bot rides, like anyone's power.
- **Who fills.** Only when a person is in the pen, until the start. Bikar Servers (the Mac app's Fill races, `bikar
  swarm --fill`) first, from 180 s before the start, each after a short wait of its own (a hash of its ID and the
  race). Then riders' devices whose card says `hosts`, from 25 s before, the lowest key first and the next 6 s later
  if the pen is still short; a device runs at most 8, only on a network it would relay on (not mobile data) and not
  behind a strict NAT. A host fills the lowest free places whose cast member isn't already in the pen: a server to
  the race's field (24, or 30 in the chase), a device to 12.
- **Settling.** Two hosts can fill at once. A place held twice is kept by the bot with the lower key; if the pen has
  more than the race's field (24, or 30 in the chase), the highest places go first. Each host applies this to its own bots and takes out any that don't keep
  their place after 4 s. With no person in the pen, fill bots leave.
- **Afterwards** a fill bot sends its RESULT like any bot and leaves a minute after its finish.
- **Points.** Fill bots count in the field for category points, except bots your own device ran: a rider's place
  and field for points leave those out (`RaceRankings.pointsPlace`, by `botOperator`).
- **Practice races** (`EventSpec.practice`) are private races a device fills for its own rider; they never score.

## 9. Names and moderation

- **Names:** 2–16 characters of Latin letters (with accents), digits, spaces, hyphens, apostrophes and full stops. No
  links, at most four digits, no reserved words, nothing on the filter (`NameRules`).
  - Every client checks every name it **receives**, because anyone can build a client without the entry check.
  - A name that fails shows as "Rider 3F2A".
- **Hiding.** A client hides a name for its user:
  - when the user asks;
  - once riders at 5 different places have reported it: a report counts only from a rider linked to this client
    for 5 minutes and riding, and riders at one IPv4 address (or IPv6 /64), on the client's own network, or behind
    the same relay count as one place (`ReportOrigin`). So one person with many identities, or a bot fleet on one
    machine, counts once;
  - when a valid `HideList` lists the key or the name's hash.
- **Hide lists.** A `HideList` is valid when its `signature` (Ed25519 over `signedBytes`) verifies against one of
  `HideList.maintainerKeys`. Newer versions replace older ones.
  ```
  {"entries": [{"action": "hideName", "key": "<64 hex>", "nameHash": "<16 hex>"}],
   "issued": 1800000000, "maintainer": "<64 hex>", "signature": "<128 hex>", "version": 7,
   "maps": ["<64 hex>", …], "mapsSignature": "<128 hex>"}
  ```
  - `signedBytes` is `bikar-hidelist|<version>|<issued, whole seconds>` then `|<key>:<nameHash or empty>:<action>` for
    each entry in order, in UTF-8. `action` is `hideName` or `bar`.
    An entry may also hold a `note` from earlier versions. Nothing signs it, so a client drops it on reading and leaves
    it out of what it passes on (2.10).
- **Hidden maps (2.3).** A list may also name maps riders add (section 7.3), by their whole IDs (64 lower-case hex
  digits), in `maps`, with a signature of their own: `mapsSignature`, by the same key, over `mapsSignedBytes`,
  `bikar-hidelist-maps|<version>|<issued, whole seconds>` then `|<map ID>` for each map in order. A client takes the
  maps only when that signature verifies, and only what are map IDs (`HideList.hiddenMaps`). A map on the list is
  refused when its file is opened or downloaded, refused when a race's code or link offers it, never joined in a
  race, and taken off any device that has it (its files deleted, with a note to the rider). `bikar hide --map <ID>`
  adds one. A list without maps leaves both fields out, so its JSON is the same as before 2.3.
  - **Older versions still take it.** `signature` covers exactly what it did before 2.3, and clients ignore keys they
    don't know (section 5), so 2.2 and earlier check a list that names maps like any other, take its entries and
    ignore its maps. The maps' signature has its own prefix, so neither message can be read as the other, and it
    covers the version and date, so a list's maps can't be moved to another list.
  - **A copy that lost its maps.** A version before 2.3 passes on (and republishes from the status file) the list as
    it reads it, without `maps` and `mapsSignature`; that copy is still validly signed. So a client never lets a copy
    without signed maps replace a list of the same version that has them, and takes the whole list, maps and all, over
    such a copy of the same version (`ModerationBook.adopt`).
  - **One reading (2.9).** The signed bytes run the fields together with `|` and `:`. So that a list can't be cut up another
    way under the same signature, one with an entry whose `key` or `nameHash` holds either, or whose `nameHash` is there but
    empty, isn't believed; nor are its maps if one of them holds either. A map that just isn't an ID is left out.
  - **What the network carries (2.8).** A node keeps and passes on only a list signed by one of
    `HideList.maintainerKeys` (BikarWire, so relays check it too), and one copy of each (section 6.1).
  - A list must stay within an item's 8 KB to travel between riders: a map takes 67 bytes and a rider's entry about
    100, so about a hundred maps with a handful of riders. The status file carries it whatever its size.
- **What hiding does.** It changes only what that user sees; a `bar` entry also leaves the rider out of results. A
  hidden map is hidden on every device that takes the list.
- **A rider's own hidden maps.** A rider can also hide a map on their own device, by its ID (so every copy of its file
  is hidden), and bring it back in Settings. That never touches the network. Reporting a map writes an email to the
  maintainers (`support@bikar.app`) with the map's name, author, ID and the reason, for the rider to send; the app sends
  nothing by itself.

**Plausible values.** Every number a peer sends is a claim. Clients drop a card, message or position update with a
number that isn't finite or is out of any real ride's range (a time over 10^7 s, power over 5,000 W, a position
over 10^8 m, a crossing before the start), and any string over a couple of hundred bytes (`Plausible`). Code that turns numbers into whole ones
would otherwise stop on a hostile peer's 10^300.

## 10. What the protocol does not do (yet)

- **Get through a network that blocks UDP.** Some office, school and hotel networks do. With no servers there's
  nothing to fall back on; the app says the network is blocking it.
- **Work without anyone reachable.** Hole punching and relaying both need a peer the internet can reach unasked.
  `bikar node` on a forwarded port is one; so is any Mac or phone whose router lets greetings in.
- **Hide who's riding.** Anyone can look up the network's DHT topic and see the addresses announcing it.
- **Open ports on routers itself** (UPnP, NAT-PMP). It would make more home devices reachable.
- **No encryption, only signatures.** Ride data is meant to be shared with riders on the same map, so packets are
  authenticated but not encrypted. They hold what a rider shows others (a name, a weight, a position) and the sender's IP
  address, so an app should put nothing in them its rider wouldn't show a stranger.
- **Guarantee the time.** The network clock (section 6) is as right as the clocks of the riders a node is linked to. If
  most of them are wrong the same way, so is it; a rider on a version before 2.8 whose clock is wrong is only put half
  right.
- **Power is trusted, as on every platform.** Peers check what they can:
  - Each phone flags a rider whose speed stays well above what their claimed power and mass could produce on that
    gradient.
  - Each phone flags a rider whose position jumps further than their speed allows.
  - Flagged riders still ride, but are left out of that phone's standings.
  - Riders whose best 20 or 5 minutes break their category's W/kg ceiling are marked "out of category" (and an
    honest app promotes its own rider after that ride).
  - In a category race, a card whose category is stronger than the race's is left out of the standings (racing down).
  - A card's `ageBand` is a claim too, and nothing can check it; it only ever changes the age rankings, never the race,
    its places or anyone's category points.
  - Categories are earned on riders' own devices, so a modified client could claim a weaker one. The power checks
    above are what catch it, as on every platform.
  - A world title (`worlds`) is drawn only by phones that rode that Worlds and saw the claimant win it (section 7.4).
    Nobody else can check the claim, so nobody else draws it.
