//
//  DiscCheck.swift
//  DCBurner
//
//  Reads the layout of the disc in the drive with Apple's `drutil trackinfo`.
//  Only used on a disc holding just the first (audio/data) session, which
//  macOS can read without trouble.
//

import Foundation

struct DiscCheck {
    let raw: String
    /// Next writable address of the open disc, if drutil reported one.
    let nextWritable: Int?
    /// Every trackStartAddress value, in order.
    let trackStarts: [Int]

    /// Runs `drutil trackinfo` off the main thread, killing it after `timeout` seconds.
    static func run(timeout: TimeInterval = 45) async -> DiscCheck {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/drutil")
                p.arguments = ["trackinfo"]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                do { try p.run() } catch {
                    cont.resume(returning: DiscCheck(raw: "Couldn't run drutil: \(error.localizedDescription)",
                                                     nextWritable: nil, trackStarts: []))
                    return
                }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                var text = String(decoding: data, as: UTF8.self)
                if p.terminationReason == .uncaughtSignal { text += "\n(drutil timed out after \(Int(timeout)) s)" }
                cont.resume(returning: parse(text))
            }
        }
    }

    /// drutil prints lines like `nextWritableAddress: 11702`. Parse leniently.
    static func parse(_ text: String) -> DiscCheck {
        var nwa: Int? = nil
        var starts: [Int] = []
        let pattern = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z ]*?)\s*[:=]\s*(-?\d+)\b"#)
        let ns = text as NSString
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)).lowercased().replacingOccurrences(of: " ", with: "")
            guard let value = Int(ns.substring(with: m.range(at: 2))) else { continue }
            if key.hasSuffix("nextwritableaddress") { nwa = value }       // keep the last (the open track)
            if key.hasSuffix("trackstartaddress") { starts.append(value) }
        }
        return DiscCheck(raw: text.trimmingCharacters(in: .whitespacesAndNewlines), nextWritable: nwa, trackStarts: starts)
    }
}
