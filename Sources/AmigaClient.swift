import Foundation

enum Cmd: UInt8 { case hello = 1, list, read, write, delete, mkdir, setDate, close }

struct RemoteItem: Identifiable, Hashable {
    let name: String
    let isDir: Bool
    let size: UInt32
    let date: Date
    var id: String { name }
}

struct TransferProgress: Equatable {
    var fileIndex = 0
    var fileCount = 0
    var name = ""
    var fileDone: Int64 = 0
    var fileSize: Int64 = 0
    var totalDone: Int64 = 0
    var totalSize: Int64 = 0
    var started = Date()          // set when the batch starts (a new TransferProgress is created then)

    /// Estimated time left, from the average speed since the batch started. nil while it is too early to tell.
    func remainingTime(now: Date = Date()) -> TimeInterval? {
        let elapsed = now.timeIntervalSince(started)
        guard totalSize > 0, totalDone > 0, elapsed >= 2 else { return nil }
        let rate = Double(totalDone) / elapsed
        return max(0, Double(totalSize - totalDone) / rate)
    }

    /// Overall fraction 0...1 (by bytes; by file count when all files are empty)
    var fraction: Double {
        if totalSize > 0 { return min(1, Double(totalDone) / Double(totalSize)) }
        return fileCount > 0 ? Double(fileIndex) / Double(fileCount) : 0
    }
}

struct DownloadJob { let remote: String; let local: URL; let size: Int64; let date: Date }
struct UploadJob { let url: URL; let remote: String; let size: Int64 }

