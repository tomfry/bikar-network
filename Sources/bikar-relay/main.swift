import Foundation
import Dispatch
import BikarNet
import RelayKit
import BikarWire
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// bikar-relay: a Bikar network relay for a server. It joins the network as a volunteer node, links to anyone who
// greets it, and relays for riders who can't link to each other directly. It needs a public address and its UDP port
// open to the internet (docs/relay.md has the steps for Oracle Cloud). It stores no rides (unless
// it's told to keep the ledger) and runs nothing a peer sends.

let usage = """
    bikar-relay: a relay for Bikar's network, for a server with a public address.

      --port <n>          UDP port to listen on (default 46881); open it to the internet
      --relay-kbps <n>    how much it carries for riders, in kilobits a second (default 1024: 16 riders at once)
      --links <n>         most peers linked at once (default 1000; a few monitors may link on top)
      --name <text>       what it's called on the network (default "Bikar relay <its short ID>")
      --network main|test the real network (default) or the test network
      --seed <host:port>  peers to greet at the start, comma-separated (the DHT finds the rest)
      --state <folder>    where it keeps its key, its tally and what it remembers (default $STATE_DIRECTORY, else
                          ~/.bikar-relay)
      --status-every <s>  seconds between status lines (default 60)
      --archive           also keep the ledger: everyone's records (results, best laps, ratings, rides, tallies) in
                          the slots the protocol gives them, in the state folder, copied to and from other archive
                          servers; it's held in memory too, so keep --archive-gb under half the server's memory
      --archive-gb <n>    the most the ledger may take on disk (default 2)
      --archive-peer <hex> archive servers you trust, by their keys, comma-separated: their records are copied at full
                          speed (any other's at 10,000 new ones a day)
      --tally-key <hex>   tally servers' keys whose daily totals it keeps too, comma-separated

    """

let args = CommandLine.arguments
func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("bikar-relay: \(message)\n".utf8))
    exit(1)
}
if args.contains("--help") || args.contains("-h") { print(usage, terminator: ""); exit(0) }

// Each line straight to the log (journald), not when a buffer fills.
setvbuf(stdout, nil, _IOLBF, 0)

let network: String
switch opt("--network") ?? "main" {
case "main": network = BikarNetwork.main
case "test": network = BikarNetwork.test
default: fail("--network is main or test")
}
guard let port = UInt16(opt("--port") ?? "46881") else { fail("--port is a number up to 65535") }
guard let kbps = Int(opt("--relay-kbps") ?? "1024"), kbps >= 0 else { fail("--relay-kbps is a number") }
guard let links = Int(opt("--links") ?? "1000"), links > 0 else { fail("--links is a number") }
guard let every = Double(opt("--status-every") ?? "60"), every >= 5 else { fail("--status-every is 5 seconds or more") }
let archive = args.contains("--archive")
guard let archiveGB = Double(opt("--archive-gb") ?? "2"), archiveGB > 0 else { fail("--archive-gb is a number of gigabytes") }
func keys(_ name: String) -> Set<Data> {
    Set((opt(name) ?? "").split(separator: ",").map { s -> Data in
        guard let k = Data(hex: String(s)), k.count == 32 else { fail("\(name) takes 64-hex-digit keys") }
        return k
    })
}
let tallyKeys = keys("--tally-key"), archivePeers = keys("--archive-peer")
let seeds = (opt("--seed") ?? "").split(separator: ",").map { s -> Endpoint in
    guard let e = Endpoint(String(s)) else { fail("--seed takes host:port (an address, e.g. 203.0.113.7:46881)") }
    return e
}

let state = RelayState(folder: opt("--state").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? RelayState.defaultFolder())
do { try state.prepare() } catch { fail("can't use \(state.folder.path): \(error.localizedDescription)") }
let identity: Identity
do {
    identity = try state.identity { aside in
        print("The relay's key file was damaged. It's kept as \(aside.path), and the relay has a new key: it's a new node to everyone.")
    }
} catch {
    fail("can't read or keep the key in \(state.folder.path): \(error.localizedDescription)")
}
let name = opt("--name") ?? RelayCard.defaultName(identity)
guard (2...64).contains(name.utf8.count) else { fail("--name is 2 to 64 bytes") }

