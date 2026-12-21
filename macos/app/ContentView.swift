// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    PreviewView(gv: c.gv, mode: c.deinterlace, standard: c.standard)
                    PreviewOverlay()
                }
                Divider()
                TransportBar()
            }
            Divider()
            Sidebar()
                .frame(width: 310)
        }
        .alert(item: $c.alert) { a in
            Alert(title: Text(a.title), message: Text(a.message))
        }
    }
}

// MARK: - preview overlay

private struct PreviewOverlay: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        switch c.deviceState {
        case .searching:
            card(icon: "cable.connector", title: "Connect your GV-USB2",
                 detail: "Capture starts as soon as it is plugged in.")
        case .starting:
            card(icon: "hourglass", title: "Starting…", detail: nil)
        case .failed(let message):
            card(icon: "exclamationmark.triangle", title: "Can't use the GV-USB2", detail: message)
        case .running:
            VStack {
                if c.signal == 0 {
                    Label("No video signal: check the \(c.input.title) cable and press Play",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.65))
                        .foregroundColor(.yellow)
                        .cornerRadius(6)
                        .padding(.top, 12)
                }
                Spacer()
            }
        }
    }

    private func card(icon: String, title: String, detail: String?) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 34))
            Text(title).font(.title2)
            if let d = detail {
                Text(d).font(.callout).multilineTextAlignment(.center)
                    .foregroundColor(.white.opacity(0.7))
                    .frame(maxWidth: 380)
            }
        }
        .foregroundColor(.white)
        .padding(24)
    }
}

// MARK: - transport bar

private struct TransportBar: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        HStack(spacing: 16) {
            Button(action: c.toggleRecording) {
                HStack(spacing: 8) {
                    if c.recState == .recording {
                        RoundedRectangle(cornerRadius: 2).fill(Color.primary).frame(width: 10, height: 10)
                    } else {
                        Circle().fill(c.canRecord ? Color.red : Color.secondary).frame(width: 12, height: 12)
                    }
                    Text(c.recState == .recording ? "Stop" : c.recState == .finishing ? "Finishing…" : "Record")
                        .frame(minWidth: 70, alignment: .leading)
                }
            }
            .controlSize(.large)
            .disabled(!(c.canRecord || c.recState == .recording))
            .help("Start or stop recording (⌘R)")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if c.recState == .recording {
                        Circle().fill(Color.red).frame(width: 8, height: 8)
                    }
                    Text(timecode(c.recState == .idle && c.recBytes == 0 ? 0 : c.recElapsed))
                        .font(.system(size: 20, weight: .medium, design: .monospaced))
                }
                Text(detailLine).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }

            Spacer(minLength: 8)

            SignalBadge()

            VStack(spacing: 3) {
                LevelMeter(level: c.levelLeft)
                LevelMeter(level: c.levelRight)
            }
            .frame(width: 110)
            .help("Audio level, left and right")

            Button { c.muted.toggle() } label: {
                Image(systemName: c.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(c.muted ? "Unmute the preview audio" : "Mute the preview audio (recording is not affected)")
            Slider(value: $c.volume, in: 0...1)
                .frame(width: 80)
                .disabled(c.muted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var detailLine: String {
        switch c.recState {
        case .idle:
            if c.recBytes > 0, let url = c.recURL {
                return (c.lastStopReason.map { $0 + " · " } ?? "")
                    + "Saved \(url.lastPathComponent) · \(bytes(c.recBytes))"
            }
            return c.ffmpegPath == nil ? "Install ffmpeg to record (brew install ffmpeg)" : "Ready to record"
        case .recording, .finishing:
            if c.waitingForVideo {
                return "Waiting for video from the deck: press Play. Recording starts with the first frame."
            }
            var s = bytes(c.recBytes)
            if c.recDuplicated > 0 || c.recDropped > 0 {
                s += " · \(c.recDuplicated) repeated, \(c.recDropped) dropped frames"
            }
            if c.recState == .finishing { s += " · finishing the file…" }
            if c.recState == .recording && c.blankFor >= 1 {
                s += " · blank for \(timecode(c.blankFor)), stops at \(timecode(Double(c.autoStop.rawValue)))"
            }
            return s
        }
    }
}

private struct SignalBadge: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        let (color, text): (Color, String) = {
            guard c.deviceState == .running else { return (.secondary, "No device") }
            if c.signal == 0 { return (.orange, "No signal") }
            if c.signal < 0 { return (.secondary, "…") }
            switch c.pictureKind {
            case .programme: return (.green, "Picture")
            case .snow: return (.orange, "Snow")
            case .blank: return (.orange, "Blank")
            case .noSignal: return (.orange, "No signal")
            case .unknown: return (.secondary, "…")
            }
        }()
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.caption)
        }
        .help("What the tape is showing: a picture, snow (unrecorded tape), a blank screen or no signal. Auto-stop uses this.")
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { g in
            let db = 20 * log10(max(level, 1e-5))
            let frac = CGFloat(max(0, min(1, (db + 60) / 60)))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.12))
                RoundedRectangle(cornerRadius: 2)
                    .fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * frac)
            }
        }
        .frame(height: 5)
    }
}

