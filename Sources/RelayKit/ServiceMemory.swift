import Foundation

/// The memory the relay's service may use before systemd stops it (`MemoryMax` in its unit). The ledger is held in memory,
/// so one bigger than that would have the relay stopped, and again each time it read the ledger back.
public enum ServiceMemory {
    /// The limit in bytes, or nil for none (or not on Linux). `groups` is `/proc/self/cgroup`, and `read` reads a file.
    public static func limit(groups: String? = Self.read("/proc/self/cgroup"), read: (String) -> String? = Self.read) -> Int? {
        // Version 2's one line is "0::/system.slice/bikar-relay.service". A limit on any group above it holds too.
        guard let line = groups?.split(separator: "\n").first(where: { $0.hasPrefix("0::/") }) else { return nil }
        var path = line.dropFirst(3).split(separator: "/").map(String.init)
        var least: Int?
        while !path.isEmpty {
            let text = read("/sys/fs/cgroup/" + path.joined(separator: "/") + "/memory.max")
            if let n = text.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { least = min(least ?? n, n) }
            path.removeLast()
        }
        return least
    }

    /// The most bytes of records a ledger asked to hold `wanted` may hold under `limit`: half of it, as records take
    /// about twice their size in memory with their indexes.
    public static func ledgerBytes(wanted: Int, limit: Int?) -> Int { limit.map { min(wanted, $0 / 2) } ?? wanted }

    public static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
}
