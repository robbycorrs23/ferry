import Foundation

/// Big-endian encoder for SFTP packets.
struct ByteWriter {
    var data = Data()

    mutating func u8(_ v: UInt8) { data.append(v) }

    mutating func u32(_ v: UInt32) {
        data.append(UInt8(truncatingIfNeeded: v >> 24))
        data.append(UInt8(truncatingIfNeeded: v >> 16))
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func u64(_ v: UInt64) {
        u32(UInt32(truncatingIfNeeded: v >> 32))
        u32(UInt32(truncatingIfNeeded: v))
    }

    mutating func bytes(_ d: Data) {
        u32(UInt32(d.count))
        data.append(d)
    }

    mutating func string(_ s: String) { bytes(Data(s.utf8)) }

    mutating func attrs(_ a: SFTPAttributes) {
        var flags: UInt32 = 0
        if a.size != nil { flags |= SFTPAttributes.flagSize }
        if a.uid != nil && a.gid != nil { flags |= SFTPAttributes.flagUIDGID }
        if a.permissions != nil { flags |= SFTPAttributes.flagPermissions }
        if a.atime != nil && a.mtime != nil { flags |= SFTPAttributes.flagACModTime }
        u32(flags)
        if let s = a.size { u64(s) }
        if let u = a.uid, let g = a.gid { u32(u); u32(g) }
        if let p = a.permissions { u32(p) }
        if let at = a.atime, let mt = a.mtime { u32(at); u32(mt) }
    }
}

/// Big-endian decoder for SFTP packets.
struct ByteReader {
    let data: Data
    private(set) var pos: Int

    init(_ data: Data) {
        self.data = data
        self.pos = data.startIndex
    }

    var remaining: Int { data.endIndex - pos }

    private mutating func need(_ n: Int) throws {
        if remaining < n { throw SFTPError.protocolError("Truncated packet") }
    }

    mutating func u8() throws -> UInt8 {
        try need(1)
        defer { pos += 1 }
        return data[pos]
    }

    mutating func u32() throws -> UInt32 {
        try need(4)
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(data[pos + i]) }
        pos += 4
        return v
    }

    mutating func u64() throws -> UInt64 {
        let hi = try u32(), lo = try u32()
        return (UInt64(hi) << 32) | UInt64(lo)
    }

    mutating func bytes() throws -> Data {
        let n = Int(try u32())
        try need(n)
        defer { pos += n }
        return data.subdata(in: pos..<(pos + n))
    }

    mutating func string() throws -> String {
        String(decoding: try bytes(), as: UTF8.self)
    }

    mutating func attrs() throws -> SFTPAttributes {
        let flags = try u32()
        var a = SFTPAttributes()
        if flags & SFTPAttributes.flagSize != 0 { a.size = try u64() }
        if flags & SFTPAttributes.flagUIDGID != 0 { a.uid = try u32(); a.gid = try u32() }
        if flags & SFTPAttributes.flagPermissions != 0 { a.permissions = try u32() }
        if flags & SFTPAttributes.flagACModTime != 0 { a.atime = try u32(); a.mtime = try u32() }
        if flags & SFTPAttributes.flagExtended != 0 {
            let count = try u32()
            for _ in 0..<count { _ = try bytes(); _ = try bytes() }
        }
        return a
    }
}
