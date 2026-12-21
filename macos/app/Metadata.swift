// SPDX-License-Identifier: BSD-3-Clause
import CryptoKit
import Foundation

// MARK: - sidecar files

/// The files written next to a recording:
///   NAME.json        capture settings, decoder registers, tape notes, stop
///                    reason, totals and (optionally) the file check
///   NAME.frames.csv  one line per frame slot: timing, what the capture did
///                    to it (repeated, short or lost field, not written),
///                    decoder lock status and picture measurements
/// Most of this cannot be recovered from the video file later, and it is
/// what a restoration tool needs to tell real frames from filled-in ones.
final class RecordingSession {
    let video: URL
    let json: URL
    let csv: URL
    let saveMetadata: Bool
    let started = Date()
    let frameDuration: Double

    /// filled in by the controller
    var info: [String: Any] = [:]
    var result: [String: Any] = [:]
    var verification: [String: Any]?

    private var csvHandle: FileHandle?
    private var pending = ""
    private let io = DispatchQueue(label: "GVCapture.metadata")

    init(video: URL, saveMetadata: Bool, frameDuration: Double) {
        self.video = video
        let base = video.deletingPathExtension()
        json = base.appendingPathExtension("json")
        csv = URL(fileURLWithPath: base.path + ".frames.csv")
        self.saveMetadata = saveMetadata
        self.frameDuration = frameDuration
        if saveMetadata {
            FileManager.default.createFile(atPath: csv.path, contents: Data((Self.csvHeader + "\n").utf8))
            csvHandle = try? FileHandle(forWritingTo: csv)
            csvHandle?.seekToEndOfFile()
        }
    }

    static let csvHeader = [
        "slot", "file_frame", "file_time_s", "usb_ms", "audio_samples",
        "duplicate", "short_field", "lost_field", "not_written", "drop_before", "no_video",
        "decoder_status", "no_signal", "h_lock", "v_lock", "colour_lock", "mono",
        "luma_mean", "luma_sd", "vnoise", "saturation", "picture",
    ].joined(separator: ",")

    func append(_ lines: UnsafeBufferPointer<gvs_frame_log>) {
        guard csvHandle != nil, !lines.isEmpty else { return }
        var out = ""
        out.reserveCapacity(lines.count * 120)
        for l in lines {
            let f = l.flags
            let st = Int(l.m.status)
            let status = st < 0 ? ",,,,,"
                : String(format: "%02x,%d,%d,%d,%d,%d", st, st >> 7 & 1, st >> 6 & 1, st >> 3 & 1, st >> 5 & 1, st >> 1 & 1)
            let fileTime = l.file_frame >= 0 ? String(format: "%.4f", Double(l.file_frame) * frameDuration) : ""
            out += "\(l.slot),\(l.file_frame),\(fileTime),\(String(format: "%.3f", l.usb_ms)),\(l.audio_samples),"
            let noVideo = f >> 5 & 1
            out += "\(f & 1),\(f >> 1 & 1),\(f >> 2 & 1),\(f >> 3 & 1),\(f >> 4 & 1),\(noVideo),\(status),"
            out += String(format: "%.1f,%.2f,%.3f,%.2f,", l.m.luma_mean, l.m.luma_sd, l.m.vnoise, l.m.saturation)
            out += (noVideo == 1 ? "no_video" : PictureKind.classify(l.m, audioDB: nil).rawValue) + "\n"
        }
        let data = Data(out.utf8)
        io.async { self.csvHandle?.write(data) }
    }

    func closeCSV() {
        io.sync {
            csvHandle?.closeFile()
            csvHandle = nil
        }
    }

