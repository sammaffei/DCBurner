//
//  BurnModel.swift
//  DCBurner
//

import AppKit
import Foundation
import SwiftUI

@MainActor
final class BurnModel: ObservableObject {

    enum Method: String, CaseIterable, Identifiable {
        case twoStep = "Two steps, adapt the boot track to the drive (recommended)"
        case singlePass = "Single pass (no check, not recommended)"
        var id: String { rawValue }
    }

    /// What the Burn button will do right now.
    enum Action { case burnAll, burnFirstSession, writeBootSession }

    // Image
    @Published var image: CDIImage?
    @Published var imageError: String?

    // Burners
    @Published var deviceNames: [String] = []
    @Published var selectedDevice: String = ""
    @Published var deviceInfo: DCDeviceInfo?
    private var devices: [DRDevice] = []

    // Options
    @Published var speedX: Double = 4          // slow burns are the most reliable for Dreamcast
    @Published var simulate = false
    @Published var ejectWhenDone = true
    @Published var method: Method = .twoStep

    // Step-2 check
    @Published var isChecking = false
    @Published var check: DiscCheck?
    /// Where step 2 will actually start, and the filesystem fix-ups needed to boot from there.
    @Published var bootStartLBA: Int?
    @Published var relocation: ISORelocation?
    @Published var checkVerdict: String?
    @Published var checkOK = false

    // Burn state
    @Published var isBurning = false
    @Published var progress: Double = 0
    @Published var statusText = "Ready"
    @Published var log: [LogLine] = []
    @Published var lastResult: Result<Void, Error>?

    struct LogLine: Identifiable { let id = UUID(); let text: String }
    struct Speed: Hashable { let label: String; let x: Double }
    let speeds = [Speed(label: "4×", x: 4), Speed(label: "8×", x: 8), Speed(label: "16×", x: 16),
                  Speed(label: "24×", x: 24), Speed(label: "Max", x: 0)]

    private var burner: DCBurner?
    private var pollTimer: Timer?

