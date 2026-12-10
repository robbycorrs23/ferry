import Foundation

/// An SFTP v3 client speaking over the stdin/stdout of a child process
/// (normally `ssh -s host sftp`, which reuses the user's ssh config, keys and agent).
///
/// Thread-safe: requests can be issued from any task; replies are matched by id,
/// which allows many requests in flight at once (pipelining) for fast transfers.
public final class SFTPConnection: @unchecked Sendable {
    public static let defaultChunk: UInt32 = 32 * 1024
    public static let defaultWindow = 64

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var buffer = Data()
    private var nextID: UInt32 = 1
    private var waiters: [UInt32: CheckedContinuation<Packet, Error>] = [:]
    private var early: [UInt32: Packet] = [:]
    private var versionWaiter: CheckedContinuation<Packet, Error>?
    private var closedError: Error?
    private var stderrText = ""

    public private(set) var serverVersion: UInt32 = 0
    public var isClosed: Bool { lock.withLock { closedError != nil } }
    /// Called once, from a background thread, when the connection dies.
    public var onClose: (@Sendable (String) -> Void)?

    public init(executable: String, arguments: [String], environment: [String: String]? = nil) {
        signal(SIGPIPE, SIG_IGN)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    deinit { close() }

    // MARK: - Lifecycle

    public func start(timeout: TimeInterval = 60) async throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { return }
            if d.isEmpty {
                h.readabilityHandler = nil
                self.fail(self.closeMessage(default: "Connection closed"))
            } else {
                self.ingest(d)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.withLock {
                self.stderrText += String(decoding: d, as: UTF8.self)
                if self.stderrText.count > 8000 { self.stderrText = String(self.stderrText.suffix(4000)) }
            }
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            // Give stderr a moment to arrive so the error message is useful.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                self.fail(self.closeMessage(default: "ssh exited with status \(p.terminationStatus)"))
            }
        }
        try process.run()