// MARK: - sidebar

private struct Sidebar: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SourceSection()
                PictureSection()
                PreviewSection()
                TapeSection()
                RecordingSection()
                LastRecordingSection()
            }
            .padding(14)
        }
    }
}

private struct SectionBox<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
        } label: {
            Text(title).font(.headline)
        }
    }
}

private struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SourceSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        SectionBox(title: "Source") {
            Picker("Input", selection: $c.input) {
                ForEach(VideoInput.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Picker("Standard", selection: $c.standard) {
                ForEach(VideoStandard.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if c.recState != .idle {
                Caption("Input and standard are locked while recording.")
            }
            Caption(audioText)
            if let p = c.audioProblem {
                Text(p).font(.caption).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(c.recState != .idle)
    }

    private var audioText: String {
        switch c.audioSource {
        case GVS_AUDIO_USB: return "Audio: read from the GV-USB2 directly."
        case GVS_AUDIO_SYSTEM:
            return "Audio: through macOS's “I-O DATA GV-USB2” input"
                + (c.audioFlowing ? " (receiving)." : " (no sound data yet).")
        default: return "Audio: starts with the device."
        }
    }
}

private struct PictureSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        SectionBox(title: "Picture") {
            ForEach(PictureControl.all) { pc in
                HStack(spacing: 6) {
                    Text(pc.name).frame(width: 74, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(c.picture[pc.index]) },
                        set: { c.setPicture(pc.index, Int($0.rounded())) }),
                           in: pc.range)
                    Text("\(c.picture[pc.index])")
                        .monospacedDigit()
                        .frame(width: 32, alignment: .trailing)
                }
            }
            HStack(spacing: 6) {
                Text("Position").frame(width: 74, alignment: .leading)
                Stepper(value: $c.hdelay, in: 1...60) {
                    Text("\(c.hdelay)").monospacedDigit()
                }
                Spacer()
            }
            .help("Horizontal picture position. Lower moves the picture right.")
            HStack {
                Caption("For archiving, leave these at their defaults.")
                Spacer()
                Button("Reset") { c.resetPicture() }
                    .disabled(c.pictureDefaults == nil
                              || (c.pictureDefaults! == c.picture && c.hdelay == Int(GVS_HDELAY_DEFAULT)))
            }
        }
        .disabled(c.deviceState != .running)
    }
}

private struct PreviewSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        SectionBox(title: "Preview deinterlacing") {
            Picker("Deinterlace", selection: $c.deinterlace) {
                ForEach(DeinterlaceMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Caption(c.deinterlace.help + " Affects the preview only.")
        }
    }
}

