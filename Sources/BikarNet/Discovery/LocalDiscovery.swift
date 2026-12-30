import Foundation
#if canImport(Network)
import Network

/// Finds other nodes on the same local network with Bonjour, with no setup: each device advertises a service whose
/// TXT record carries its UDP port, its addresses and the network it's on. The advertising listener itself carries
/// no traffic; peers talk over the node's own UDP socket.
final class LocalDiscovery: @unchecked Sendable {
    private let serviceType: String
    private let queue: DispatchQueue
    private let name: String
    private let port: UInt16
    private let network: String
    private let advertise: Bool
    private let addresses: @Sendable () -> [Endpoint]
    private let onFound: @Sendable ([Endpoint]) -> Void
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var timer: DispatchSourceTimer?

    /// `addresses` gives this device's own endpoints (asked again whenever the advert is refreshed).
    init(serviceType: String, name: String, port: UInt16, network: String, advertise: Bool, queue: DispatchQueue,
         addresses: @escaping @Sendable () -> [Endpoint], onFound: @escaping @Sendable ([Endpoint]) -> Void) {
        self.serviceType = serviceType
        self.name = name
        self.port = port
        self.network = network
        self.advertise = advertise
        self.queue = queue
        self.addresses = addresses
        self.onFound = onFound
    }

    func start() {
        if advertise { startListener() }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .udp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in self?.found(results) }
        browser.stateUpdateHandler = { _ in }
        browser.start(queue: queue)
        self.browser = browser
        // Bonjour only reports changes; look again now and then in case the first tries were lost.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 20, repeating: 20)
        t.setEventHandler { [weak self] in
            guard let self, let b = self.browser else { return }
            self.found(b.browseResults)
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil
    }

    /// Re-advertises with fresh addresses (after the network changes).
    func refresh() {
        guard advertise else { return }
        listener?.cancel()
        startListener()
    }

    private func startListener() {
        guard let l = try? NWListener(using: .udp) else { return }
        // Each address in full ("192.168.1.20:6881", "[2001:db8::1]:6881"), so IPv4 and IPv6 read the same way.
        let list = addresses().map(\.description).joined(separator: ",")
        let txt = NWTXTRecord(["p": String(port), "e": list, "n": network, "v": String(Wire.version)])
        l.service = NWListener.Service(name: name, type: serviceType, domain: nil, txtRecord: txt)
        l.newConnectionHandler = { $0.cancel() }
        l.stateUpdateHandler = { _ in }
        l.start(queue: queue)
        listener = l
    }

    private func found(_ results: Set<NWBrowser.Result>) {
        var eps: [Endpoint] = []
        let mine = Set(addresses().map { Endpoint(high: $0.high, low: $0.low, port: 0) })
        for r in results {
            guard case let .bonjour(txt) = r.metadata else { continue }
            let d = txt.dictionary
            guard d["n"] == network, d["v"] == String(Wire.version), let p = d["p"].flatMap(UInt16.init), let list = d["e"] else { continue }
            for text in list.split(separator: ",") {
                guard let ep = Endpoint(String(text)) else { continue }
                // Another node on this same machine: loopback reaches it without the local-network permission.
                if mine.contains(Endpoint(high: ep.high, low: ep.low, port: 0)) { eps.append(.local(port: p)) }
                eps.append(ep)
            }
        }
        if !eps.isEmpty { onFound(eps) }
    }
}
#else
/// On Linux there's no Bonjour: a server finds its peers on the DHT and through peer exchange, so local discovery
/// does nothing there.
final class LocalDiscovery: @unchecked Sendable {
    init(serviceType: String, name: String, port: UInt16, network: String, advertise: Bool, queue: DispatchQueue,
         addresses: @escaping @Sendable () -> [Endpoint], onFound: @escaping @Sendable ([Endpoint]) -> Void) {}
    func start() {}
    func stop() {}
    func refresh() {}
}
#endif
