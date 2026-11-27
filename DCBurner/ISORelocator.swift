//
//  ISORelocator.swift
//  DCBurner
//
//  The boot track holds an ISO 9660 filesystem whose sector numbers are
//  absolute: it was built to start at a fixed LBA (usually 11702). If the
//  drive can only start session 2 somewhere else, every sector number in the
//  filesystem's metadata is shifted by the difference. File contents never
//  move relative to each other, so only these sectors change:
//    • volume descriptors (root directory, path table locations, volume size)
//    • the path tables
//    • every directory record
//  The result is a map of track-relative sector → replacement 2048 bytes,
//  which the burn engine swaps in while writing.
//

import Foundation

enum RelocationError: LocalizedError {
    case noFilesystem
    case outOfRange(Int)
    case unreadable(Int)

    var errorDescription: String? {
        switch self {
        case .noFilesystem: return "The boot track has no ISO 9660 filesystem, so it can't be moved."
        case .outOfRange(let lba): return "The filesystem points outside the boot track (LBA \(lba))."
        case .unreadable(let s): return "Couldn't read sector \(s) of the boot track."
        }
    }
}

struct ISORelocation {
    let delta: Int
    let patches: [Int: Data]          // track-relative sector → 2048 bytes
    let directories: Int
    let entries: Int
    /// What was done to the boot file's own disc reference (commercial-game CDIs), for the log.
    let bootFileNote: String
    /// Set when the boot file needs a change that can no longer be made.
    let bootFileWarning: String?
}

final class ISORelocator {
    private let fh: FileHandle
    private let track: CDITrack
    private let otherTracks: [CDITrack]          // data tracks outside the boot track (read only)
    private let base: Int             // absolute LBA the filesystem was built for
    private let delta: Int
    private var sectors: [Int: [UInt8]] = [:]   // modified sectors, track-relative
    private var directories = 0
    private var entries = 0
    private var rootFiles: [String: (abs: Int, size: Int)] = [:]
    private var rootAbs = -1
    private var bootFileNote = "no boot file reference to move"
    private var bootFileWarning: String?

    private init(fh: FileHandle, track: CDITrack, delta: Int, otherTracks: [CDITrack]) {
        self.otherTracks = otherTracks
        self.fh = fh
        self.track = track
        self.base = Int(track.startLBA)
        self.delta = delta
    }

    /// Builds the patches that move `track`'s filesystem by `delta` sectors.
    static func relocate(image: CDIImage, track: CDITrack, delta: Int) throws -> ISORelocation {
        let fh = try FileHandle(forReadingFrom: image.url)
        defer { try? fh.close() }
        let others = image.tracks.filter { !$0.isAudio && $0.id != track.id }
        let r = ISORelocator(fh: fh, track: track, delta: delta, otherTracks: others)
        try r.run()
        try r.patchBootFile()
        if r.outsideDirectories > 0 {
            r.bootFileNote += " (\(r.outsideDirectories) folder(s) live in session 1 and stay where they are)"
        }
        return ISORelocation(delta: delta,
                             patches: r.sectors.mapValues { Data($0) },
                             directories: r.directories,
                             entries: r.entries,
                             bootFileNote: r.bootFileNote,
                             bootFileWarning: r.bootFileWarning)
    }

    // MARK: Sector access

    /// User data of a sector anywhere in the image's data tracks, by absolute LBA (read only).
    private func readAbsolute(_ abs: Int) throws -> [UInt8] {
        if inBootTrack(abs) { return try read(rel(abs)) }
        guard let t = otherTracks.first(where: { abs >= Int($0.startLBA) && abs < Int($0.startLBA) + Int($0.length) })
        else { throw RelocationError.outOfRange(abs) }
        try fh.seek(toOffset: t.dataOffset + UInt64(abs - Int(t.startLBA)) * UInt64(t.sectorSize))
        guard let raw = try fh.read(upToCount: t.sectorSize), raw.count == t.sectorSize,
              let user = CDIImage.userData(of: raw) else { throw RelocationError.unreadable(abs) }
        return [UInt8](user)
    }

    private func read(_ rel: Int) throws -> [UInt8] {
        if let s = sectors[rel] { return s }
        guard rel >= 0, rel < Int(track.length) else { throw RelocationError.outOfRange(rel + base) }
        let size = track.sectorSize
        try fh.seek(toOffset: track.dataOffset + UInt64(rel) * UInt64(size))
        guard let raw = try fh.read(upToCount: size), raw.count == size,
              let user = CDIImage.userData(of: raw) else { throw RelocationError.unreadable(rel) }
        return [UInt8](user)
    }