    init() {
        refreshDevices()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshDevices() }
        }
    }

    var busy: Bool { isBurning || isChecking }
    var hasImage: Bool { image != nil }

    // MARK: - Image

    func open(_ url: URL) {
        lastResult = nil
        imageError = nil
        image = nil
        check = nil
        checkVerdict = nil
        relocation = nil
        bootStartLBA = nil
        if url.pathExtension.lowercased() == "cdi" {
            openCDI(url)
        } else {
            imageError = "DC Burner burns .cdi (DiscJuggler) images. GDI and CHD files need converting to a self-boot CDI with another tool first."
        }
    }

    private func openCDI(_ url: URL) {
        do {
            let img = try CDIImage.load(from: url)
            image = img
            append("Loaded \(url.lastPathComponent): \(img.bootInfo?.title ?? "unknown title"), \(img.layoutName), CDI v\(img.formatVersion)")
            for t in img.tracks {
                append("  S\(t.session) T\(t.number): \(t.typeName), \(t.length) sectors @ LBA \(t.startLBA), pregap \(t.pregap), \(t.sectorSize)-byte sectors")
            }
            img.warnings.forEach { append("  ⚠︎ \($0)") }
        } catch {
            imageError = error.localizedDescription
        }
    }

    @Published var isEjecting = false

    /// Ejects the disc. If DiscRecording can't (e.g. the drive is stuck on a bad disc),
    /// falls back to `drutil eject`, and finally tells the user about the pinhole.
    func ejectDisc() {
        guard !isBurning, !isEjecting, let device = currentDevice else { return }
        isEjecting = true
        statusText = "Ejecting…"
        append("Ejecting the disc…")
        Task {
            let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                if DCBurner.ejectDisc(in: device) { return true }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/drutil")
                p.arguments = ["eject"]
                guard (try? p.run()) != nil else { return false }
                let deadline = Date().addingTimeInterval(20)
                while p.isRunning && Date() < deadline { usleep(200_000) }
                if p.isRunning { p.terminate(); return false }
                return p.terminationStatus == 0
            }.value
            isEjecting = false
            if ok {
                statusText = "Disc ejected."
                append("✓ Disc ejected.")
                // An unfinished two-step burn is abandoned; the open disc can be finished later.
                check = nil
                checkVerdict = nil
                relocation = nil
                bootStartLBA = nil
            } else {
                statusText = "The drive didn't eject. Unplug it, plug it back in and press its button, or use the pinhole."
                append("✗ Eject failed. Unplug the burner, plug it back in and press its eject button straight away, or use the emergency-eject pinhole.")
            }
            refreshDevices()
        }
    }

    /// Called when a file is dropped while a burn or disc check is running.
    func refuseDrop() {
        statusText = isBurning ? "Wait for the burn to finish before opening another image."
                               : "Wait for the disc check to finish before opening another image."
    }

    // MARK: - Devices

    func refreshDevices() {
        guard !busy else { return }
        devices = DCBurner.availableDevices()
        deviceNames = devices.map { DCBurner.info(for: $0).name }
        if !deviceNames.contains(selectedDevice) { selectedDevice = deviceNames.first ?? "" }
        deviceInfo = currentDevice.map { DCBurner.info(for: $0) }
    }

    private var currentDevice: DRDevice? {
        guard let i = deviceNames.firstIndex(of: selectedDevice), i < devices.count else { return nil }
        return devices[i]
    }

    // MARK: - What to do next

    var action: Action {
        guard let image, image.sessions.count >= 2 else { return .burnAll }
        if let info = deviceInfo, info.mediaPresent, !info.mediaIsBlank, info.mediaIsAppendable { return .writeBootSession }
        return (method == .twoStep && !simulate) ? .burnFirstSession : .burnAll
    }

    var actionTitle: String {
        switch action {
        case .burnAll: return simulate ? "Simulate Burn" : "Burn"
        case .burnFirstSession: return "Burn Step 1"
        case .writeBootSession: return "Burn Step 2"
        }
    }

    /// Why the Burn button is disabled, or nil if ready.
    var blocker: String? {
        guard let image else { return "Open a .cdi image." }
        guard let info = deviceInfo else { return "Connect a CD burner." }
        if !info.mediaPresent { return "Insert a blank CD-R." }
        if !info.mediaIsCD { return "The disc in the drive isn't a CD." }
        switch action {
        case .writeBootSession:
            if check == nil { return "Check the disc first." }
            if !checkOK { return checkVerdict ?? "The check didn't pass." }
            return nil
        default:
            if !info.mediaIsBlank { return "The disc isn't blank." }
            let shift = action == .burnFirstSession ? image.predictedShift : 0
            let needed = Int(image.endLBA) + shift
            if info.blocksFree > 0, needed > Int(info.blocksFree), shift > 0 {
                return "Won't fit: the drive shifts session 2 by about \(shift) sectors, so the game needs \(needed) of \(info.blocksFree). Try a 90-minute CD-R."
            }
            if info.blocksFree > 0, needed > Int(info.blocksFree) {
                return "Image needs \(needed) sectors; disc has \(info.blocksFree)."
            }
            return nil
        }
    }

    // MARK: - Burn

    func burn() {
        guard blocker == nil, let device = currentDevice else { return }
        guard let image else { return }
        let all = specs(for: image)

        let opts = DCBurnOptions()
        opts.speedX = speedX
        opts.simulate = simulate
        opts.ejectWhenDone = ejectWhenDone
        // In Track-At-Once the drive writes each session's 2-second gap itself.
        // If DiscRecording also writes one (its default), every later sector
        // shifts by 150 and the boot track misses LBA 11702. So: no extra gap.
        opts.firstTrackPregap = 0

        let sessions: [[DCTrackSpec]]
        let label: String
        switch action {
        case .burnAll:
            sessions = all
            opts.leaveOpen = false
            label = "all sessions"
        case .burnFirstSession:
            sessions = Array(all.dropLast())
            opts.leaveOpen = true
            label = "step 1 (session 1, disc left open)"
            append("Expecting session 2 near LBA \(Int(image.sessions.last?.first?.startLBA ?? 0) + image.predictedShift) (image: \(image.sessions.last?.first?.startLBA ?? 0), drive adds about \(image.predictedShift)).")
        case .writeBootSession:
            guard let start = bootStartLBA, let bootSpec = all.last?.first else { return }
            if let r = relocation, r.delta != 0 {
                bootSpec.sectorPatches = Dictionary(uniqueKeysWithValues:
                    r.patches.map { (NSNumber(value: $0.key), $0.value) })
            }
            bootSpec.expectedLBA = Int64(start)
            sessions = [all.last!]
            opts.leaveOpen = false
            opts.appendToDisc = true
            opts.simulate = false
            label = "step 2 (boot session at LBA \(start)\(relocation.map { $0.delta != 0 ? ", filesystem moved by \($0.delta)" : "" } ?? ""))"
        }
        let finishedStep = action

        let b = DCBurner(device: device)
        burner = b
        isBurning = true
        progress = 0
        lastResult = nil
        statusText = "Starting…"
        openLogFile(for: image, continuing: finishedStep == .writeBootSession)
        append("— Burning \(label), \(Date().formatted(date: .omitted, time: .standard)) —")

        b.burnSessions(sessions, options: opts,
            progress: { [weak self] fraction, status in
                Task { @MainActor in
                    self?.progress = fraction
                    self?.statusText = status
                }
            },
            log: { [weak self] line in
                Task { @MainActor in self?.append(line) }
            },
            completion: { [weak self] error in
                Task { @MainActor in self?.finished(error, step: finishedStep) }
            })
    }

    private func specs(for image: CDIImage) -> [[DCTrackSpec]] {
        image.sessions.map { session in
            session.map { t in
                let spec = DCTrackSpec()
                spec.path = image.url.path
                spec.dataOffset = t.dataOffset
                spec.sectorCount = t.length
                spec.sourceSectorSize = UInt32(t.sectorSize)
                spec.kind = t.mode == 0 ? .audio : (t.mode == 1 ? .mode1 : .mode2)
                spec.expectedLBA = Int64(t.startLBA)
                spec.expectedPregap = t.pregap
                return spec
            }
        }
    }

    func cancel() { burner?.cancel() }

    private func finished(_ error: Error?, step: Action) {
        isBurning = false
        burner = nil
        if let error {
            statusText = error.localizedDescription
            lastResult = .failure(error)
            append("✗ \(error.localizedDescription)")
            refreshDevices()
            return
        }
        progress = 1
        lastResult = .success(())
        switch step {
        case .burnFirstSession:
            statusText = "Step 1 done. Leave the disc in — checking it…"
            append("✓ Step 1 written. Disc left open.")
            check = nil
            Task { await waitThenCheck() }
        case .writeBootSession, .burnAll:
            statusText = simulate && step == .burnAll
                ? "Simulation finished — no data was written."
                : "Done! Try the disc in your Dreamcast."
            append("✓ \(statusText)")
            check = nil
            checkVerdict = nil
            relocation = nil
            bootStartLBA = nil
            refreshDevices()
        }
    }

    // MARK: - Check (between step 1 and step 2)

    private func waitThenCheck() async {
        isChecking = true
        for _ in 0..<90 {
            if let d = currentDevice {
                let info = DCBurner.info(for: d)
                if info.mediaPresent && info.mediaIsAppendable { break }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        isChecking = false
        refreshDevices()
        await checkDisc()
    }

    func checkDisc() async {
        guard let image, let boot = image.sessions.last?.first else { return }
        isChecking = true
        statusText = "Reading the disc layout…"
        if let info = deviceInfo { append("Disc: \(info.mediaSummary)\n  media: \(info.mediaDump)") }
        append("Running drutil trackinfo…")
        let result = await DiscCheck.run()
        isChecking = false
        check = result
        append(result.raw.isEmpty ? "(drutil printed nothing)" : result.raw)

        let expected = Int(boot.startLBA)
        checkOK = false
        relocation = nil
        bootStartLBA = nil
        guard let nwa = result.nextWritable else {
            checkVerdict = "drutil didn't report where session 2 would start. Copy the log and send it over before writing step 2."
            append(checkVerdict!)
            statusText = "Check didn't pass."
            refreshDevices()
            return
        }
        let delta = nwa - expected
        append("Session 2 will start at \(nwa); the image was built for \(expected) (difference \(delta)).")
        if delta == 0 {
            bootStartLBA = nwa
            checkOK = true
            checkVerdict = "Session 2 starts at \(nwa), exactly where the game expects. Ready for step 2."
        } else if let free = deviceInfo?.blocksFree, free > 0, UInt64(boot.length) > free {
            checkVerdict = "The boot track won't fit on the rest of this disc."
        } else {
            do {
                let r = try ISORelocator.relocate(image: image, track: boot, delta: delta)
                relocation = r
                bootStartLBA = nwa
                checkOK = true
                append("Filesystem fix-up: \(r.directories) folder(s), \(r.entries) entries, \(r.patches.count) sector(s) rewritten.")
                append("Boot file: \(r.bootFileNote)")
                if let warning = r.bootFileWarning {
                    relocation = nil
                    bootStartLBA = nil
                    checkOK = false
                    checkVerdict = warning
                    append(checkVerdict!)
                    statusText = "Check didn't pass."
                    refreshDevices()
                    return
                }
                checkVerdict = "Session 2 starts at \(nwa), \(delta > 0 ? "\(delta) sectors later" : "\(-delta) sectors earlier") than the image was built for. DC Burner will adjust the game's file table so it still boots. Ready for step 2."
            } catch {
                checkVerdict = "Session 2 would start at \(nwa) instead of \(expected), and the file table couldn't be adjusted: \(error.localizedDescription)"
            }
        }
        append(checkVerdict!)
        statusText = checkOK ? "Disc checked — ready for step 2." : "Check didn't pass."
        refreshDevices()
    }

    // MARK: - Log

    // MARK: - Log files

    /// ~/Library/Logs/DC Burner — one file per disc (step 1 and step 2 go in the same file).
    static let logFolder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DC Burner", isDirectory: true)
    private var logFile: FileHandle?
    private var logFileImage: URL?

    /// Starts a log file for the disc being burned, seeded with everything logged so far.
    /// Step 2 of the same image keeps writing to the step-1 file.
    private func openLogFile(for image: CDIImage, continuing: Bool) {
        if continuing, logFile != nil, logFileImage == image.url { return }
        try? logFile?.close()
        logFile = nil
        do {
            try FileManager.default.createDirectory(at: Self.logFolder, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let stamp = f.string(from: Date())
            let game = (image.bootInfo?.title ?? image.url.deletingPathExtension().lastPathComponent)
                .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            let url = Self.logFolder.appendingPathComponent("\(stamp) \(game).log")
            FileManager.default.createFile(atPath: url.path, contents: Data((logText + "\n").utf8))
            logFile = try FileHandle(forWritingTo: url)
            try logFile?.seekToEnd()
            logFileImage = image.url
        } catch {
            log.append(LogLine(text: "⚠︎ Couldn't save the log to a file: \(error.localizedDescription)"))
        }
    }

    func showLogFolder() {
        try? FileManager.default.createDirectory(at: Self.logFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.logFolder)
    }

    func append(_ s: String) {
        if let logFile { try? logFile.write(contentsOf: Data((s + "\n").utf8)) }
        log.append(LogLine(text: s))
        if log.count > 3000 { log.removeFirst(log.count - 3000) }
    }

    var logText: String { log.map(\.text).joined(separator: "\n") }
}
