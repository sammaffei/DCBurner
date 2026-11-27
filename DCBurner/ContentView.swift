//
//  ContentView.swift
//  DCBurner
//

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var model: BurnModel
    @State private var importing = false
    @State private var dropTargeted = false

    private var imageTypes: [UTType] {
        [UTType(filenameExtension: "cdi")].compactMap { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The track list and the log are the flexible parts: they shrink (and scroll)
            // so the burner settings and Burn button always stay visible.
            imageSection
            burnerSection.layoutPriority(1)
            if model.action == .writeBootSession || model.isChecking { stepTwoSection.layoutPriority(1) }
            burnControls.layoutPriority(1)
            logSection
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 700)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .overlay {
            if dropTargeted && !model.busy && model.image != nil {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08)))
                    .overlay(Text("Drop to open this image").font(.title2.bold()).foregroundStyle(Color.accentColor))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: imageTypes.isEmpty ? [.data] : imageTypes) { result in
            if case .success(let url) = result { model.open(url) }
        }
    }

    // MARK: Image

    private var imageSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if let img = model.image {
                    HStack(alignment: .top) {
                        Image(systemName: "opticaldisc")
                            .font(.system(size: 34))
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(img.bootInfo?.title ?? img.url.deletingPathExtension().lastPathComponent)
                                .font(.title3.bold())
                            Text(subtitle(img)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Change…") { importing = true }.disabled(model.busy)
                    }
                    trackTable(img)
                    ForEach(img.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(.callout)
                    }
                } else {
                    dropZone
                }
                if let err = model.imageError {
                    Label(err, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("Image") }
    }

    /// Drops are accepted anywhere in the window (the track list's scroll view would
    /// otherwise swallow them), at any time except while a burn or disc check is running.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let p = providers.first else { return false }
        if model.busy {
            model.refuseDrop()
            return false
        }
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            // Finder can hand over a file-reference URL; turn it into a normal path URL.
            let fileURL = (url as NSURL).filePathURL ?? url
            Task { @MainActor in model.open(fileURL) }
        }
        return true
    }

    private var dropZone: some View {
        Button { importing = true } label: {
            VStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 30))
                Text("Drop a .cdi image here, or click to choose").font(.headline)
                Text("Self-boot Audio/Data and Data/Data CDIs — homebrew and commercial")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 120)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.5))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func subtitle(_ img: CDIImage) -> String {
        var parts = [img.layoutName, "CDI v\(img.formatVersion)"]
        if let b = img.bootInfo {
            if !b.productNumber.isEmpty { parts.append(b.productNumber) }
            if !b.releaseDate.isEmpty { parts.append(b.releaseDate) }
        }
        parts.append(img.url.lastPathComponent)
        return parts.joined(separator: " · ")
    }

    /// Column widths for the track list; the header and rows share them so they line up.
    private let trackColumns: [(title: String, width: CGFloat)] = [
        ("Session", 64), ("Track", 52), ("Type", 104), ("Sectors", 84), ("Start LBA", 84), ("Stored as", 80)
    ]
    private let trackRowHeight: CGFloat = 20

    private func trackRow(_ values: [String]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(trackColumns.enumerated()), id: \.offset) { i, col in
                Text(values[i]).frame(width: col.width, alignment: .leading).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    /// Header stays put; the rows scroll. The list takes only the height its rows need,
    /// and shrinks (scrolling) when the window doesn't have room for all of them.
    private func trackTable(_ img: CDIImage) -> some View {
        let contentHeight = CGFloat(img.tracks.count) * trackRowHeight + 4
        return VStack(alignment: .leading, spacing: 4) {
            trackRow(trackColumns.map(\.title))
                .font(.caption.bold()).foregroundStyle(.secondary)
            Divider()
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(img.tracks) { t in
                        trackRow(["\(t.session)", "\(t.number)", t.typeName,
                                  "\(t.length)", "\(t.startLBA)", "\(t.sectorSize) B"])
                            .frame(height: trackRowHeight)
                    }
                }
                .font(.callout.monospacedDigit())
            }
            .frame(minHeight: min(contentHeight, trackRowHeight * 3 + 4), maxHeight: contentHeight)
        }
    }

    // MARK: Burner

    private var burnerSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if model.deviceNames.isEmpty {
                    Label("No CD burner found. Plug in a USB burner — it appears here automatically.",
                          systemImage: "cable.connector.slash")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Burner", selection: $model.selectedDevice) {
                        ForEach(model.deviceNames, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: model.selectedDevice) { _ in model.refreshDevices() }
                    .disabled(model.busy)
                    if let info = model.deviceInfo {
                        HStack {
                            Text("Disc: \(info.mediaSummary)").font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                model.ejectDisc()
                            } label: {
                                Label(model.isEjecting ? "Ejecting…" : "Eject", systemImage: "eject.fill")
                            }
                            .disabled(model.isBurning || model.isEjecting)
                            .help("Eject the disc. An unfinished two-step disc can be finished later.")
                        }
                    }
                }
                HStack(spacing: 20) {
                    Picker("Speed", selection: $model.speedX) {
                        ForEach(model.speeds, id: \.self) { Text($0.label).tag($0.x) }
                    }
                    .frame(width: 160)
                    Toggle("Simulate (laser off)", isOn: $model.simulate)
                    Toggle("Eject when done", isOn: $model.ejectWhenDone)
                }
                .disabled(model.busy)
                Picker("Method", selection: $model.method) {
                    ForEach(BurnModel.Method.allCases) { Text($0.rawValue).tag($0) }
                }
                .disabled(model.busy)
                if model.method == .twoStep && !model.simulate {
                    Text("Step 1 writes the first session and leaves the disc open. The app then reads where the drive will put the boot track, and step 2 adjusts the game's file table to match if needed.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Settings lock while busy; the Eject button stays usable unless a burn is running.
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("Burner") }
    }

    // MARK: Step 2

    private var stepTwoSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if model.isChecking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.statusText.isEmpty ? "Reading the disc layout… leave the disc in the drive." : model.statusText)
                    }
                } else {
                    if let verdict = model.checkVerdict, model.check != nil {
                        Label(verdict, systemImage: model.checkOK ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.checkOK ? .green : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("This disc has session 1 written and is still open. Check it before writing the boot track.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Button("Check Disc") { Task { await model.checkDisc() } }
                    }
                }
            }
            .disabled(model.isBurning)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("Step 2 — boot track") }
    }

    // MARK: Controls

    private var burnControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if model.isBurning {
                    Button(role: .cancel) { model.cancel() } label: { Label("Cancel", systemImage: "stop.fill") }
                        .controlSize(.large)
                } else {
                    Button { model.burn() } label: {
                        Label(model.actionTitle, systemImage: "flame.fill")
                            .frame(minWidth: 120)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(model.blocker != nil || model.isChecking)
                }
                Text(model.busy ? model.statusText : (model.blocker ?? model.statusText))
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
            }
            if model.isBurning || model.progress > 0 {
                ProgressView(value: model.progress)
            }
        }
    }

    private var statusColor: Color {
        if model.busy { return .primary }
        switch model.lastResult {
        case .success: return .green
        case .failure: return .red
        case .none: return .secondary
        }
    }

    // MARK: Log

    private var logSection: some View {
        GroupBox {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(model.log) { line in
                            Text(line.text)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(4)
                }
                .onChange(of: model.log.count) { _ in
                    if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .frame(minHeight: 140)
        } label: {
            HStack {
                Text("Log")
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.logText, forType: .string)
                }
                .buttonStyle(.link).font(.caption)
                Button("Show Saved Logs") { model.showLogFolder() }
                    .buttonStyle(.link).font(.caption)
                    .help("Every burn's log is saved in ~/Library/Logs/DC Burner")
            }
        }
    }
}
