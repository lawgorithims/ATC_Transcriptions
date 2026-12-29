import Foundation
import Compression

/// Pulls one member out of an FAA chart zip, straight to a file.
///
/// The app had no zip reader, and the FAA ships every raster chart as a small deflated zip. Only what those
/// zips use is supported: stored or deflated members, no encryption, no zip64. Anything else is an error,
/// never a guess. The member is streamed, so a 70 MB chart never has to fit in memory twice.
enum FAAZip {
    enum Failure: Error, Equatable { case notAZip, noMember, unsupported, corrupt }

    struct Member: Equatable { let name: String; let method: Int; let crc: UInt32; let packed: Int; let size: Int; let headerOffset: Int }

    /// No chart the FAA publishes unpacks to anywhere near this.
    static let maxMemberBytes = 1 << 30

    static func members(_ zip: Data) throws -> [Member] {
        let n = zip.count
        guard n > 22 else { throw Failure.notAZip }
        return try zip.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
            var e = n - 22
            let floor = max(0, n - 22 - 65_535)
            while e >= floor, u32(e) != 0x0605_4b50 { e -= 1 }            // bounded by the max comment length
            guard e >= floor else { throw Failure.notAZip }
            let count = u16(e + 10)
            var p = u32(e + 16)
            var out: [Member] = []
            for _ in 0..<count {
                guard p + 46 <= n, u32(p) == 0x0201_4b50 else { throw Failure.corrupt }
                let nameLen = u16(p + 28)
                guard p + 46 + nameLen <= n else { throw Failure.corrupt }
                let name = String(decoding: b[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
                guard u16(p + 8) & 1 == 0 else { throw Failure.unsupported }          // encrypted
                out.append(Member(name: name, method: u16(p + 10), crc: UInt32(u32(p + 16)),
                                  packed: u32(p + 20), size: u32(p + 24), headerOffset: u32(p + 42)))
                p += 46 + nameLen + u16(p + 30) + u16(p + 32)
            }
            return out
        }
    }

    /// Extract the first member `pick` accepts to `dst`. Its length and CRC must both match the directory.
    static func extract(_ zipURL: URL, to dst: URL, where pick: (String) -> Bool) throws {
        let zip = try Data(contentsOf: zipURL, options: .alwaysMapped)
        guard let m = try members(zip).first(where: { pick($0.name) }) else { throw Failure.noMember }
        guard m.method == 0 || m.method == 8, m.size > 0, m.size <= maxMemberBytes else { throw Failure.unsupported }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }
        var crc = CRC32(), written = 0
        try zip.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            let h = m.headerOffset
            guard h + 30 <= b.count, b[h] == 0x50, b[h + 1] == 0x4b, b[h + 2] == 3, b[h + 3] == 4 else { throw Failure.corrupt }
            let start = h + 30 + (Int(b[h + 26]) | Int(b[h + 27]) << 8) + (Int(b[h + 28]) | Int(b[h + 29]) << 8)
            guard start + m.packed <= b.count else { throw Failure.corrupt }
            let src = UnsafeRawBufferPointer(rebasing: b[start..<(start + m.packed)])
            func emit(_ chunk: UnsafeRawBufferPointer) throws {
                written += chunk.count
                guard written <= m.size else { throw Failure.corrupt }
                crc.update(chunk)
                try out.write(contentsOf: Data(bytes: chunk.baseAddress!, count: chunk.count))
            }
            if m.method == 0 {
                var o = 0
                while o < src.count {
                    let k = min(1 << 20, src.count - o)
                    try emit(UnsafeRawBufferPointer(rebasing: src[o..<(o + k)])); o += k
                }
            } else { try inflate(src, emit: emit) }
        }
        guard written == m.size, crc.value == m.crc else { throw Failure.corrupt }
    }

    /// Raw DEFLATE (Apple's COMPRESSION_ZLIB is headerless, which is what a zip member holds).
    private static func inflate(_ src: UnsafeRawBufferPointer, emit: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let base = src.bindMemory(to: UInt8.self).baseAddress else { throw Failure.corrupt }
        let cap = 1 << 20
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        let s = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { buf.deallocate(); s.deallocate() }
        guard compression_stream_init(s, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { throw Failure.corrupt }
        defer { compression_stream_destroy(s) }
        s.pointee.src_ptr = base; s.pointee.src_size = src.count
        while true {
            s.pointee.dst_ptr = buf; s.pointee.dst_size = cap
            let st = compression_stream_process(s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let k = cap - s.pointee.dst_size
            if k > 0 { try emit(UnsafeRawBufferPointer(start: buf, count: k)) }
            if st == COMPRESSION_STATUS_END { return }
            guard st == COMPRESSION_STATUS_OK, k > 0 else { throw Failure.corrupt }   // no progress = truncated
        }
    }

    struct CRC32 {
        private static let table: [UInt32] = (0..<256).map { i in
            (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        }
        private var c: UInt32 = 0xFFFF_FFFF
        var value: UInt32 { c ^ 0xFFFF_FFFF }
        mutating func update(_ b: UnsafeRawBufferPointer) {
            Self.table.withUnsafeBufferPointer { t in
                var x = c
                for v in b { x = t[Int((x ^ UInt32(v)) & 0xFF)] ^ (x >> 8) }
                c = x
            }
        }
    }
}