private struct TapeSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        SectionBox(title: "Tape") {
            TextField("Label (used in the file name)", text: $c.tapeLabel)
            TextField("Deck", text: $c.deckName)
            TextField("Notes", text: $c.tapeNotes)
            Caption("Saved in the recording's .json file.")
        }
        .disabled(c.recState != .idle)
    }
}

private struct LastRecordingSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        if let url = c.lastRecording {
            SectionBox(title: "Last recording") {
                Text(url.lastPathComponent).font(.callout).lineLimit(2)
                if let r = c.lastStopReason { Caption(r + ".") }
                if let p = c.checkProgress {
                    HStack {
                        ProgressView(value: p)
                        Button("Cancel") { c.cancelCheck() }.controlSize(.small)
                    }
                    Caption("Checking the file…")
                } else if c.checkedFile == url && !c.checks.isEmpty {
                    ForEach(c.checks) { ch in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: icon(ch.status)).foregroundColor(color(ch.status))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ch.name).font(.caption).bold()
                                Text(ch.detail).font(.caption).foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                Button("Show in Finder") { c.revealLastRecording() }
            }
        }
    }

    private func icon(_ s: FileCheck.Status) -> String {
        switch s {
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        case .info: return "info.circle"
        }
    }

    private func color(_ s: FileCheck.Status) -> Color {
        switch s {
        case .pass: return .green
        case .warn: return .orange
        case .fail: return .red
        case .info: return .secondary
        }
    }
}

private struct RecordingSection: View {
    @EnvironmentObject var c: CaptureController

    var body: some View {
        SectionBox(title: "Recording") {
            Picker("Format", selection: $c.format) {
                ForEach(RecordingFormat.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .disabled(c.recState != .idle)
            Caption(c.format.help)

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(abbreviated(c.folder.path))
                    .lineLimit(1).truncationMode(.middle)
                    .help(c.folder.path)
                Spacer()
                Button("Change…") { c.chooseFolder() }
                    .disabled(c.recState != .idle)
            }
            if let free = c.freeSpace {
                if let m = c.recordingMinutesLeft {
                    let room = m >= 120 ? String(format: "%.0f hours", Double(m) / 60) : "\(m) min"
                    Text("\(bytes(free)) free · room for about \(room) of \(c.format.shortTitle)")
                        .font(.caption)
                        .foregroundColor(m < 120 ? .orange : .secondary)
                        .help("Recordings stop safely, keeping the file, when less than 2 GB is left")
                } else {
                    Caption("\(bytes(free)) free")
                }
            }

            Picker("End of tape", selection: $c.autoStop) {
                ForEach(AutoStop.allCases) { Text($0.title).tag($0) }
            }
            .help("Stops when the picture has been snow, a blank screen or no signal for this long, once the programme has started")
            Caption("Stops once the tape has shown snow, a blank screen or no signal for this long, after at least 10 s of picture. Home tapes often have short blank gaps between recordings: pick a time longer than those.")

            Picker("Time limit", selection: $c.stopAfter) {
                ForEach(StopAfter.allCases) { Text($0.title).tag($0) }
            }
            .help("Stops the recording after this long, whatever the tape shows")

            Divider()

            Toggle("Save capture info (.json, .frames.csv)", isOn: $c.saveMetadata)
                .disabled(c.recState != .idle)
            Toggle("Check the file after recording", isOn: $c.checkAfterRecording)
            Caption("Reads the recording back: decodes every frame, compares frame count and audio length, checks field order, silences and peaks, and saves a SHA-256 checksum. Takes about a quarter of the recording's length.")

            if c.ffmpegPath == nil {
                Text("ffmpeg was not found. Install it with “brew install ffmpeg”, then reopen GV Capture.")
                    .font(.caption).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

// MARK: - formatting

func timecode(_ seconds: Double) -> String {
    let t = Int(max(0, seconds))
    return String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
}

func bytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}
