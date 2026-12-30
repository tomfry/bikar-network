import Foundation

/// The ledger (or a device's outbox) on disk, in one folder per network.
///
/// - `records.log`: every record kept, appended as it's kept: a 4-byte big-endian length, then the signed record. A
///   newer version of a slot is appended too, so the file holds old versions until it's rewritten: when it's more
///   than twice the size of what's live, the live records are written to a new file, which then replaces the old one
///   in one step (a crash leaves one or the other, whole).
/// - `acks.bin`: a device's record of which servers took which of its records, written whole (to a new file, then
///   moved into place) when it changes.
/// - `known.bin`: the riders a server has met (32-byte keys, appended), whose records it keeps before strangers'.
///
/// A record let go to make room is noted in the log too (`appendGone`), so it isn't read back. The note isn't a signed
/// item, so a reader that doesn't know it (an older version, a tool) passes over it.
///
/// A crash can leave half a record at the end of the log. Reading stops at the first entry that runs past the end
/// (or claims an impossible length), and the file is cut back to the last whole one, so appending carries on cleanly.
/// The records read are checked again by the node (`MeshNode+Archive`), as if they'd come from the network.
///
/// While it's open it holds an advisory lock on `lock` in the folder (`inUse`), so a tool (`bikar ledger`) can tell
/// that a node is appending to the log before it writes to it too. A log another process has open can't be opened
/// (`Failure.inUse`): two writing to it would write over each other. (Bikar Server and `bikar node` take a lock of their
/// own on the folder first, `server.lock`, and look at this one too.)
///
/// Not thread-safe: the node uses it on its queue.
public final class ArchiveLog: @unchecked Sendable {
    public let folder: URL
    private var handle: FileHandle?
    private var lockFD: Int32 = -1
    /// The log's size in bytes, and of the live records in it (with their lengths).
    public private(set) var fileBytes = 0
    /// Something couldn't be written: the node carries on in memory.
    public private(set) var failed = false
    /// The log's end has been looked at, and a torn last record cut off (`load`): nothing's written before that.
    private var isWhole = false
    /// The log isn't rewritten below this size, however much of it is old.
    public var compactAbove = 64 * 1024
    /// Lengths beyond this can't be a record's: the rest of the file is a torn write.
    static let maxEntry = 64 * 1024

    var logURL: URL { folder.appendingPathComponent("records.log") }
    var acksURL: URL { folder.appendingPathComponent("acks.bin") }
    static func lockURL(_ folder: URL) -> URL { folder.appendingPathComponent("lock") }

    /// The folder for `network` inside `base` (made if it isn't there).
    public convenience init(base: URL, network: String) throws {
        try self.init(folder: Self.folder(base: base, network: network))
    }

    /// A log in this very folder (made if it isn't there).
    public init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(Self.lockURL(folder).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        // Whoever only asks whether the folder's in use holds the lock for a moment: that isn't a node keeping it.
        for wait in 0..<10 {
            if wait > 0 { usleep(20_000) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = fd
                return
            }
            // A filesystem that can't lock at all still keeps its log.
            guard errno == EWOULDBLOCK else {
                LibC.closeDescriptor(fd)
                return
            }
        }
        LibC.closeDescriptor(fd)
        throw Failure.inUse
    }

    public enum Failure: Error, CustomStringConvertible {
        /// Another process (or another node in this one) has the folder's log open.
        case inUse
        public var description: String { "another node is keeping this ledger" }
    }

    deinit {
        try? handle?.close()
        unlock()
    }