func formatDuration(_ t: TimeInterval) -> String {
    let s = Int(t.rounded(.up))
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatSize(_ n: Int64) -> String {
    if n < 1024 { return "\(n) B" }
    let kb = Double(n) / 1024
    if kb < 1024 { return String(format: "%.1f KB", kb) }
    return String(format: "%.2f MB", kb / 1024)
}

struct ByteReader {
    let bytes: [UInt8]
    var pos = 0
    init(_ b: [UInt8]) { bytes = b }
    mutating func u8() throws -> UInt8 {
        guard pos < bytes.count else { throw LinkError("Malformed reply from Amiga") }
        defer { pos += 1 }
        return bytes[pos]
    }
    mutating func u16() throws -> UInt16 { let a = try u8(); let b = try u8(); return UInt16(a) << 8 | UInt16(b) }
    mutating func u32() throws -> UInt32 { let a = try u16(); let b = try u16(); return UInt32(a) << 16 | UInt32(b) }
    mutating func string(_ n: Int) throws -> String {
        guard pos + n <= bytes.count else { throw LinkError("Malformed reply from Amiga") }
        defer { pos += n }
        return String(bytes: bytes[pos..<(pos + n)], encoding: .isoLatin1) ?? ""
    }
}

/// Blocking client. All requests are serialised by a lock, so it is safe to call from any thread.
final class AmigaClient: @unchecked Sendable {
    private static let amigaEpoch: TimeInterval = 252_460_800   // 1978-01-01 in Unix time

    private let port: SerialPort
    private let baud: Int
    private let frameCap: Int
    /// Payload bytes per frame: ~1 s of wire time at slow baud rates, 2048 max.
    let chunk: Int
    private var seq: UInt8 = 0
    private let lock = NSRecursiveLock()
    private let flagLock = NSLock()
    private var cancelFlag = false
    private var lastReport = Date.distantPast
    private var prog = TransferProgress()
    private let progLock = NSLock()
    /// Called (from a background thread) with transfer progress; nil when a batch has finished.
    var onProgress: ((TransferProgress?) -> Void)?
    private(set) var rootName = ""
    private(set) var peerBuf = 384      // largest frame the Amiga accepts

    init(settings: SerialSettings) throws {
        port = try SerialPort(settings: settings)
        baud = max(300, settings.baud)
        frameCap = settings.maxFrame
        var c = max(256, min(2048, settings.baud / 20))
        if settings.maxFrame > 0 { c = min(c, max(64, settings.maxFrame * 7 / 8 - 32)) }
        chunk = c
    }

    func cancel() { flagLock.lock(); cancelFlag = true; flagLock.unlock() }
    func resetCancel() { flagLock.lock(); cancelFlag = false; flagLock.unlock() }
    private var isCancelled: Bool { flagLock.lock(); defer { flagLock.unlock() }; return cancelFlag }
    private func checkCancel() throws { if isCancelled { throw LinkError("Cancelled") } }

    private func progress(_ change: (inout TransferProgress) -> Void, force: Bool = false) {
        progLock.lock()
        change(&prog)
        let snapshot = prog
        progLock.unlock()
        let now = Date()
        if force || now.timeIntervalSince(lastReport) > 0.1 {
            lastReport = now
            onProgress?(snapshot)
        }
    }

    /// Stops any running operation, tells the Amiga to close its open file and releases the port.
    func shutdown() {
        cancel()
        lock.lock()                       // waits until an in-flight request has bailed out
        defer { lock.unlock() }
        resetCancel()
        _ = try? request(.close, [], timeout: 0.5, attempts: 1)
        port.close()
    }

    // MARK: Transport

    private func enc(_ s: String) -> [UInt8] {
        Array(s.data(using: .isoLatin1, allowLossyConversion: true) ?? Data())
    }

    @discardableResult
    private func request(_ cmd: Cmd, _ payload: [UInt8] = [], timeout: TimeInterval = 5, attempts: Int = 3) throws -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        seq = seq &+ 1
        if seq == 0 { seq = 1 }
        var raw: [UInt8] = [seq, cmd.rawValue]
        raw.put32(UInt32(payload.count))
        raw += payload
        raw.put16(crc16(raw))
        let frame = wireEncode(raw)

        // allow for the time the frame itself (and the reply) spend on the wire
        let wire = Double(frame.count + 64) * 10.0 / Double(baud)
        let timeout = timeout + 2 * wire
        for _ in 0..<attempts {
            try checkCancel()
            port.flushInput()
            try port.send(frame)
            if let r = try port.readFrame(seq: seq, timeout: timeout, cancelled: { self.isCancelled }) {
                if r.cmd == 0x80 { return r.payload }
                if r.cmd == 0x81 {
                    var rd = ByteReader(r.payload)
                    let code = (try? rd.u32()) ?? 0
                    let msg = String(bytes: r.payload.dropFirst(4), encoding: .isoLatin1) ?? "error"
                    throw LinkError("Amiga: \(msg) (\(code))")
                }
            }
        }
        throw LinkError("No response from Amiga (timeout). Check cable, baud rate and that the server is running.")
    }

    // MARK: Operations

    func hello() throws {
        let r = try request(.hello, [], timeout: 2, attempts: 2)
        guard r.count >= 3, r[0] == 3 else { throw LinkError("Incompatible AmigaLink version – rebuild/update both sides") }
        peerBuf = Int(r[1]) << 8 | Int(r[2])
        if frameCap > 0 { peerBuf = min(peerBuf, frameCap) }
        rootName = String(bytes: r.dropFirst(3), encoding: .isoLatin1) ?? ""
    }

    func list(_ path: String) throws -> [RemoteItem] {
        var items: [RemoteItem] = []
        var start: UInt32 = 0
        while true {
            var p: [UInt8] = []
            p.put32(start)
            p += enc(path)
            var rd = ByteReader(try request(.list, p))
            let more = try rd.u8()
            let count = Int(try rd.u16())
            for _ in 0..<count {
                let type = try rd.u8()
                let size = try rd.u32()
                let secs = try rd.u32()
                let n = Int(try rd.u8())
                let name = try rd.string(n)
                items.append(RemoteItem(name: name, isDir: type == 1, size: size,
                                        date: Date(timeIntervalSince1970: TimeInterval(secs) + Self.amigaEpoch)))
            }
            start += UInt32(count)
            if more == 0 || count == 0 { break }
        }
        return items
    }

    func mkdir(_ path: String) throws { try request(.mkdir, enc(path)) }

    private func download(_ job: DownloadJob) throws {
        FileManager.default.createFile(atPath: job.local.path, contents: nil)
        let fh = try FileHandle(forWritingTo: job.local)
        defer { try? fh.close() }
        let name = (job.remote as NSString).lastPathComponent
        let rp = enc(job.remote)
        var offset: UInt32 = 0
        progress({ $0.fileIndex += 1; $0.name = name; $0.fileDone = 0; $0.fileSize = job.size }, force: true)
        while true {
            try checkCancel()
            var p: [UInt8] = []
            p.put32(offset); p.put16(UInt16(chunk)); p.put16(UInt16(rp.count)); p += rp
            let data = try request(.read, p)
            if !data.isEmpty {
                try fh.write(contentsOf: Data(data))
                offset += UInt32(data.count)
                let n = Int64(data.count)
                progress { $0.fileDone += n; $0.totalDone += n }
            }
            if data.count < chunk { break }
        }
        _ = try? request(.close)
        try? FileManager.default.setAttributes([.modificationDate: job.date], ofItemAtPath: job.local.path)
        progress({ _ in }, force: true)
    }

    private func upload(_ job: UploadJob) throws {
        let url = job.url
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let name = url.lastPathComponent
        let rp = enc(job.remote)
        var offset: UInt32 = 0
        var first = true
        progress({ $0.fileIndex += 1; $0.name = name; $0.fileDone = 0; $0.fileSize = job.size }, force: true)
        // whole frame = 8 (framing) + 6 (offset, path length) + path + data, escaped, and must fit peerBuf
        // assume ~14% escape overhead; the trim loop below handles worse cases
        let wchunk = max(32, min(chunk, (peerBuf - 20 - rp.count) * 7 / 8))
        func payload(_ d: Data) -> [UInt8] {
            var p: [UInt8] = []
            p.put32(offset); p.put16(UInt16(rp.count)); p += rp; p += d
            return p
        }
        while true {
            try checkCancel()
            var d = try fh.read(upToCount: wchunk) ?? Data()
            let atEnd = d.count < wchunk
            if d.isEmpty && !first { break }
            let readCount = d.count
            var p = payload(d)
            // escaping can make the frame longer than the Amiga accepts: trim the data and re-read it next time
            while escapedSize(p) + 20 > peerBuf && d.count > 16 {
                let over = escapedSize(p) + 20 - peerBuf
                d = Data(d.prefix(max(16, d.count - (over / 2 + 1))))
                p = payload(d)
            }
            let trimmed = d.count < readCount
            if trimmed { try fh.seek(toOffset: UInt64(offset) + UInt64(d.count)) }
            try request(.write, p)
            first = false
            offset += UInt32(d.count)
            let sent = Int64(d.count)
            progress { $0.fileDone += sent; $0.totalDone += sent }
            if atEnd && !trimmed { break }
        }
        try request(.close)
        if let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
            let secs = UInt32(max(0, m.timeIntervalSince1970 - Self.amigaEpoch))
            var p: [UInt8] = []; p.put32(secs); p += rp
            _ = try? request(.setDate, p)
        }
        progress({ _ in }, force: true)
    }

    // MARK: Recursive helpers

    static func join(_ base: String, _ name: String) -> String { base.isEmpty ? name : base + "/" + name }

    private func amigaName(_ s: String) -> String {
        s.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_")
    }

    // MARK: Batches (plan first so that totals are known, then transfer)

    private func planDownload(remoteDir: String, items: [RemoteItem], to localDir: URL) throws
        -> (dirs: [URL], files: [DownloadJob]) {
        var dirs: [URL] = []
        var files: [DownloadJob] = []
        for item in items {
            try checkCancel()
            let rpath = Self.join(remoteDir, item.name)
            let dest = localDir.appendingPathComponent(item.name)
            if item.isDir {
                dirs.append(dest)
                let sub = try planDownload(remoteDir: rpath, items: try list(rpath), to: dest)
                dirs += sub.dirs
                files += sub.files
            } else {
                files.append(DownloadJob(remote: rpath, local: dest, size: Int64(item.size), date: item.date))
            }
        }
        return (dirs, files)
    }

    func downloadAll(remoteDir: String, items: [RemoteItem], to localDir: URL) throws {
        defer { onProgress?(nil) }
        let plan = try planDownload(remoteDir: remoteDir, items: items, to: localDir)
        for d in plan.dirs { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let total = plan.files.reduce(Int64(0)) { $0 + $1.size }
        progress({ $0 = TransferProgress(fileCount: plan.files.count, totalSize: total) }, force: true)
        for job in plan.files {
            try checkCancel()
            try download(job)
        }
    }

    private func planUpload(urls: [URL], toRemoteDir dir: String) throws -> (dirs: [String], files: [UploadJob]) {
        var dirs: [String] = []
        var files: [UploadJob] = []
        for url in urls {
            try checkCancel()
            let rpath = Self.join(dir, amigaName(url.lastPathComponent))
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                dirs.append(rpath)
                let kids = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                       options: [.skipsHiddenFiles])
                let sub = try planUpload(urls: kids, toRemoteDir: rpath)
                dirs += sub.dirs
                files += sub.files
            } else {
                let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
                files.append(UploadJob(url: url, remote: rpath, size: size))
            }
        }
        return (dirs, files)
    }

    func uploadAll(urls: [URL], toRemoteDir dir: String) throws {
        defer { onProgress?(nil) }
        let plan = try planUpload(urls: urls, toRemoteDir: dir)
        for d in plan.dirs { _ = try? mkdir(d) }       // "already exists" is fine; files report real problems
        let total = plan.files.reduce(Int64(0)) { $0 + $1.size }
        progress({ $0 = TransferProgress(fileCount: plan.files.count, totalSize: total) }, force: true)
        for job in plan.files {
            try checkCancel()
            try upload(job)
        }
    }

    func deleteItem(dir: String, item: RemoteItem) throws {
        try checkCancel()
        let p = Self.join(dir, item.name)
        if item.isDir { for c in try list(p) { try deleteItem(dir: p, item: c) } }
        try request(.delete, enc(p))
    }
}
