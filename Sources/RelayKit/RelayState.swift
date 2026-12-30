import Foundation
import BikarNet

/// The relay's folder: its identity (its private key, kept so it's the same node after a restart, readable only by
/// the relay), what it remembered of the network (DHT nodes and relays to start from), and its tally. Under systemd it's
/// `$STATE_DIRECTORY` (`StateDirectory=bikar-relay`), otherwise `~/.bikar-relay`, or wherever `--state` says.
public struct RelayState: Sendable {
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    public static func defaultFolder() -> URL {
        if let s = ProcessInfo.processInfo.environment["STATE_DIRECTORY"], !s.isEmpty {
            // systemd may list several, separated by colons: the first is ours.
            return URL(fileURLWithPath: String(s.split(separator: ":")[0]), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".bikar-relay", isDirectory: true)
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The relay's identity: the one it had, brought up to today's proof of work, or, if it has never had one, a new one.
    /// Written readable by its owner only.
    /// - A file that's there and can't be read is left alone, and this throws: the key in it may be fine.
    /// - One that reads but isn't a key is moved aside, never written over; `movedAside` is told where, so it can be said.
    public func identity(movedAside: (URL) -> Void = { _ in }) throws -> Identity {
        let url = file("identity")
        var stored: Identity?
        if FileManager.default.fileExists(atPath: url.path) {
            stored = Identity(exported: try Data(contentsOf: url))
            if stored == nil {
                let aside = file("identity.unreadable-\(Int(Date().timeIntervalSince1970))-\(UInt16.random(in: 0...9999))")
                try FileManager.default.moveItem(at: url, to: aside)
                movedAside(aside)
            }
        }
        let id = stored?.meetingWork() ?? Identity.generate()
        if id.exported != stored?.exported { try write(id.exported, to: url, mode: 0o600) }
        return id
    }

    public func cache() -> NetCache {
        (try? Data(contentsOf: file("network-cache.json"))).flatMap { try? JSONDecoder().decode(NetCache.self, from: $0) } ?? NetCache()
    }

    public func save(cache: NetCache) {
        if let d = try? JSONEncoder().encode(cache) { try? write(d, to: file("network-cache.json"), mode: 0o600) }
    }

    public func tally() -> RelayTally {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file("tally.json"))).flatMap { try? d.decode(RelayTally.self, from: $0) } ?? RelayTally()
    }

    public func save(tally: RelayTally) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        if let d = try? e.encode(tally) { try? write(d, to: file("tally.json"), mode: 0o600) }
    }

    /// Writes beside the file and moves it into place, so a crash never leaves half a file.
    private func write(_ data: Data, to url: URL, mode: Int) throws {
        let tmp = url.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: mode]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let h = try? FileHandle(forWritingTo: tmp) {
            try? h.synchronize()
            try? h.close()
        }
        // rename(2) replaces the old file in one step.
        guard rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