    private func rel(_ abs: Int) -> Int { abs - base }

    /// Only sectors inside the boot track move. Some CDIs (e.g. Windows CE releases) keep
    /// the game in session 1 and only a small boot track with the file table in session 2;
    /// references into session 1 stay as they are, since session 1 is burned in place.
    private func inBootTrack(_ abs: Int) -> Bool { abs >= base && abs < base + Int(track.length) }
    private func shifted(_ abs: Int) -> Int { inBootTrack(abs) ? abs + delta : abs }
    private var outsideDirectories = 0

    // MARK: Walk

    private func run() throws {
        var dirQueue: [(abs: Int, size: Int)] = []
        var seenTables = Set<Int>()
        var foundVD = false

        for vd in 16..<64 {
            var s = try read(vd)
            guard s[1] == 0x43, s[2] == 0x44, s[3] == 0x30, s[4] == 0x30, s[5] == 0x31 else { break } // "CD001"
            let type = s[0]
            if type == 255 { break }
            guard type == 1 || type == 2 else { continue }            // primary / supplementary
            foundVD = true

            // Volume space size (both-endian at 80).
            let volumeEnd = leU32(s, 80)
            if volumeEnd >= base { putBoth(&s, 80, volumeEnd + delta) }

            // Path tables.
            let tableSize = leU32(s, 132)
            for (off, bigEndian) in [(140, false), (144, false), (148, true), (152, true)] {
                let loc = bigEndian ? beU32(s, off) : leU32(s, off)
                guard loc != 0 else { continue }
                if bigEndian { putBE(&s, off, shifted(loc)) } else { putLE(&s, off, shifted(loc)) }
                if inBootTrack(loc), seenTables.insert(loc).inserted {
                    try patchPathTable(abs: loc, size: tableSize, bigEndian: bigEndian)
                }
            }

            // Root directory record at 156.
            let rootAbs = leU32(s, 156 + 2)
            let rootSize = leU32(s, 156 + 10)
            if type == 1 { self.rootAbs = rootAbs }
            putBoth(&s, 156 + 2, shifted(rootAbs))
            dirQueue.append((rootAbs, rootSize))
            sectors[vd] = s
        }
        guard foundVD else { throw RelocationError.noFilesystem }

        var seenDirs = Set<Int>()
        while !dirQueue.isEmpty {
            let (abs, size) = dirQueue.removeFirst()
            guard seenDirs.insert(abs).inserted else { continue }
            guard inBootTrack(abs) else { outsideDirectories += 1; continue }   // in session 1: stays put
            directories += 1
            let count = max(1, (size + 2047) / 2048)
            for i in 0..<count {
                let r = rel(abs) + i
                var s = try read(r)
                var o = 0
                while o < 2048 {
                    let len = Int(s[o])
                    if len == 0 { break }                         // rest of sector is padding
                    guard o + len <= 2048, len >= 34 else { break }
                    let ext = leU32(s, o + 2)
                    let dataLen = leU32(s, o + 10)
                    let flags = s[o + 25]
                    let nameLen = Int(s[o + 32])
                    let isSelfOrParent = nameLen == 1 && (s[o + 33] == 0 || s[o + 33] == 1)
                    if ext != 0 || dataLen != 0 { putBoth(&s, o + 2, shifted(ext)) }
                    entries += 1
                    if abs == rootAbs, flags & 0x02 == 0, nameLen > 0 {
                        var name = String(decoding: s[(o + 33)..<(o + 33 + nameLen)], as: UTF8.self).uppercased()
                        if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
                        rootFiles[name] = (ext, dataLen)
                    }
                    if flags & 0x02 != 0, !isSelfOrParent { dirQueue.append((ext, dataLen)) }
                    o += len
                }
                sectors[r] = s
            }
        }
    }

