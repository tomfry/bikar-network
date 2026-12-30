# bikar-relay

A relay for Bikar's network, for a server: the part of Bikar Server that helps riders connect, with no window or bots
(and no ledger, unless you ask for one). It runs on Linux (or a Mac), uses a little memory and almost no processor, and
needs one thing a home connection often can't give: a **public address with its UDP port open to the internet**.

Bikar has no company servers. Riders' phones find each other on BitTorrent's DHT and link directly, punching through
their routers. Riders on strict networks (some mobile data, offices, carrier-grade NAT) can't punch through to each
other, so they link to a relay that anyone can reach, and it passes their packets on. Every packet is signed or coded by its
sender, so a relay can't change what it carries. It stores no rides unless you turn on `--archive`, and runs nothing a
peer sends it.

## What it does

- Joins `bikar-main-2` as a volunteer node (role `relay`), announces itself on the DHT, links to anyone who greets
  it, and carries up to `--relay-kbps` for riders who ask (16 riders at once at the default 1 Mbit/s).
- Holds at most `--links` links (default 1,000), and as many as 16 monitors on top. When it's three quarters full, one
  address that already has a quarter of them gets no more.
- Keeps and passes on what Bikar's apps do: races' crossings and results, reports, the maintainers' hide list, map
  ratings (BikarWire's `GameTopic.rule`, the rules the app applies).
- With `--archive`, keeps the ledger too (`docs/protocol.md` section 7.6, "Keeping the ledger" below).
- Writes a status line every minute: peers and riders linked, riders carried now, seats taken, and today's riders
  carried, riding time carried, bytes and most at once. A rider counts as carried only while their traffic is
  moving through the relay (as Bikar Server counts it), not while they merely hold a seat.
- Keeps its key, its tally and what it learnt of the network in its state folder, so it's the same node after a
  restart.

## Running it

```
bikar-relay [--port 46881] [--relay-kbps 1024] [--links 1000] [--name "…"] [--network main|test]
            [--seed host:port,…] [--state <folder>] [--status-every 60]
            [--archive [--archive-gb 2] [--archive-peer <64 hex digits>,…] [--tally-key <64 hex digits>,…]]
```

As a service its options are in `/etc/default/bikar-relay` (then `sudo systemctl restart bikar-relay`), and stay there
when it's updated:

```
BIKAR_RELAY_ARGS='--relay-kbps 2048 --name "My relay"'
```

It never writes a new key over an old one. If its key file (`identity`) can't be read, it says so and stops; if it reads
but isn't a key, it's kept beside it as `identity.unreadable-…` and the relay makes a new one, and says so.

Healthy, it says `reachability open` and `seen from outside as <its public address>:46881` within a minute or two.

## Keeping the ledger

The ledger is what outlasts a ride (how many have ridden each course, a map's stars, results, best laps), kept by
volunteers' archive servers with no server of Bikar's own. With `--archive` the relay is one of them: riders' devices
hand it their records, and it copies other archive servers' and they copy its.

- **What it keeps.** Every result, best lap, rating, ride and tally record, in the slot the protocol gives it
  (BikarWire's `LedgerWire`), so it agrees with Bikar's own archive servers record for record. It applies the
  protocol's rules, not the game's: a record only the game's rules would refuse (a course name it doesn't know, a
  rating without its proof of work) is kept here, and Bikar's servers check every record again before they keep or
  count it, asking for one they refuse only once.
- **How much.** Up to `--archive-gb` on disk (default 2 GB, about 5 million records), in `archive/` in the state
  folder, and held in memory as well: keep it under half the server's memory (an Always Free Ampere server's 24 GB
  takes 8 GB happily; a 1 GB micro server, no ledger). The service may use only so much memory (`MemoryMax`, 512 MB
  without a ledger): `install.sh` raises it to suit `--archive-gb`. If it's too low the relay says so when it starts and
  stops the ledger at half of it, rather than be stopped itself.
- **From whom.** A device's own records only, and at most 10,000 new ones a day from one address. When it's full it lets
  go strangers' records before those of riders it has met (`known.bin`, beside the ledger).
- **Other archive servers.** It finds them on the network and they copy each other with nothing to set up. Anyone can say
  they run one, so it takes at most 10,000 new records a day from one address unless you name the server's key with
  `--archive-peer` (then 500,000). Name those you know: a new server catching up with a big ledger needs it. A relay's
  key is on the first line it prints when it starts.
- **Tallies.** Tally servers (the maintainers' keys, and those the map gallery names) write far more records than a
  rider. Name their keys with `--tally-key` so it keeps all of theirs; without them, it keeps the first 5,000 of each,
  as it would anyone's.
- Its status line adds the records held, their size, how many it has taken in and the archive servers it's linked to.

## What a relay keeps, and how to delete it

Everything is in the state folder (`/var/lib/bikar-relay` as a service, else `~/.bikar-relay`), which only the relay's own
user can read:

| File | What's in it |
|---|---|
| `identity` | The relay's own key |
| `tally.json` | What it has carried, today and since it started: totals, and the first 16 digits of the key of each rider carried |
| `network-cache.json` | Addresses to start from next time: DHT nodes, and up to 24 relays and riders' devices that relay (their IP addresses) |
| `archive/` | Only with `--archive`: riders' signed records (results, best laps, ratings, ride totals), and `known.bin`, the keys of riders it has met |

While it runs it also holds, in memory, the IP address, card and position of everyone linked to it, and the last 20
minutes' messages. They go when it stops. Its status lines, in the system's log, are totals: no names or riders' addresses.

To delete it all but the key, so that it's still the same relay:

```
sudo systemctl stop bikar-relay
sudo sh -c 'cd /var/lib/bikar-relay && rm -rf tally.json network-cache.json archive'
sudo systemctl start bikar-relay
```

Delete `identity` too and it starts again as a new relay. Records in a deleted `archive/` are still on the archive servers
that copied them, and it copies them back if it's started with `--archive` again.

## Building it

On a Mac (to try it): `swift build -c release --product bikar-relay` in the repository's top folder.

For Linux, from a Mac: a static binary that runs on any Linux of its architecture, with nothing to install there.
It needs the swift.org toolchain of the same version as Xcode's Swift and its Static Linux SDK (each version's address and
checksum are on swift.org/install; these are 6.3.3's):

```
# once: the toolchain (from swift.org/install/macos) and the SDK
swift sdk install https://download.swift.org/swift-6.3.3-release/static-sdk/swift-6.3.3-RELEASE/swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz \
  --checksum 87c3eaf908e67c0e13a84367119e12273cec1d2cd3d81f7d74bb36722d6b607b
# then, from the repository's top folder (BIKAR_LINUX makes BikarNet use swift-crypto in place of CryptoKit),
# or Tools/package-relay.sh <version> for both packages:
BIKAR_LINUX=1 TOOLCHAINS=swift swift build -c release --product bikar-relay --swift-sdk aarch64-swift-linux-musl
# x86_64 servers: --swift-sdk x86_64-swift-linux-musl
```

On Linux itself, with Swift installed (swift.org/install/linux): `swift build -c release --product bikar-relay`.

## On Oracle Cloud's free tier

1. **Make its network first.** Networking → Overview → "Create a VCN with internet connectivity" (the wizard makes the
   public subnet and its internet gateway). The instance form's own "create new VCN" won't give the instance a public
   address.
2. **Open the port in Oracle's firewall.** The VCN → Security → its Default Security List (the public subnet's) →
   Add ingress rule: source `0.0.0.0/0`, IP protocol UDP, destination port `46881`.
3. **Make the server.** Compute → Instances → Create: Ubuntu 24.04, shape `VM.Standard.A1.Flex` (Ampere, 1 OCPU and
   6 GB is plenty) or `VM.Standard.E2.1.Micro` (AMD; build for x86_64), in a region near your riders (London for the
   UK), on that VCN's public subnet with a public IPv4 address, and your SSH public key. Free Ampere machines are often
   "out of capacity" in one availability domain and not in another: try each. Changing the availability domain can
   switch the shape to a paid one: check it says Always Free-eligible before you create it.
4. **Copy it over and install it** (check a package you downloaded against the SHA-256 beside it: `shasum -a 256 <file>`):
   ```
   scp -r bikar-relay deploy ubuntu@<address>:
   ssh ubuntu@<address> sudo sh deploy/install.sh
   ```
   `install.sh` puts the binary in `/usr/local/bin`, installs `deploy/bikar-relay.service` (its own throwaway user,
   one folder it may write, nothing else), lets UDP 46881 through the machine's own firewall (Oracle's Ubuntu images
   block everything but SSH), and starts it.
5. **Check it:** `journalctl -u bikar-relay -f` until it says `reachability open`. (Lines about failing to set a worker
   thread's priority are harmless: the service's sandbox doesn't let it raise its own priority.)

Updating: copy the new binary and `deploy` over and run `install.sh` again (or `sudo install -m 755 bikar-relay
/usr/local/bin/` and `sudo systemctl restart bikar-relay`). It keeps the port and the options; any options written into
the service file itself move to `/etc/default/bikar-relay`.

Oracle may reclaim an Always Free instance that stays idle (under 20% processor use over a week), and a relay is idle
most of the time. Upgrading the account to Pay As You Go keeps its Always Free resources free and is reported to stop
reclaiming them; check Oracle's current terms.
