//
//  BootFile.swift
//  DCBurner
//
//  Helpers for the boot file (normally 1ST_READ.BIN) of a self-boot disc.
//  When booting from a CD-R, the Dreamcast BIOS scrambles the boot file as it loads
//  it, so it's stored pre-scrambled on the disc. These routines undo and redo that,
//  and find the disc reference binhack writes into commercial games.
//  The scrambler was checked against a working self-boot CDI byte-for-byte.
//

import Foundation

enum BootFile {
    /// Inverse of the Dreamcast BIOS descrambler for MIL-CD boot files.
    static func scramble(_ data: [UInt8]) -> [UInt8] {
        var seed = UInt32(data.count & 0xFFFF)
        func rnd() -> Int {
            seed = (seed &* 2109 &+ 9273) & 0x7FFF
            return Int((seed + 0xC000) & 0xFFFF)
        }
        var out = [UInt8]()
        out.reserveCapacity(data.count)
        var pos = 0, remaining = data.count, chunk = 2048 * 1024
        while chunk >= 32 {
            while remaining >= chunk {
                let n = chunk / 32
                var idx = Array(0..<n)
                var i = n - 1
                while i >= 0 {
                    let x = (rnd() * i) >> 16
                    idx.swapAt(i, x)
                    let s = pos + 32 * idx[i]
                    out.append(contentsOf: data[s..<(s + 32)])
                    i -= 1
                }
                remaining -= chunk
                pos += chunk
            }
            chunk >>= 1
        }
        out.append(contentsOf: data[pos...])
        return out
    }

    /// The Dreamcast BIOS descrambler (inverse of `scramble`).
    static func descramble(_ data: [UInt8]) -> [UInt8] {
        var seed = UInt32(data.count & 0xFFFF)
        func rnd() -> Int {
            seed = (seed &* 2109 &+ 9273) & 0x7FFF
            return Int((seed + 0xC000) & 0xFFFF)
        }
        var out = [UInt8](repeating: 0, count: data.count)
        var pos = 0, readPos = 0, remaining = data.count, chunk = 2048 * 1024
        while chunk >= 32 {
            while remaining >= chunk {
                let n = chunk / 32
                var idx = Array(0..<n)
                var i = n - 1
                while i >= 0 {
                    let x = (rnd() * i) >> 16
                    idx.swapAt(i, x)
                    let d = pos + 32 * idx[i]
                    out.replaceSubrange(d..<(d + 32), with: data[readPos..<(readPos + 32)])
                    readPos += 32
                    i -= 1
                }
                remaining -= chunk
                pos += chunk
            }
            chunk >>= 1
        }
        if pos < data.count { out.replaceSubrange(pos..<data.count, with: data[readPos..<data.count]) }
        return out
    }

    static func alignedOccurrences(of value: Int, in data: [UInt8], limit: Int) -> [Int] {
        let b0 = UInt8(value & 0xFF), b1 = UInt8(value >> 8 & 0xFF), b2 = UInt8(value >> 16 & 0xFF), b3 = UInt8(value >> 24 & 0xFF)
        var hits: [Int] = []
        var k = 0
        let end = min(limit, data.count) - 3
        while k < end {
            if data[k] == b0 && data[k + 1] == b1 && data[k + 2] == b2 && data[k + 3] == b3 { hits.append(k) }
            k += 4
        }
        return hits
    }

    /// Aligned occurrences of `value` that sit 8 bytes before a "CD00" string — the
    /// filesystem reference binhack patches. The context makes false matches practically impossible.
    static func filesystemReferences(_ value: Int, in data: [UInt8]) -> [Int] {
        let cd: [UInt8] = Array("CD00".utf8)
        return alignedOccurrences(of: value, in: data, limit: data.count).filter { k in
            k + 12 <= data.count && Array(data[(k + 8)..<(k + 12)]) == cd
        }
    }

    static func putLE(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8 & 0xFF); b[o + 2] = UInt8(v >> 16 & 0xFF); b[o + 3] = UInt8(v >> 24 & 0xFF)
    }
}