    /// CDIs of commercial games carry binhack's patch: the boot file holds the absolute
    /// position of the filesystem (session start + 166, as a FAD) just before a "CD001"
    /// check. When the session moves, that number has to move too. The file is normally
    /// scrambled, so it's unscrambled, patched and scrambled again.
    private func patchBootFile() throws {
        // Boot file name from IP.BIN (offset 0x60 of the track's first sector).
        let ip = try read(0)
        var bootName = String(decoding: ip[0x60..<0x70], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).uppercased()
        if bootName.isEmpty { bootName = "1ST_READ.BIN" }
        guard let file = rootFiles[bootName], file.size > 0 else {
            bootFileNote = "boot file \(bootName) not found in the root folder; left as is"
            return
        }
        guard inBootTrack(file.abs), inBootTrack(file.abs + (file.size - 1) / 2048) else {
            // Session 1 is already burned, so this file can't be changed. Check whether it
            // points at the boot track (which just moved) — if so, the disc probably won't boot.
            let old = base + 166
            var data: [UInt8] = []
            if let bytes = try? (0..<((file.size + 2047) / 2048)).flatMap({ try readAbsolute(file.abs + $0) }) {
                data = Array(bytes.prefix(file.size))
            }
            let refs = data.isEmpty ? 0 : max(BootFile.filesystemReferences(old, in: data).count,
                                               BootFile.filesystemReferences(old, in: BootFile.descramble(data)).count)
            if refs > 0 {
                bootFileWarning = "\(bootName) is in session 1 (already burned) and refers to the boot track at its old position (\(old)). It can't be corrected now, so this disc probably won't boot."
                bootFileNote = bootFileWarning!
            } else {
                bootFileNote = "\(bootName) is stored in session 1 and doesn't refer to the boot track's position; nothing to move"
            }
            return
        }
        let sectorsInFile = (file.size + 2047) / 2048
        var original: [UInt8] = []
        for i in 0..<sectorsInFile { original += try read(rel(file.abs) + i) }
        let bytes = Array(original[0..<file.size])

        let old = base + 166, new = base + delta + 166
        var patched: [UInt8]
        var how: String
        var hits: [Int]
        // Look in the file as stored first. A pattern that sits inside one 32-byte slice
        // survives scrambling intact, so patching it in place is correct whether or not
        // the file is scrambled. Only if it's split across slices do we unscramble.
        hits = BootFile.filesystemReferences(old, in: bytes)
        if !hits.isEmpty {
            patched = bytes
            for h in hits { putLE(&patched, h, new) }
            how = "patched in place"
        } else {
            var plain = BootFile.descramble(bytes)
            hits = BootFile.filesystemReferences(old, in: plain)
            guard !hits.isEmpty else {
                bootFileNote = "\(bootName): no reference to \(old) — nothing to move (normal for homebrew)"
                return
            }
            for h in hits { putLE(&plain, h, new) }
            patched = BootFile.scramble(plain)
            how = "unscrambled, patched, scrambled again"
        }
        // Write the file back into its sectors, keeping any bytes after its end.
        var full = original
        full.replaceSubrange(0..<file.size, with: patched)
        for i in 0..<sectorsInFile {
            sectors[rel(file.abs) + i] = Array(full[(i * 2048)..<((i + 1) * 2048)])
        }
        bootFileNote = "\(bootName): filesystem reference \(old)→\(new) ×\(hits.count), \(how)"
    }

    private func patchPathTable(abs: Int, size: Int, bigEndian: Bool) throws {
        let count = max(1, (size + 2047) / 2048)
        let start = rel(abs)
        var bytes: [UInt8] = []
        for i in 0..<count { bytes += try read(start + i) }
        var o = 0
        while o + 8 <= min(size, bytes.count) {
            let nameLen = Int(bytes[o])
            if nameLen == 0 { break }
            let loc = bigEndian ? beU32(bytes, o + 2) : leU32(bytes, o + 2)
            if bigEndian { putBE(&bytes, o + 2, shifted(loc)) } else { putLE(&bytes, o + 2, shifted(loc)) }
            o += 8 + nameLen + (nameLen & 1)
        }
        for i in 0..<count { sectors[start + i] = Array(bytes[(i * 2048)..<((i + 1) * 2048)]) }
    }

    // MARK: Byte helpers

    private func leU32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
    }
    private func beU32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
    }
    private func putLE(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8((v >> 8) & 0xFF)
        b[o + 2] = UInt8((v >> 16) & 0xFF); b[o + 3] = UInt8((v >> 24) & 0xFF)
    }
    private func putBE(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        b[o] = UInt8((v >> 24) & 0xFF); b[o + 1] = UInt8((v >> 16) & 0xFF)
        b[o + 2] = UInt8((v >> 8) & 0xFF); b[o + 3] = UInt8(v & 0xFF)
    }
    /// ISO 9660 "both-endian" 32-bit field: LE at o, BE at o+4.
    private func putBoth(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        putLE(&b, o, v); putBE(&b, o + 4, v)
    }
}