        var w = ByteWriter()
        w.u32(5)
        w.u8(PacketType.initialize.rawValue)
        w.u32(3)
        try writeRaw(w.data)

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self?.fail("Timed out connecting") }
        }
        defer { timeoutTask.cancel() }

        let pkt: Packet = try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let e = closedError { lock.unlock(); cont.resume(throwing: e); return }
            versionWaiter = cont
            lock.unlock()
        }
        var r = pkt.reader
        serverVersion = try r.u32()
    }

    public func close() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        fail("Disconnected")
    }

    private func closeMessage(default def: String) -> String {
        let err = lock.withLock { stderrText }
        let lines = err.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
        if let last = lines.last { return last }
        return def
    }

    private func fail(_ message: String) {
        lock.lock()
        if closedError != nil { lock.unlock(); return }
        let err = SFTPError.connectionClosed(message)
        closedError = err
        let ws = waiters
        waiters.removeAll()
        let vw = versionWaiter
        versionWaiter = nil
        lock.unlock()
        vw?.resume(throwing: err)
        for (_, c) in ws { c.resume(throwing: err) }
        onClose?(message)
    }

    // MARK: - Packet IO

    private func ingest(_ d: Data) {
        var ready: [(CheckedContinuation<Packet, Error>, Packet)] = []
        lock.lock()
        buffer.append(d)
        var consumed = 0
        while true {
            let avail = buffer.count - consumed
            if avail < 4 { break }
            let base = buffer.startIndex + consumed
            let len = Int(buffer[base]) << 24 | Int(buffer[base + 1]) << 16 | Int(buffer[base + 2]) << 8 | Int(buffer[base + 3])
            if avail < 4 + len { break }
            let body = buffer.subdata(in: (base + 4)..<(base + 4 + len))
            consumed += 4 + len
            guard let type = body.first else { continue }
            if type == PacketType.version.rawValue {
                let p = Packet(type: type, payload: body.dropFirst())
                if let vw = versionWaiter { versionWaiter = nil; ready.append((vw, p)) }
                continue
            }
            guard body.count >= 5 else { continue }
            let i = body.startIndex
            let id = UInt32(body[i + 1]) << 24 | UInt32(body[i + 2]) << 16 | UInt32(body[i + 3]) << 8 | UInt32(body[i + 4])
            let p = Packet(type: type, payload: Data(body.dropFirst(5)))
            if let w = waiters.removeValue(forKey: id) {
                ready.append((w, p))
            } else {
                early[id] = p
            }
        }
        if consumed > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed)) }
        lock.unlock()
        for (c, p) in ready { c.resume(returning: p) }
    }

    private func writeRaw(_ d: Data) throws {
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: d)
        } catch {
            throw lock.withLock { closedError } ?? SFTPError.connectionClosed("Connection lost")
        }
    }

    /// Sends a request and returns its id without waiting for the reply.
    @discardableResult
    func send(_ type: PacketType, _ body: (inout ByteWriter) -> Void) throws -> UInt32 {
        var w = ByteWriter()
        body(&w)
        writeLock.lock()
        defer { writeLock.unlock() }
        let id: UInt32 = try lock.withLock {
            if let e = closedError { throw e }
            let id = nextID
            nextID &+= 1
            return id
        }
        var out = ByteWriter()
        out.data.reserveCapacity(w.data.count + 9)
        out.u32(UInt32(w.data.count + 5))
        out.u8(type.rawValue)
        out.u32(id)
        out.data.append(w.data)
        try writeRaw(out.data)
        return id
    }

    /// Waits for the reply to a request previously sent with `send`.
    func reply(_ id: UInt32) async throws -> Packet {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let p = early.removeValue(forKey: id) { lock.unlock(); cont.resume(returning: p); return }
            if let e = closedError { lock.unlock(); cont.resume(throwing: e); return }
            waiters[id] = cont
            lock.unlock()
        }
    }

    func request(_ type: PacketType, _ body: (inout ByteWriter) -> Void) async throws -> Packet {
        try await reply(try send(type, body))
    }

    // MARK: - Reply helpers

    private func checkStatus(_ p: Packet) throws {
        guard p.type == PacketType.status.rawValue else {
            throw SFTPError.protocolError("Expected status, got \(p.type)")
        }
        var r = p.reader
        let code = try r.u32()
        if code != 0 {
            let msg = (try? r.string()) ?? ""
            throw SFTPError.status(code: code, message: msg)
        }
    }

    private func statusError(_ p: Packet) -> Error {
        var r = p.reader
        let code = (try? r.u32()) ?? 4
        let msg = (try? r.string()) ?? ""
        return SFTPError.status(code: code, message: msg)
    }

    private func expectHandle(_ p: Packet) throws -> Data {
        if p.type == PacketType.handle.rawValue { var r = p.reader; return try r.bytes() }
        if p.type == PacketType.status.rawValue { throw statusError(p) }
        throw SFTPError.protocolError("Expected handle, got \(p.type)")
    }

    private func expectAttrs(_ p: Packet) throws -> SFTPAttributes {
        if p.type == PacketType.attrs.rawValue { var r = p.reader; return try r.attrs() }
        if p.type == PacketType.status.rawValue { throw statusError(p) }
        throw SFTPError.protocolError("Expected attributes, got \(p.type)")
    }

    private func parseNames(_ p: Packet) throws -> [SFTPName] {
        var r = p.reader
        let count = try r.u32()
        var out: [SFTPName] = []
        out.reserveCapacity(Int(count))
        for _ in 0..<count {
            let f = try r.string()
            let l = try r.string()
            let a = try r.attrs()
            out.append(SFTPName(filename: f, longname: l, attrs: a))
        }
        return out
    }

    // MARK: - File system operations

    public func realpath(_ path: String) async throws -> String {
        let p = try await request(.realpath) { $0.string(path) }
        if p.type == PacketType.status.rawValue { throw statusError(p) }
        guard let first = try parseNames(p).first else { throw SFTPError.protocolError("Empty realpath reply") }
        return first.filename
    }

    public func stat(_ path: String) async throws -> SFTPAttributes {
        try expectAttrs(try await request(.stat) { $0.string(path) })
    }

    public func lstat(_ path: String) async throws -> SFTPAttributes {
        try expectAttrs(try await request(.lstat) { $0.string(path) })
    }

    /// Stats several paths at once (pipelined). Missing paths map to nil.
    public func statMany(_ paths: [String]) async throws -> [SFTPAttributes?] {
        let ids = try paths.map { path in try send(.stat) { $0.string(path) } }
        var out: [SFTPAttributes?] = []
        for id in ids { out.append(try? expectAttrs(try await reply(id))) }
        return out
    }

    public func exists(_ path: String) async throws -> Bool {
        do { _ = try await lstat(path); return true } catch let e as SFTPError where e.isNoSuchFile { return false }
    }

    public func listDirectory(_ path: String) async throws -> [SFTPName] {
        let handle = try expectHandle(try await request(.opendir) { $0.string(path) })
        var all: [SFTPName] = []
        do {
            while true {
                let p = try await request(.readdir) { $0.bytes(handle) }
                if p.type == PacketType.status.rawValue {
                    var r = p.reader
                    if try r.u32() == SFTPStatusCode.eof.rawValue { break }
                    throw statusError(p)
                }
                // A hostile server could send names like "../../.zshrc" to escape the download folder.
                all.append(contentsOf: try parseNames(p).filter { Self.isSafeName($0.filename) })
            }
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        try? await closeHandle(handle)
        return all
    }

    public func mkdir(_ path: String, permissions: UInt32? = nil) async throws {
        try checkStatus(try await request(.mkdir) { w in
            w.string(path)
            w.attrs(SFTPAttributes(permissions: permissions))
        })
    }

    public func rmdir(_ path: String) async throws {
        try checkStatus(try await request(.rmdir) { $0.string(path) })
    }

    public func remove(_ path: String) async throws {
        try checkStatus(try await request(.remove) { $0.string(path) })
    }

    public func rename(_ from: String, to: String) async throws {
        try checkStatus(try await request(.rename) { w in w.string(from); w.string(to) })
    }

    public func setPermissions(_ path: String, _ mode: UInt32) async throws {
        try checkStatus(try await request(.setstat) { w in
            w.string(path)
            w.attrs(SFTPAttributes(permissions: mode & 0o7777))
        })
    }

    public func setModificationTime(_ path: String, _ date: Date) async throws {
        let t = UInt32(clamping: Int(date.timeIntervalSince1970))
        try checkStatus(try await request(.setstat) { w in
            w.string(path)
            w.attrs(SFTPAttributes(atime: t, mtime: t))
        })
    }

    /// Recursively deletes a file or folder.
    public func removeRecursive(_ path: String) async throws {
        let a = try await lstat(path)
        if a.isDirectory {
            for entry in try await listDirectory(path) {
                try await removeRecursive(Self.join(path, entry.filename))
            }
            try await rmdir(path)
        } else {
            try await remove(path)
        }
    }

    /// Creates a folder and any missing parents. Succeeds if it already exists.
    public func mkdirs(_ path: String) async throws {
        if let a = try? await stat(path) {
            if a.isDirectory { return }
            throw SFTPError.status(code: 4, message: "\(path) exists and is not a folder")
        }
        let parent = Self.parent(of: path)
        if parent != path { try await mkdirs(parent) }
        do { try await mkdir(path) } catch {
            if let a = try? await stat(path), a.isDirectory { return }
            throw error
        }
    }

    func open(_ path: String, flags: OpenFlags, attrs: SFTPAttributes = SFTPAttributes()) async throws -> Data {
        try expectHandle(try await request(.open) { w in
            w.string(path)
            w.u32(flags.rawValue)
            w.attrs(attrs)
        })
    }

    func closeHandle(_ handle: Data) async throws {
        try checkStatus(try await request(.close) { $0.bytes(handle) })
    }

    // MARK: - Transfers

    /// Downloads `remote` to `local`. If `offset` > 0 the local file is appended to (resume).
    /// `progress` receives the total bytes present locally so far.
    public func download(remote: String, to local: URL, offset start: UInt64 = 0,
                         chunk: UInt32 = defaultChunk, window: Int = defaultWindow,
                         progress: (UInt64) -> Void) async throws {
        let attrs = try await stat(remote)
        let knownSize = attrs.size
        let handle = try await open(remote, flags: .read)

        let fm = FileManager.default
        var start = start
        // Never write through a symlink that happens to sit at the destination.
        var lst = Darwin.stat()
        if Darwin.lstat(local.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
            try? fm.removeItem(atPath: local.path)
            start = 0
        }
        if start == 0 || !fm.fileExists(atPath: local.path) {
            guard fm.createFile(atPath: local.path, contents: nil) else {
                try? await closeHandle(handle)
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: local.path])
            }
        }
        let fh: FileHandle
        do { fh = try FileHandle(forWritingTo: local) } catch {
            try? await closeHandle(handle); throw error
        }
        defer { try? fh.close() }

        var begin = start
        if start == 0 { try fh.truncate(atOffset: 0) } else {
            // Resume from whatever is actually on disk.
            begin = min(start, try fh.seekToEnd())
            try fh.truncate(atOffset: begin)
        }

        struct Req { let id: UInt32; let offset: UInt64; let len: UInt32 }
        var pending: [Req] = []
        var head = 0
        var nextOffset = begin
        var done = begin
        var eof = false
        let effectiveWindow = knownSize == nil ? 1 : window

        func issue() throws {
            while pending.count - head < effectiveWindow && !eof {
                if let size = knownSize, nextOffset >= size { break }
                let off = nextOffset
                let id = try send(.read) { w in w.bytes(handle); w.u64(off); w.u32(chunk) }
                pending.append(Req(id: id, offset: off, len: chunk))
                nextOffset += UInt64(chunk)
            }
        }

        do {
            try issue()
            while head < pending.count {
                if Task.isCancelled { throw CancellationError() }
                let req = pending[head]
                head += 1
                let p = try await reply(req.id)
                if p.type == PacketType.data.rawValue {
                    var r = p.reader
                    let data = try r.bytes()
                    if !data.isEmpty {
                        try fh.seek(toOffset: req.offset)
                        try fh.write(contentsOf: data)
                        done += UInt64(data.count)
                        progress(done)
                    }
                    if data.isEmpty {
                        eof = true
                    } else if data.count < Int(req.len) && knownSize != nil {
                        // Short read: fetch the rest of this chunk.
                        let off = req.offset + UInt64(data.count)
                        let len = req.len - UInt32(data.count)
                        if let size = knownSize, off < size {
                            let id = try send(.read) { w in w.bytes(handle); w.u64(off); w.u32(len) }
                            pending.append(Req(id: id, offset: off, len: len))
                        }
                    } else if knownSize == nil {
                        nextOffset = req.offset + UInt64(data.count)
                    }
                } else if p.type == PacketType.status.rawValue {
                    var r = p.reader
                    if try r.u32() == SFTPStatusCode.eof.rawValue { eof = true } else { throw statusError(p) }
                } else {
                    throw SFTPError.protocolError("Unexpected reply \(p.type) to read")
                }
                if head > 256 { pending.removeFirst(head); head = 0 }
                try issue()
            }
        } catch {
            // Drain outstanding replies so they don't linger, then close.
            for req in pending[head...] { _ = try? await reply(req.id) }
            try? await closeHandle(handle)
            throw error
        }
        try? await closeHandle(handle)
    }

    /// Uploads `local` to `remote`. If `offset` > 0 the transfer continues from that byte (resume).
    public func upload(from local: URL, to remote: String, offset start: UInt64 = 0,
                       chunk: UInt32 = defaultChunk, window: Int = defaultWindow,
                       progress: (UInt64) -> Void) async throws {
        let fh = try FileHandle(forReadingFrom: local)
        defer { try? fh.close() }
        let size = try fh.seekToEnd()
        let begin = min(start, size)
        try fh.seek(toOffset: begin)

        var flags: OpenFlags = [.write, .create]
        if begin == 0 { flags.insert(.truncate) }
        let handle = try await open(remote, flags: flags)

        var pending: [(id: UInt32, len: Int)] = []
        var head = 0
        var offset = begin
        var done = begin
        do {
            while true {
                if Task.isCancelled { throw CancellationError() }
                while pending.count - head < window && offset < size {
                    let data = try fh.read(upToCount: Int(chunk)) ?? Data()
                    if data.isEmpty { break }
                    let off = offset
                    let id = try send(.write) { w in w.bytes(handle); w.u64(off); w.bytes(data) }
                    pending.append((id, data.count))
                    offset += UInt64(data.count)
                }
                if head >= pending.count { break }
                let req = pending[head]
                head += 1
                try checkStatus(try await reply(req.id))
                done += UInt64(req.len)
                progress(done)
                if head > 256 { pending.removeFirst(head); head = 0 }
            }
        } catch {
            for req in pending[head...] { _ = try? await reply(req.id) }
            try? await closeHandle(handle)
            throw error
        }
        try await closeHandle(handle)
    }

    // MARK: - Path helpers

    /// True for a plain single path component (no separators, no "." or "..", no control characters).
    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    public static func join(_ dir: String, _ name: String) -> String {
        if dir.isEmpty { return name }
        return dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    public static func parent(of path: String) -> String {
        if path == "/" || path.isEmpty { return "/" }
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        guard let idx = p.lastIndex(of: "/") else { return "." }
        if idx == p.startIndex { return "/" }
        return String(p[..<idx])
    }

    public static func lastComponent(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if let idx = p.lastIndex(of: "/") { return String(p[p.index(after: idx)...]) }
        return p
    }
}