var config = MeshConfig(network: network)
config.port = port
config.useDHT = true
// No Bonjour on a server: it finds peers on the DHT and through the peers it links to.
config.useLAN = false
config.maxLinks = links
config.seeds = seeds
config.cache = state.cache()
config.relays = true
config.relayBudget = kbps * 1024 / 8
config.topicRule = GameTopic.rule
// The ledger (docs/protocol.md section 7.6): every record filed in the slot the protocol gives it (BikarWire's
// LedgerWire), with no game rules here; game nodes check each again before they keep or count it.
if archive {
    var policy = LedgerWire.networkPolicy(tallyKeys: tallyKeys)
    let wanted = Int(archiveGB * 1_000_000_000), limit = ServiceMemory.limit()
    let bytes = ServiceMemory.ledgerBytes(wanted: wanted, limit: limit)
    if bytes < wanted {
        print("The service may use \((limit ?? 0) / 1_000_000) MB of memory (MemoryMax), so the ledger stops at \(bytes / 1_000_000) MB."
              + " For more, raise MemoryMax to twice --archive-gb (docs/relay.md).")
    }
    policy.limits.maxBytes = bytes
    policy.limits.maxRecords = bytes / 400
    config.archive = policy
    config.archives = true
    config.archivePeers = archivePeers
    config.archiveDirectory = state.folder.appendingPathComponent("archive", isDirectory: true)
}

let node: MeshNode
do {
    node = try MeshNode(identity: identity, card: RelayCard.card(name: name, network: network, identity: identity), config: config)
} catch {
    fail("couldn't open UDP port \(port) (\(error)): is something else using it?")
}
node.onCache = { state.save(cache: $0) }
node.start()
print("bikar-relay \(identity.shortID) \"\(name)\" (key \(identity.publicKey.hex)) on \(network), UDP \(node.port), carrying up to \(kbps) kbit/s"
      + (archive ? ", keeping the ledger (up to \(archiveGB) GB\(tallyKeys.isEmpty ? "" : ", \(tallyKeys.count) tally keys"))" : "")
      + "; state in \(state.folder.path)")

/// The relay while it runs: the tally, counted every few seconds from what moved through the seats, a status line
/// every `every` seconds, saved each minute and on stopping. Everything here happens on `queue`.
final class Running: @unchecked Sendable {
    let node: MeshNode
    let state: RelayState
    let every: Double
    let queue = DispatchQueue(label: "bikar-relay.tally")
    private var tally: RelayTally
    private var lastTick: Date?
    private var relayedSeen = 0
    private var lastStatus = Date.distantPast
    private var lastSave = Date()
    private var timer: DispatchSourceTimer?
    private var signals: [DispatchSourceSignal] = []

    init(node: MeshNode, state: RelayState, every: Double) {
        self.node = node
        self.state = state
        self.every = every
        tally = state.tally()
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: 3)
        t.setEventHandler { [self] in tick() }
        t.resume()
        timer = t
        // Stopping (systemd's SIGTERM, or Ctrl-C): the tally and what it knows of the network are kept for next time.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler { [self] in
                print("Stopping.")
                state.save(tally: tally)
                node.stop()
                exit(0)
            }
            s.resume()
            signals.append(s)
        }
    }

    private func megabytes(_ b: Int64) -> String { String(format: "%.1f MB", Double(b) / 1_000_000) }
    private func span(_ s: Double) -> String { s < 3600 ? String(format: "%.0f min", s / 60) : String(format: "%.1f h", s / 3600) }

    private func tick() {
        let s = node.snapshot()
        let now = Date()
        defer { lastTick = now }
        guard let last = lastTick else { relayedSeen = s.relayedBytes; return }
        let seconds = max(0, min(now.timeIntervalSince(last), 30))
        // The node's count starts again if it restarts.
        let bytes = s.relayedBytes >= relayedSeen ? s.relayedBytes - relayedSeen : s.relayedBytes
        relayedSeen = s.relayedBytes
        let riders = Set(s.peers.filter { $0.card?.role == .peer }.map(\.key))
        let carrying = tally.add(now: now, seconds: seconds, bytes: bytes, carriedBy: s.relay.carriedBy, riders: riders)
        if now.timeIntervalSince(lastStatus) >= every {
            lastStatus = now
            let ridersLinked = s.peers.filter { $0.linked && $0.card?.role == .peer }.count
            let outside = s.publicEndpoints.map(\.description).joined(separator: ", ")
            let today = tally.today
            print("linked \(s.linked) (riders \(ridersLinked)) · carrying \(carrying) · seats \(s.relay.taken)/\(s.relay.seats)"
                  + " · today: \(today.riders.count) riders carried, \(span(today.riderSeconds)) of riding, \(megabytes(today.bytes)), most at once \(today.peak)"
                  + " · reachability \(s.health.nat)" + (outside.isEmpty ? "" : " · seen from outside as \(outside)")
                  + (s.archive.server ? " · ledger \(s.archive.stored) records, \(megabytes(Int64(s.archive.bytes))), \(s.archive.received) taken in, \(s.archive.archivePeers) archive peers" : ""))
        }
        if now.timeIntervalSince(lastSave) >= 60 {
            lastSave = now
            state.save(tally: tally)
        }
    }
}

let running = Running(node: node, state: state, every: every)
running.start()
dispatchMain()