    func writeJSON() {
        guard saveMetadata else { return }
        var doc = info
        doc["recording"] = result
        if let v = verification { doc["file_check"] = v }
        doc["files"] = ["video": video.lastPathComponent, "frame_log": csv.lastPathComponent]
        guard let data = try? JSONSerialization.data(withJSONObject: doc,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = json
        io.async { try? data.write(to: url, options: .atomic) }
    }
}

// MARK: - checking a finished recording

struct FileCheck: Identifiable {
    enum Status: String { case pass, warn, fail, info }
    let id = UUID()
    let name: String
    let status: Status
    let detail: String
}

/// Reads a finished recording back and checks it, as done by hand during
/// development: decodes every frame (FFV1 also checks its slice CRCs), counts
/// frames against what was written, compares audio and video lengths, looks
/// at field order, repeated frames, silent stretches and audio peaks, and
/// takes a SHA-256 of the file for later fixity checks.
final class FileVerifier {
    struct Expectation {
        let format: RecordingFormat
        let frameDuration: Double
        let framesWritten: UInt64
        let framesNotWritten: UInt64
        let duplicated: UInt64
        let filled: UInt64
        let droppedSource: UInt64
    }

    private let url: URL
    private let ffmpeg: String
    private let expect: Expectation
    private var process: Process?
    private let lock = NSLock()
    private var cancelled = false

    init(url: URL, ffmpeg: String, expect: Expectation) {
        self.url = url
        self.ffmpeg = ffmpeg
        self.expect = expect
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let p = process
        lock.unlock()
        p?.terminate()
    }

    /// Runs in the background; progress and completion come on the main queue.
    func run(progress: @escaping (Double) -> Void,
             completion: @escaping ([FileCheck], [String: Any]) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let (checks, record) = self.check(progress: progress)
            DispatchQueue.main.async { completion(checks, record) }
        }
    }

    private func check(progress: @escaping (Double) -> Void) -> ([FileCheck], [String: Any]) {
        var checks: [FileCheck] = []
        var record: [String: Any] = ["checked": ISO8601DateFormatter().string(from: Date())]

        // checksum alongside the decode
        var sha: String?
        let shaDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            sha = Self.sha256(of: self.url)
            shaDone.signal()
        }

