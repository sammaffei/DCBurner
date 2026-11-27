//
//  CDIImage.swift
//  DCBurner
//
//  Reader for DiscJuggler .cdi images (versions 2, 3, 3.5 and 4).
//  Layout follows the format as documented by the open-source cdirip tool.
//

import Foundation

enum CDIError: LocalizedError {
    case notCDI
    case truncated
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .notCDI: return "This doesn't look like a DiscJuggler CDI image."
        case .truncated: return "The CDI file is truncated or damaged."
        case .unsupported(let why): return "Unsupported CDI: \(why)"
        }
    }
}

struct CDITrack: Identifiable, Hashable {
    let id = UUID()
    let session: Int          // 1-based
    let number: Int           // 1-based, across the whole disc
    let mode: Int             // 0 = audio, 1 = Mode 1, 2 = Mode 2
    let sectorSize: Int       // bytes per sector stored in the file
    let pregap: UInt32        // sectors
    let length: UInt32        // sectors (without pregap)
    let totalLength: UInt32   // sectors in the file (pregap + length)
    let startLBA: UInt32
    let fileOffset: UInt64    // where this track's sectors (incl. pregap) start in the file

    var dataOffset: UInt64 { fileOffset + UInt64(pregap) * UInt64(sectorSize) }
    var isAudio: Bool { mode == 0 }
    var typeName: String {
        switch mode {
        case 0: return "Audio"
        case 1: return "Mode 1"
        default: return "Mode 2 (XA)"
        }
    }
}

/// Fields from the Dreamcast boot sector (IP.BIN) at the start of the boot track.
struct DreamcastBootInfo: Hashable {
    let title: String
    let productNumber: String
    let version: String
    let releaseDate: String
}

struct CDIImage {
    let url: URL
    let formatVersion: String
    let sessions: [[CDITrack]]
    let bootInfo: DreamcastBootInfo?

    var tracks: [CDITrack] { sessions.flatMap { $0 } }

    /// Audio/Data or Data/Data — the two self-boot layouts.
    var layoutName: String {
        guard sessions.count == 2, let first = sessions.first?.first else {
            return "\(sessions.count) session(s)"
        }
        return first.isAudio ? "Audio/Data" : "Data/Data"
    }

    /// Last LBA the disc will need (for a capacity check).
    var endLBA: UInt64 {
        guard let last = tracks.last else { return 0 }
        return UInt64(last.startLBA) + UInt64(last.length)
    }

    /// How many sectors later than in the image session 2 is likely to start when the
    /// first session is burned Track-At-Once: the drive adds 2 run-out sectors after each
    /// track, and pads short tracks to 450 sectors (both observed on real drives). The
    /// check after step 1 measures the real value; this is for the up-front fit check.
    var predictedShift: Int {
        guard sessions.count >= 2 else { return 0 }
        return sessions.dropLast().joined().reduce(0) { sum, t in
            sum + 2 + max(0, 450 - Int(t.length))
        }
    }

    /// Things the user should know before burning. Empty means it looks like a normal self-boot image.
    var warnings: [String] {
        var w: [String] = []
        if sessions.count != 2 {
            w.append("Dreamcast self-boot discs have 2 sessions; this image has \(sessions.count).")
        }
        if let boot = sessions.last?.first {
            if boot.isAudio { w.append("The last session starts with an audio track, so the Dreamcast has nothing to boot.") }
            if boot.mode != 2 { w.append("The boot track isn't Mode 2 (XA). It may not boot.") }
        }
        if bootInfo == nil {
            w.append("No Dreamcast boot header (IP.BIN) found at the start of the last session.")
        }
        return w
    }

    // MARK: - Loading

    static func load(from url: URL) throws -> CDIImage {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }

        let fileSize = try fh.seekToEnd()
        guard fileSize > 8 else { throw CDIError.notCDI }

        // Footer: version, then header offset.
        try fh.seek(toOffset: fileSize - 8)
        guard let footer = try fh.read(upToCount: 8), footer.count == 8 else { throw CDIError.truncated }
        var fc = ByteCursor(footer)
        let version = try fc.u32()
        let headerOffset = try fc.u32()

        let v2: UInt32 = 0x8000_0004, v3: UInt32 = 0x8000_0005, v35: UInt32 = 0x8000_0006
        let versionName: String
        switch version {
        case v2: versionName = "2"
        case v3: versionName = "3"
        case v35: versionName = "3.5 / 4"
        default: throw CDIError.notCDI
        }
        guard headerOffset > 0 else { throw CDIError.truncated }

        let headerPos: UInt64 = (version == v35) ? fileSize &- UInt64(headerOffset) : UInt64(headerOffset)
        guard headerPos < fileSize - 8 else { throw CDIError.truncated }

        try fh.seek(toOffset: headerPos)
        guard let header = try fh.read(upToCount: Int(fileSize - headerPos)) else { throw CDIError.truncated }
        var c = ByteCursor(header)

        let sessionCount = Int(try c.u16())
        guard sessionCount > 0, sessionCount < 100 else { throw CDIError.unsupported("bad session count \(sessionCount)") }

        let startMark: [UInt8] = [0, 0, 0x01, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]
        var sessions: [[CDITrack]] = []
        var position: UInt64 = 0
        var trackNumber = 0