    /// Where a network's ledger lives inside `base`: a folder named after the network.
    public static func folder(base: URL, network: String) -> URL {
        let safe = String(network.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_" })
        return base.appendingPathComponent(safe.isEmpty ? "network" : safe, isDirectory: true)
    }

    /// Whether a node (or another tool) has the folder's log open: write to it only when it hasn't.
    public static func inUse(_ folder: URL) -> Bool {
        let fd = open(lockURL(folder).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { LibC.closeDescriptor(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Every whole record in a folder's log, read without changing anything: a torn tail (a node writing as it's
    /// read) is left as it is rather than cut off. For tools looking at a ledger a node may be keeping. Also the log's
    /// size.
    public static func read(folder: URL) -> (records: [Data], bytes: Int) {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("records.log"), options: .alwaysMapped) else { return ([], 0) }
        return (entries(data).records, data.count)
    }

    /// The whole entries at the start of a log's bytes, and where they end.
    private static func entries(_ data: Data) -> (records: [Data], end: Int) {
        var out: [Data] = []
        var at = 0
        while at + 4 <= data.count {
            let n = Int(data.readBE(UInt32.self, at: at))
            guard n > 0, n <= maxEntry, at + 4 + n <= data.count else { break }
            out.append(data.subdata(in: data.startIndex + at + 4 ..< data.startIndex + at + 4 + n))
            at += 4 + n
        }
        return (out, at)
    }

    private func unlock() {
        guard lockFD >= 0 else { return }
        flock(lockFD, LOCK_UN)
        LibC.closeDescriptor(lockFD)
        lockFD = -1
    }

    /// Every whole record in the log, oldest first. A torn tail is cut off.
    public func load() -> [Data] {
        isWhole = true
        guard let data = try? Data(contentsOf: logURL, options: .alwaysMapped) else {
            fileBytes = 0
            // There, and can't be read: it isn't an empty log, and mustn't be written over.
            if FileManager.default.fileExists(atPath: logURL.path) { failed = true }
            return []
        }
        let (out, at) = Self.entries(data)
        if at < data.count { truncate(to: at) }
        fileBytes = at
        return out
    }

    private func truncate(to size: Int) {
        do {
            let h = try FileHandle(forWritingTo: logURL)
            try h.truncate(atOffset: UInt64(size))
            try h.close()
        } catch {
            failed = true
        }
    }

    /// Adds a record to the end of the log.
    public func append(_ raw: Data) {
        if !isWhole { _ = load() }
        guard !failed else { return }
        do {
            if handle == nil {
                if !FileManager.default.fileExists(atPath: logURL.path) {
                    guard FileManager.default.createFile(atPath: logURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                }
                let h = try FileHandle(forWritingTo: logURL)
                try h.seekToEnd()
                handle = h
            }
            var entry = Data(capacity: 4 + raw.count)
            entry.appendBE(UInt32(raw.count))
            entry.append(raw)
            try handle?.write(contentsOf: entry)
            fileBytes += entry.count
        } catch {
            failed = true
        }
    }

    /// Whether the log should be rewritten, holding `liveBytes` of live records (counting their lengths).
    public func needsCompacting(liveBytes: Int) -> Bool { fileBytes > compactAbove && fileBytes > 2 * liveBytes }

    /// Rewrites the log with only `live`: to a new file, which then takes the old one's place.
    public func compact(_ live: [Data]) {
        guard !failed else { return }
        let tmp = folder.appendingPathComponent("records.log.new")
        do {
            try? handle?.close()
            handle = nil
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let h = try FileHandle(forWritingTo: tmp)
            defer { try? h.close() }
            // A piece at a time: a second copy of a big ledger wouldn't fit in memory.
            var piece = Data(), written = 0
            for raw in live {
                piece.appendBE(UInt32(raw.count))
                piece.append(raw)
                if piece.count > 1 << 20 {
                    try h.write(contentsOf: piece)
                    written += piece.count
                    piece.removeAll(keepingCapacity: true)
                }
            }
            try h.write(contentsOf: piece)
            written += piece.count
            try h.synchronize()
            // rename(2) replaces the old log in one step.
            guard rename(tmp.path, logURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            fileBytes = written
            isWhole = true
        } catch {
            // The old log is still whole: carry on appending to it.
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// Makes what's been appended safe on disk (on stopping, and now and then).
    public func flush() {
        try? handle?.synchronize()
    }

    /// Closes the log and lets go of the folder (`inUse`).
    public func close() {
        flush()
        try? handle?.close()
        handle = nil
        unlock()
    }

    // MARK: Records let go, and riders known

    private static let goneMark = Data("BKGO".utf8)

    /// Notes that a record was let go: reading the log back, it goes again.
    public func appendGone(_ e: ArchiveStore.Entry) {
        var d = Self.goneMark
        d.append(e.slot.data)
        d.appendBE(e.version)
        append(d)
    }

    /// The record a log's entry says was let go, if that's what it is.
    static func gone(_ entry: Data) -> ArchiveStore.Entry? {
        guard entry.count == 28, entry.prefix(4) == goneMark, let slot = ArchiveSlot(entry.dropFirst(4).prefix(ArchiveSlot.size)) else { return nil }
        return ArchiveStore.Entry(slot: slot, version: entry.readBE(UInt64.self, at: 20))
    }

    var knownURL: URL { folder.appendingPathComponent("known.bin") }

    public func appendKnown(_ keys: [Data]) {
        let data = keys.filter { $0.count == 32 }.reduce(into: Data()) { $0.append($1) }
        guard !failed, !data.isEmpty else { return }
        do {
            if !FileManager.default.fileExists(atPath: knownURL.path) { try Data().write(to: knownURL) }
            let h = try FileHandle(forWritingTo: knownURL)
            defer { try? h.close() }
            // From the last whole key, over any torn one.
            try h.seek(toOffset: try h.seekToEnd() / 32 * 32)
            try h.write(contentsOf: data)
        } catch {
            failed = true
        }
    }

    public func loadKnown() -> Set<Data> {
        guard let data = try? Data(contentsOf: knownURL) else { return [] }
        return Set((0 ..< data.count / 32).map { data.subdata(in: $0 * 32 ..< $0 * 32 + 32) })
    }

    // MARK: A device's acks

    /// One record's delivery, as saved.
    public struct SavedDelivery: Equatable, Sendable {
        public var slot: ArchiveSlot
        public var id: Data
        public var delivery: ArchiveStore.Delivery
    }

    public func saveAcks(_ list: [SavedDelivery]) {
        var w = ByteWriter(capacity: 8 + list.count * 64)
        w.bytes(Data("BKAK".utf8))
        w.u8(1)
        w.u32(UInt32(list.count))
        for d in list {
            w.bytes(d.slot.data)
            w.bytes(d.id.count == GossipStore.idSize ? d.id : Data(count: GossipStore.idSize))
            w.u64(UInt64(max(d.delivery.lastOffered, 0) * 1000))
            let taken = d.delivery.takenBy.filter { $0.key.count == 32 }.prefix(255)
            w.u8(UInt8(taken.count))
            for (key, at) in taken {
                w.bytes(key)
                w.u64(UInt64(max(at, 0) * 1000))
            }
        }
        do { try w.data.write(to: acksURL, options: .atomic) } catch { failed = true }
    }

    public func loadAcks() -> [SavedDelivery] {
        guard let data = try? Data(contentsOf: acksURL) else { return [] }
        var r = ByteReader(data)
        guard r.bytes(4) == Data("BKAK".utf8), r.u8() == 1, let n = r.u32() else { return [] }
        var out: [SavedDelivery] = []
        for _ in 0..<n {
            guard let s = r.bytes(ArchiveSlot.size).flatMap(ArchiveSlot.init), let id = r.bytes(GossipStore.idSize), let offered = r.u64(),
                  let k = r.u8() else { break }
            var d = ArchiveStore.Delivery(lastOffered: Double(offered) / 1000)
            var whole = true
            for _ in 0..<k {
                guard let key = r.bytes(32), let at = r.u64() else { whole = false; break }
                d.takenBy[key] = Double(at) / 1000
            }
            guard whole else { break }
            out.append(SavedDelivery(slot: s, id: id, delivery: d))
        }
        return out
    }
}