        // stream properties
        let probe = runTool(path: (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe",
                            args: ["-v", "error", "-show_entries",
                                   "stream=index,codec_type,codec_name,width,height,field_order,sample_aspect_ratio,r_frame_rate,sample_rate,channels",
                                   "-of", "json", url.path])
        var fieldOrder = "?"
        if let p = probe, let obj = try? JSONSerialization.jsonObject(with: p.stdout) as? [String: Any],
           let streams = obj["streams"] as? [[String: Any]] {
            record["streams"] = streams
            if let v = streams.first(where: { $0["codec_type"] as? String == "video" }) {
                fieldOrder = v["field_order"] as? String ?? "unknown"
            }
        }

        // full decode: frame hashes, silences, peak level
        let md5 = FileManager.default.temporaryDirectory
            .appendingPathComponent("gvcapture-\(UUID().uuidString).framemd5")
        defer { try? FileManager.default.removeItem(at: md5) }
        let total = Double(expect.framesWritten) * expect.frameDuration
        let dec = runTool(path: ffmpeg, args: [
            "-nostdin", "-hide_banner", "-nostats", "-v", "info", "-progress", "pipe:1",
            "-i", url.path,
            "-map", "0:v:0", "-map", "0:a:0", "-f", "framemd5", md5.path,
            "-map", "0:a:0", "-af", "silencedetect=noise=-70dB:d=0.5,volumedetect", "-f", "null", "-",
        ], onStdoutLine: { line in
            if line.hasPrefix("out_time_us="), total > 0, let us = Double(line.dropFirst(12)) {
                progress(min(0.99, us / 1e6 / total))
            }
        })
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        if wasCancelled {
            return ([FileCheck(name: "Check", status: .info, detail: "Cancelled")], ["cancelled": true])
        }

        let stderr = dec.map { String(decoding: $0.stderr, as: UTF8.self) } ?? ""
        let lines = stderr.split(separator: "\n").map(String.init)
        let errorLines = lines.filter {
            let l = $0.lowercased()
            return !l.contains("silence") && !l.contains("volumedetect")
                && (l.contains("error") || l.contains("mismatch") || l.contains("corrupt") || l.contains("invalid"))
        }
        let decodedOK = dec?.status == 0 && errorLines.isEmpty
        checks.append(FileCheck(name: "Decodes cleanly", status: decodedOK ? .pass : .fail,
                                detail: decodedOK
                                    ? (expect.format == .ffv1 ? "Every frame decoded and passed its CRC check." : "Every frame decoded.")
                                    : (errorLines.prefix(3).joined(separator: "\n").isEmpty
                                       ? "ffmpeg could not read the file to the end."
                                       : errorLines.prefix(3).joined(separator: "\n"))))
        record["decode_errors"] = errorLines.prefix(20).map { $0 }

        // frame hashes
        var videoFrames = 0, repeats = 0
        var videoTB = expect.frameDuration, audioTB = 1.0 / 48000
        var audioEnd: Double = 0, videoEnd: Double = 0
        if let text = try? String(contentsOf: md5, encoding: .utf8) {
            var prev = ""
            text.enumerateLines { line, _ in
                if line.hasPrefix("#tb ") {
                    // "#tb 0: 1001/30000"
                    let parts = line.dropFirst(4).split(separator: ":")
                    if parts.count == 2 {
                        let frac = parts[1].trimmingCharacters(in: .whitespaces).split(separator: "/")
                        if frac.count == 2, let n = Double(frac[0]), let d = Double(frac[1]), d > 0 {
                            if parts[0] == "0" { videoTB = n / d } else { audioTB = n / d }
                        }
                    }
                    return
                }
                if line.hasPrefix("#") { return }
                let f = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard f.count >= 6, let pts = Double(f[2]), let dur = Double(f[3]) else { return }
                if f[0] == "0" {
                    videoFrames += 1
                    if f[5] == prev { repeats += 1 }
                    prev = f[5]
                    videoEnd = max(videoEnd, (pts + dur) * videoTB)
                } else {
                    audioEnd = max(audioEnd, (pts + dur) * audioTB)
                }
            }
        }
        record["video_frames"] = videoFrames
        record["video_seconds"] = videoEnd
        record["audio_seconds"] = audioEnd
        record["repeated_frames"] = repeats

        // frame count
        let written = Int(expect.framesWritten)
        let expected = expect.format == .h264 ? written * 2 : written
        let tolerance = expect.format == .h264 ? 2 : 0
        let framesOK = abs(videoFrames - expected) <= tolerance
        checks.append(FileCheck(name: "All frames present", status: framesOK ? .pass : .fail,
                                detail: "\(videoFrames) frames in the file, \(expected) expected"
                                    + (expect.format == .h264 ? " (two per captured frame after deinterlacing)." : ".")))

        // audio vs video
        let diff = (audioEnd - videoEnd) * 1000
        let avOK = abs(diff) <= 2 * expect.frameDuration * 1000
        checks.append(FileCheck(name: "Audio and video lengths match", status: avOK ? .pass : .warn,
                                detail: String(format: "Video %.3f s, audio %.3f s (%+.0f ms).", videoEnd, audioEnd, diff)))

        // field order
        let interlaced = expect.format != .h264
        let foOK = interlaced ? (fieldOrder == "tb" || fieldOrder == "tt") : fieldOrder == "progressive"
        checks.append(FileCheck(name: "Field order", status: foOK ? .pass : .warn,
                                detail: interlaced
                                    ? (foOK ? "Marked interlaced, top field first." : "Marked “\(fieldOrder)”; expected top field first.")
                                    : (foOK ? "Progressive, as deinterlaced." : "Marked “\(fieldOrder)”; expected progressive.")))

        // capture timing
        var timing = "\(expect.duplicated) repeated and \(expect.droppedSource) dropped to keep time with the tape"
        if expect.filled > 0 {
            timing += " (\(expect.filled) of the repeats are where no picture came from the deck at all, e.g. while it was stopped or rewinding)"
        }
        if expect.format != .h264 {
            timing += "; \(repeats) frames in the file are identical to the one before"
        }
        timing += "."
        if expect.framesNotWritten > 0 {
            checks.append(FileCheck(name: "Capture kept up", status: .fail,
                                    detail: "\(expect.framesNotWritten) frames could not be written because the encoder fell behind. They are marked not_written in the frame log."))
        }
        checks.append(FileCheck(name: "Capture timing", status: .info, detail: timing))

        // silences and peak
        var silences: [(Double, Double)] = []
        var start: Double?
        var maxVolume: Double?
        for l in lines {
            if let r = l.range(of: "silence_start: ") {
                start = Double(l[r.upperBound...].trimmingCharacters(in: .whitespaces))
            } else if let r = l.range(of: "silence_end: "), let s = start {
                let rest = l[r.upperBound...]
                let end = Double(rest.split(separator: " ").first ?? "") ?? s
                silences.append((s, end))
                start = nil
            } else if let r = l.range(of: "max_volume: ") {
                maxVolume = Double(l[r.upperBound...].replacingOccurrences(of: " dB", with: "")
                    .trimmingCharacters(in: .whitespaces))
            }
        }
        if let s = start { silences.append((s, audioEnd)) }
        record["silences_s"] = silences.map { [$0.0, $0.1] }
        if silences.isEmpty {
            checks.append(FileCheck(name: "Silent stretches", status: .pass, detail: "No silences of half a second or more."))
        } else {
            let total = silences.reduce(0) { $0 + ($1.1 - $1.0) }
            let first = silences.prefix(3).map { timecode($0.0) }.joined(separator: ", ")
            checks.append(FileCheck(name: "Silent stretches", status: .info,
                                    detail: String(format: "%d, %.1f s in all (first at %@). Normal for quiet scenes and gaps between recordings.",
                                                   silences.count, total, first)))
        }
        if let mv = maxVolume {
            record["audio_peak_dbfs"] = mv
            checks.append(FileCheck(name: "Audio level", status: mv >= -0.5 ? .warn : .pass,
                                    detail: mv >= -0.5 ? String(format: "Peaks at %.1f dBFS: some audio may be clipped.", mv)
                                        : String(format: "Peaks at %.1f dBFS, no clipping.", mv)))
        }

        shaDone.wait()
        if let h = sha {
            record["sha256"] = h
            checks.append(FileCheck(name: "SHA-256", status: .info, detail: h))
        }
        let worst: FileCheck.Status = checks.contains { $0.status == .fail } ? .fail
            : checks.contains { $0.status == .warn } ? .warn : .pass
        record["result"] = worst.rawValue
        record["checks"] = checks.map { ["name": $0.name, "status": $0.status.rawValue, "detail": $0.detail] }
        progress(1)
        return (checks, record)
    }

    private struct ToolResult { let status: Int32; let stdout: Data; let stderr: Data }

    private func runTool(path: String, args: [String],
                         onStdoutLine: ((String) -> Void)? = nil) -> ToolResult? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            // read stdout as it comes, for progress
            var partial = Data()
            while true {
                let d = out.fileHandleForReading.availableData
                if d.isEmpty { break }
                outData.append(d)
                if let cb = onStdoutLine {
                    partial.append(d)
                    while let nl = partial.firstIndex(of: 0x0a) {
                        cb(String(decoding: partial[partial.startIndex..<nl], as: UTF8.self))
                        partial.removeSubrange(partial.startIndex...nl)
                    }
                }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        lock.lock()
        if cancelled { lock.unlock(); return nil }
        do { try p.run() } catch { lock.unlock(); return nil }
        process = p
        lock.unlock()
        p.waitUntilExit()
        group.wait()
        lock.lock(); process = nil; lock.unlock()
        return ToolResult(status: p.terminationStatus, stdout: outData, stderr: errData)
    }

    private static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { h.closeFile() }
        var hasher = SHA256()
        while true {
            let chunk = autoreleasepool { h.readData(ofLength: 8 << 20) }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