        for s in 1...sessionCount {
            let trackCount = Int(try c.u16())
            if trackCount == 0 { break }   // trailing open session
            var list: [CDITrack] = []

            for _ in 0..<trackCount {
                if try c.u32() != 0 { try c.skip(8) }          // extra data (DJ 3.00.780+)
                guard try c.bytes(10) == startMark, try c.bytes(10) == startMark else {
                    throw CDIError.unsupported("track start mark not found")
                }
                try c.skip(4)
                let nameLength = Int(try c.u8())
                try c.skip(nameLength)                          // original filename
                try c.skip(11)
                try c.skip(4)
                try c.skip(4)
                if try c.u32() == 0x8000_0000 { try c.skip(8) } // DJ4
                try c.skip(2)
                let pregap = try c.u32()
                let length = try c.u32()
                try c.skip(6)
                let mode = Int(try c.u32())
                try c.skip(12)
                let startLBA = try c.u32()
                let totalLength = try c.u32()
                try c.skip(16)
                let sectorSizeValue = try c.u32()
                let sectorSize: Int
                switch sectorSizeValue {
                case 0: sectorSize = 2048
                case 1: sectorSize = 2336
                case 2: sectorSize = 2352
                case 4: sectorSize = 2448
                default: throw CDIError.unsupported("sector size code \(sectorSizeValue)")
                }
                guard mode <= 2 else { throw CDIError.unsupported("track mode \(mode)") }
                try c.skip(29)
                if version != v2 {
                    try c.skip(5)
                    if try c.u32() == 0xFFFF_FFFF { try c.skip(78) } // extra data (DJ 3.00.780+)
                }
                guard pregap <= totalLength else { throw CDIError.unsupported("pregap longer than track") }

                trackNumber += 1
                list.append(CDITrack(session: s, number: trackNumber, mode: mode, sectorSize: sectorSize,
                                     pregap: pregap, length: length, totalLength: totalLength,
                                     startLBA: startLBA, fileOffset: position))
                position += UInt64(totalLength) * UInt64(sectorSize)
            }

            // Session trailer.
            try c.skip(4)
            try c.skip(8)
            if version != v2 { try c.skip(1) }
            sessions.append(list)
        }

        guard !sessions.isEmpty else { throw CDIError.unsupported("no tracks") }
        guard position <= headerPos else { throw CDIError.truncated }

        // Boot header from the first sector of the last session.
        var boot: DreamcastBootInfo? = nil
        if let bootTrack = sessions.last?.first, !bootTrack.isAudio {
            try fh.seek(toOffset: bootTrack.dataOffset)
            if let sector = try fh.read(upToCount: bootTrack.sectorSize), sector.count == bootTrack.sectorSize,
               let user = userData(of: sector) {
                boot = parseIPBin(user)
            }
        }

        return CDIImage(url: url, formatVersion: versionName, sessions: sessions, bootInfo: boot)
    }

    /// The 2048 bytes of user data inside a stored sector.
    static func userData(of sector: Data) -> Data? {
        let b = [UInt8](sector)
        switch b.count {
        case 2048: return Data(b)
        case 2336: return Data(b[8..<2056])
        case 2352, 2448:
            if b[15] == 1 { return Data(b[16..<2064]) }
            if b[15] == 2 { return Data(b[24..<2072]) }
            return nil
        default: return nil
        }
    }

    private static func parseIPBin(_ d: Data) -> DreamcastBootInfo? {
        let b = [UInt8](d)
        guard b.count >= 0x100, String(bytes: b[0..<15], encoding: .ascii) == "SEGA SEGAKATANA" else { return nil }
        func field(_ off: Int, _ len: Int) -> String {
            let s = String(bytes: b[off..<(off + len)], encoding: .ascii)
                ?? String(decoding: b[off..<(off + len)], as: UTF8.self)
            return s.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        }
        var date = field(0x50, 8)
        if date.count == 8, date.allSatisfy(\.isNumber) {
            let a = Array(date)
            date = "\(String(a[0..<4]))-\(String(a[4..<6]))-\(String(a[6..<8]))"
        }
        let title = field(0x80, 128)
        return DreamcastBootInfo(title: title.isEmpty ? "Untitled" : title,
                                 productNumber: field(0x40, 10),
                                 version: field(0x4A, 6),
                                 releaseDate: date)
    }
}

/// Little-endian reader over a Data blob with bounds checks.
struct ByteCursor {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    private mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, offset + n <= bytes.count else { throw CDIError.truncated }
        defer { offset += n }
        return bytes[offset..<(offset + n)]
    }

    mutating func skip(_ n: Int) throws { _ = try take(n) }
    mutating func bytes(_ n: Int) throws -> [UInt8] { Array(try take(n)) }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u16() throws -> UInt16 {
        let s = try take(2); let i = s.startIndex
        return UInt16(s[i]) | UInt16(s[i + 1]) << 8
    }
    mutating func u32() throws -> UInt32 {
        let s = try take(4); let i = s.startIndex
        return UInt32(s[i]) | UInt32(s[i + 1]) << 8 | UInt32(s[i + 2]) << 16 | UInt32(s[i + 3]) << 24
    }
}
