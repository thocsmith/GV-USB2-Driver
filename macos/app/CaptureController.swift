// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Combine

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Owns the capture engine and everything around it. Used from the main
/// thread only; engine start/stop and recording start/stop run on a serial
/// background queue because they block.
final class CaptureController: ObservableObject {
    enum DeviceState: Equatable {
        case searching, starting, running
        case failed(String)
    }

    enum RecState: Equatable { case idle, recording, finishing }

    enum StopReason {
        case user, timeLimit, endOfTape, diskFull, deviceLost, error(String), quit

        var record: String {
            switch self {
            case .user: return "stopped by user"
            case .timeLimit: return "time limit"
            case .endOfTape: return "end of tape detected"
            case .diskFull: return "disk nearly full"
            case .deviceLost: return "device disconnected"
            case .error(let m): return "error: " + m
            case .quit: return "app quit"
            }
        }
    }

    let gv: OpaquePointer
    private let engineQueue = DispatchQueue(label: "GVCapture.engine", qos: .userInitiated)
    private let defaults = UserDefaults.standard
    private let monitor: AudioMonitor
    private let systemAudio: SystemAudioCapture
    let ffmpegPath = FFmpegProcess.locate()
    private var ffmpegVersion = ""

    // ---- device ----
    @Published private(set) var deviceState: DeviceState = .searching
    @Published private(set) var signal: Int32 = -1
    @Published private(set) var audioSource: Int32 = 0
    @Published private(set) var audioProblem: String?
    /// system input only: whether sound data is arriving
    @Published private(set) var audioFlowing = false
    private var lastAudioCount = 0
    private var lastAudioCheck = Date.distantPast
    @Published private(set) var levelLeft: Float = 0
    @Published private(set) var levelRight: Float = 0
    @Published private(set) var pictureKind: PictureKind = .unknown
    private var audioRMS: Float = 0
    private var lastFrames: UInt64 = 0
    private var lastFrameTime = CACurrentMediaTime()

    // ---- settings ----
    @Published var input: VideoInput {
        didSet { defaults.set(input.rawValue, forKey: "input"); restart() }
    }
    @Published var standard: VideoStandard {
        didSet { defaults.set(standard.rawValue, forKey: "standard"); restart() }
    }
    @Published var hdelay: Int {
        didSet {
            defaults.set(hdelay, forKey: "hdelay")
            gvs_set_hdelay(gv, Int32(hdelay))
        }
    }
    @Published var deinterlace: DeinterlaceMode {
        didSet { defaults.set(deinterlace.rawValue, forKey: "deinterlace") }
    }
    @Published var format: RecordingFormat {
        didSet { defaults.set(format.rawValue, forKey: "format") }
    }
    @Published var folder: URL {
        didSet { defaults.set(folder.path, forKey: "folder"); updateFreeSpace() }
    }
    @Published var stopAfter: StopAfter {
        didSet { defaults.set(stopAfter.rawValue, forKey: "stopAfter") }
    }
    @Published var autoStop: AutoStop {
        didSet { defaults.set(autoStop.rawValue, forKey: "autoStop") }
    }
    @Published var checkAfterRecording: Bool {
        didSet { defaults.set(checkAfterRecording, forKey: "checkAfterRecording") }
    }
    @Published var saveMetadata: Bool {
        didSet { defaults.set(saveMetadata, forKey: "saveMetadata") }
    }
    @Published var tapeLabel: String {
        didSet { defaults.set(tapeLabel, forKey: "tapeLabel") }
    }
    @Published var tapeNotes: String {
        didSet { defaults.set(tapeNotes, forKey: "tapeNotes") }
    }
    @Published var deckName: String {
        didSet { defaults.set(deckName, forKey: "deckName") }
    }
    @Published var volume: Double {
        didSet { defaults.set(volume, forKey: "volume"); applyVolume() }
    }
    @Published var muted: Bool {
        didSet { defaults.set(muted, forKey: "muted"); applyVolume() }
    }
    /// Picture controls in GVS_PIC_* order. Not persisted: every session
    /// starts from the decoder's defaults, which is what an archive wants.
    @Published private(set) var picture: [Int] = [0, 92, 128, 0, 1]
    @Published private(set) var pictureDefaults: [Int]?

    // ---- recording ----
    @Published private(set) var recState: RecState = .idle {
        didSet { updateAwake() }
    }
    @Published private(set) var recElapsed: Double = 0
    @Published private(set) var recBytes: Int64 = 0
    @Published private(set) var recDuplicated: UInt64 = 0
    @Published private(set) var recDropped: UInt64 = 0
    @Published private(set) var recURL: URL?
    @Published private(set) var lastRecording: URL?
    @Published private(set) var lastStopReason: String?
    @Published private(set) var freeSpace: Int64?
    /// Space that can be written right now (excludes purgeable space, which
    /// macOS may not free in time for a recording); recordings stop below
    /// `diskReserve`.
    private var writableSpace: Int64?
    static let diskReserve: Int64 = 2_000_000_000
    private var awakeActivity: NSObjectProtocol?
    /// seconds the picture has been blank, while an auto-stop is counting
    @Published private(set) var blankFor: Double = 0
    @Published private(set) var autoStopArmed = false
    /// recording requested but no frame has arrived to start it on
    @Published private(set) var waitingForVideo = false
    @Published var alert: AlertInfo?

    // ---- file check ----
    @Published private(set) var checkProgress: Double? {
        didSet { updateAwake() }
    }
    @Published private(set) var checks: [FileCheck] = []
    @Published private(set) var checkedFile: URL?

    private var timer: Timer?
    private var lastTick = CACurrentMediaTime()
    private var startInFlight = false
    private var restartPending = false
    private var lastAttempt = Date.distantPast
    private var lastAudioAttempt = Date.distantPast
    private var lastSlowUpdate = Date.distantPast
    private var ffmpeg: FFmpegProcess?
    private var session: RecordingSession?
    private var verifier: FileVerifier?
    private var detector = TapeEndDetector()
    private var recBase = gvs_stats()
    private var afterFinish: [() -> Void] = []
    private var shuttingDown = false
    private var logBuffer = [gvs_frame_log](repeating: gvs_frame_log(), count: 512)

    init() {
        Darwin.signal(SIGPIPE, SIG_IGN)
        guard let e = gvs_create() else { fatalError("out of memory") }
        gv = e
        monitor = AudioMonitor(gv: e)
        systemAudio = SystemAudioCapture(gv: e)

        let d = UserDefaults.standard
        input = VideoInput(rawValue: d.integer(forKey: "input")) ?? .composite
        standard = VideoStandard(rawValue: d.integer(forKey: "standard")) ?? .ntsc
        let hd = d.integer(forKey: "hdelay")
        hdelay = (1...Int(GVS_HDELAY_MAX)).contains(hd) ? hd : Int(GVS_HDELAY_DEFAULT)
        deinterlace = DeinterlaceMode(rawValue: d.object(forKey: "deinterlace") as? Int ?? 2) ?? .bob
        format = RecordingFormat(rawValue: d.string(forKey: "format") ?? "") ?? .ffv1
        if let p = d.string(forKey: "folder") {
            folder = URL(fileURLWithPath: p, isDirectory: true)
        } else {
            let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
            folder = movies.appendingPathComponent("GV Capture", isDirectory: true)
        }
        stopAfter = StopAfter(rawValue: d.integer(forKey: "stopAfter")) ?? .never
        autoStop = AutoStop(rawValue: d.object(forKey: "autoStop") as? Int ?? AutoStop.m2.rawValue) ?? .m2
        checkAfterRecording = d.object(forKey: "checkAfterRecording") as? Bool ?? true
        saveMetadata = d.object(forKey: "saveMetadata") as? Bool ?? true
        tapeLabel = d.string(forKey: "tapeLabel") ?? ""
        tapeNotes = d.string(forKey: "tapeNotes") ?? ""
        deckName = d.string(forKey: "deckName") ?? ""
        volume = d.object(forKey: "volume") as? Double ?? 0.8
        muted = d.bool(forKey: "muted")

        applyVolume()
        updateFreeSpace()
        if let path = ffmpegPath {
            DispatchQueue.global(qos: .utility).async {
                let v = Self.toolVersion(path)
                DispatchQueue.main.async { self.ffmpegVersion = v }
            }
        }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        attemptStart()
    }

    // MARK: - device

    var canRecord: Bool {
        deviceState == .running && recState == .idle && ffmpegPath != nil
    }

    private func restart() {
        guard recState == .idle, !shuttingDown else { return }
        if startInFlight {
            restartPending = true
        } else {
            attemptStart()
        }
    }

    private func attemptStart() {
        guard !startInFlight, recState == .idle, !shuttingDown else { return }
        startInFlight = true
        lastAttempt = Date()
        if deviceState == .running { deviceState = .starting }
        systemAudio.stop()
        var cfg = gvs_config(input: Int32(input.rawValue), std: Int32(standard.rawValue),
                             hdelay: Int32(hdelay))
        let gv = self.gv
        engineQueue.async {
            var err = [CChar](repeating: 0, count: 512)
            let rc = gvs_start(gv, &cfg, &err, err.count)
            var pic = [Int32](repeating: 0, count: Int(GVS_PIC_COUNT))
            let havePic = rc == GVS_OK && gvs_get_picture(gv, &pic) == 0
            let message = String(cString: err)
            DispatchQueue.main.async {
                self.startFinished(rc: rc, message: message, picture: havePic ? pic.map { Int($0) } : nil)
            }
        }
    }

    private func startFinished(rc: Int32, message: String, picture pic: [Int]?) {
        startInFlight = false
        if shuttingDown { return }
        if restartPending {
            restartPending = false
            attemptStart()
            return
        }
        switch rc {
        case GVS_OK:
            deviceState = .running
            if let pic = pic {
                if pictureDefaults == nil {
                    pictureDefaults = pic
                    picture = pic
                } else {
                    // after a restart the decoder is back at its defaults:
                    // put the user's values back
                    for k in 0..<pic.count where picture[k] != pic[k] {
                        gvs_set_picture(gv, Int32(k), Int32(picture[k]))
                    }
                }
            }
            var s = gvs_stats()
            gvs_get_stats(gv, &s)
            audioSource = s.audio_source
            audioProblem = nil
            monitor.start()
            if s.audio_source == GVS_AUDIO_SYSTEM { startSystemAudio() }
        case GVS_ERR_NODEV:
            deviceState = .searching
        default:
            deviceState = .failed(message)
        }
    }

    private func startSystemAudio() {
        lastAudioAttempt = Date()
        systemAudio.start { [weak self] problem in
            self?.audioProblem = problem
        }
    }

    private func deviceLost() {
        if recState == .recording { stopRecording(.deviceLost) }
        deviceState = .searching
        signal = -1
        pictureKind = .unknown
        systemAudio.stop()
        let gv = self.gv
        engineQueue.async { gvs_stop(gv) }
        lastAttempt = Date()
    }

    // MARK: - periodic update

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(1, now - lastTick)
        lastTick = now

        var s = gvs_stats()
        gvs_get_stats(gv, &s)

        var l: Float = 0, r: Float = 0
        gvs_audio_levels(gv, &l, &r)
        levelLeft = max(l, levelLeft * 0.8)
        levelRight = max(r, levelRight * 0.8)
        // smooth the RMS over about a second for the picture judgement
        audioRMS = 0.9 * audioRMS + 0.1 * gvs_audio_rms(gv)

        switch deviceState {
        case .running:
            if s.running == 0 {
                deviceLost()
                return
            }
            if signal != s.signal { signal = s.signal }
            // the decoder can stop delivering frames altogether (deck
            // stopped or rewinding): that counts as no signal
            if s.frames != lastFrames {
                lastFrames = s.frames
                lastFrameTime = now
            }
            var m = gvs_frame_metrics()
            if now - lastFrameTime > 0.5 {
                if pictureKind != .noSignal { pictureKind = .noSignal }
            } else if gvs_get_frame_metrics(gv, &m) == 0 {
                let db: Float = audioRMS > 0 ? 20 * log10(audioRMS) : -120
                let k = PictureKind.classify(m, audioDB: db)
                if k != pictureKind { pictureKind = k }
            }
            if s.audio_source == GVS_AUDIO_SYSTEM, !systemAudio.isRunning,
               Date().timeIntervalSince(lastAudioAttempt) > 3 {
                startSystemAudio()
            }
            if s.audio_source == GVS_AUDIO_SYSTEM, Date().timeIntervalSince(lastAudioCheck) >= 2 {
                lastAudioCheck = Date()
                let (ok, bad, fmt) = systemAudio.counters
                let flowing = ok > lastAudioCount
                lastAudioCount = ok
                if flowing != audioFlowing {
                    audioFlowing = flowing
                    NSLog("GV Capture: system audio %@, %d buffers, %d in an unusable format %@",
                          flowing ? "flowing" : "stopped", ok, bad, fmt)
                }
            }
        case .searching, .failed:
            let wait: TimeInterval = deviceState == .searching ? 2 : 5
            if !startInFlight && recState == .idle && Date().timeIntervalSince(lastAttempt) > wait {
                attemptStart()
            }
        case .starting:
            break
        }

        drainFrameLog()

        if recState == .recording {
            recElapsed = Double(s.rec_frames + s.rec_stalled) * standard.frameDuration
            recDuplicated = s.duplicated &- recBase.duplicated
            recDropped = (s.dropped_rate &- recBase.dropped_rate) + s.rec_stalled

            waitingForVideo = s.recording == 1
            if s.recording == 2 {
                detector.update(kind: pictureKind, dt: dt, elapsed: recElapsed)
            }
            autoStopArmed = autoStop != .off && detector.armed
            blankFor = autoStopArmed ? detector.blankFor : 0

            if s.rec_error != 0 || (ffmpeg?.hasExited ?? false) {
                stopRecording(.error("ffmpeg stopped unexpectedly."))
            } else if stopAfter != .never && recElapsed >= Double(stopAfter.rawValue * 60) {
                stopRecording(.timeLimit)
            } else if let w = writableSpace, w < Self.diskReserve {
                NSSound(named: "Basso")?.play()
                stopRecording(.diskFull)
            } else if autoStopArmed && detector.blankFor >= Double(autoStop.rawValue) {
                NSSound(named: "Glass")?.play()
                stopRecording(.endOfTape)
            }
        }

        if Date().timeIntervalSince(lastSlowUpdate) >= 1 {
            lastSlowUpdate = Date()
            if recState != .idle, let url = recURL {
                recBytes = fileSize(url)
            }
            updateFreeSpace()
        }
    }

    /// The engine keeps a few minutes of frame log; empty it into the CSV.
    private func drainFrameLog() {
        while true {
            let n = logBuffer.withUnsafeMutableBufferPointer {
                gvs_frame_log_read(gv, $0.baseAddress, $0.count)
            }
            if n == 0 { break }
            logBuffer.withUnsafeBufferPointer {
                session?.append(UnsafeBufferPointer(rebasing: $0[0..<n]))
            }
            if n < logBuffer.count { break }
        }
    }

    // MARK: - picture

    func setPicture(_ index: Int, _ value: Int) {
        guard picture.indices.contains(index), picture[index] != value else { return }
        picture[index] = value
        gvs_set_picture(gv, Int32(index), Int32(value))
    }

    func resetPicture() {
        guard let d = pictureDefaults else { return }
        for k in d.indices { setPicture(k, d[k]) }
        hdelay = Int(GVS_HDELAY_DEFAULT)
    }

    private func applyVolume() {
        monitor.volume = muted ? 0 : Float(volume)
    }

    // MARK: - recording

    func toggleRecording() {
        switch recState {
        case .idle: startRecording()
        case .recording: stopRecording(.user)
        case .finishing: break
        }
    }

    private func recordingName() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let date = df.string(from: Date())
        let label = tapeLabel
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "GV Capture \(date)" : "\(label) \(date)"
    }

    func startRecording() {
        guard deviceState == .running, recState == .idle else { return }
        guard let path = ffmpegPath else {
            alert = AlertInfo(title: "ffmpeg is needed to record",
                              message: "Install it with Homebrew:\n\nbrew install ffmpeg\n\nthen reopen GV Capture.")
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            alert = AlertInfo(title: "Cannot use the recordings folder", message: error.localizedDescription)
            return
        }
        guard confirmDiskSpace() else { return }
        let url = folder.appendingPathComponent("\(recordingName()).\(format.fileExtension)")
        let args = format.ffmpegArguments(standard: standard, output: url.path)

        let proc: FFmpegProcess
        do {
            proc = try FFmpegProcess(path: path, arguments: args)
        } catch {
            alert = AlertInfo(title: "Could not start recording", message: error.localizedDescription)
            return
        }
        drainFrameLog()     // anything left from before belongs to no one
        gvs_get_stats(gv, &recBase)
        let sess = RecordingSession(video: url, saveMetadata: saveMetadata,
                                    frameDuration: standard.frameDuration)
        sess.info = captureInfo(ffmpegPath: path, arguments: args)
        sess.result = ["started": iso(sess.started), "state": "recording"]
        sess.writeJSON()
        session = sess
        ffmpeg = proc
        recURL = url
        recElapsed = 0
        recBytes = 0
        recDuplicated = 0
        recDropped = 0
        lastStopReason = nil
        detector.reset()
        blankFor = 0
        recState = .recording

        let gv = self.gv
        engineQueue.async {
            let rc = gvs_record_start(gv, proc.videoFD, proc.audioFD)
            guard rc != 0 else { return }
            // never started: ffmpeg sees EOF on both inputs and exits
            close(proc.videoFD)
            close(proc.audioFD)
            _ = proc.waitForExit()
            DispatchQueue.main.async {
                guard self.ffmpeg === proc else { return }
                self.ffmpeg = nil
                self.session?.closeCSV()
                self.session = nil
                self.recState = .idle
                for f in [url, sess.json, sess.csv] { try? FileManager.default.removeItem(at: f) }
                self.alert = AlertInfo(title: "Could not start recording",
                                       message: "The capture is not running.")
                self.runAfterFinish()
            }
        }
    }

    /// Ends the recording and lets ffmpeg finish the file.
    func stopRecording(_ reason: StopReason) {
        guard recState == .recording, let proc = ffmpeg else { return }
        recState = .finishing
        let url = recURL
        let gv = self.gv
        let sess = session
        let programmeEnd: Double? = {
            if case .endOfTape = reason { return detector.blankStartedAt }
            return nil
        }()

        // If ffmpeg stops reading, the writers block: make it finish, then
        // make it go.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { proc.signal(SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { proc.signal(SIGKILL) }

        engineQueue.async {
            gvs_record_stop(gv)
            let code = proc.waitForExit()
            var s = gvs_stats()
            gvs_get_stats(gv, &s)
            DispatchQueue.main.async {
                self.drainFrameLog()
                self.session = nil
                self.ffmpeg = nil
                self.recState = .idle
                self.blankFor = 0
                self.waitingForVideo = false
                if let url = url { self.recBytes = self.fileSize(url) }
                let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                if exists { self.lastRecording = url }

                var failure: String?
                switch reason {
                case .error(let m): failure = m
                case .deviceLost:
                    failure = "The GV-USB2 stopped responding (unplugged?). Everything recorded up to that point was saved."
                default:
                    if code != 0 { failure = "ffmpeg reported a problem (exit code \(code))." }
                }
                self.lastStopReason = {
                    switch reason {
                    case .endOfTape: return "Stopped at the end of the tape"
                    case .timeLimit: return "Stopped at the time limit"
                    case .diskFull: return "Stopped because the disk was nearly full"
                    default: return failure == nil ? nil : "Stopped because of an error"
                    }
                }()

                if let sess = sess {
                    sess.closeCSV()
                    var r: [String: Any] = [
                        "started": self.iso(sess.started),
                        "ended": self.iso(Date()),
                        "stop_reason": failure.map { "error: " + $0 } ?? reason.record,
                        "ffmpeg_exit_code": Int(code),
                        "duration_s": Double(s.rec_frames + s.rec_stalled) * sess.frameDuration,
                        "frames_written": s.rec_frames,
                        "frames_not_written": s.rec_stalled,
                        "frames_repeated": s.duplicated &- self.recBase.duplicated,
                        "frames_repeated_no_video": s.filled &- self.recBase.filled,
                        "source_frames_dropped": s.dropped_rate &- self.recBase.dropped_rate,
                        "short_fields": s.short_fields &- self.recBase.short_fields,
                        "lost_fields": s.lost_fields &- self.recBase.lost_fields,
                        "usb_sequence_errors": s.seq_errors &- self.recBase.seq_errors,
                        "usb_iso_errors": s.iso_errors &- self.recBase.iso_errors,
                        "audio_samples": s.rec_audio_samples,
                        "audio_overrun_bytes": s.rec_audio_overruns,
                        "frame_log_lines_lost": s.frame_log_overflow,
                    ]
                    if let pe = programmeEnd {
                        r["programme_end_s"] = pe
                        r["programme_end_note"] = "The picture went blank here; the rest is the wait before stopping."
                    }
                    if !self.ffmpegErrorText(proc).isEmpty { r["ffmpeg_errors"] = self.ffmpegErrorText(proc) }
                    sess.result = r
                    sess.writeJSON()

                    if exists, self.checkAfterRecording, !self.shuttingDown, let path = self.ffmpegPath {
                        self.startCheck(session: sess, ffmpeg: path, stats: s)
                    }
                }

                if let f = failure, !self.shuttingDown {
                    var text = f
                    let detail = proc.errorOutput
                    if !detail.isEmpty { text += "\n\nffmpeg said:\n" + detail }
                    self.alert = AlertInfo(title: "Recording stopped", message: text)
                }
                self.runAfterFinish()
            }
        }
    }

    private func ffmpegErrorText(_ p: FFmpegProcess) -> String { p.errorOutput }

    private func runAfterFinish() {
        let work = afterFinish
        afterFinish = []
        work.forEach { $0() }
    }

    // MARK: - checking the file

    private func startCheck(session sess: RecordingSession, ffmpeg path: String, stats s: gvs_stats) {
        verifier?.cancel()
        let v = FileVerifier(url: sess.video, ffmpeg: path, expect: .init(
            format: RecordingFormat(rawValue: sess.video.pathExtension == "mov" ? "prores"
                                    : sess.video.pathExtension == "mp4" ? "h264" : "ffv1") ?? .ffv1,
            frameDuration: sess.frameDuration,
            framesWritten: s.rec_frames,
            framesNotWritten: s.rec_stalled,
            duplicated: s.duplicated &- recBase.duplicated,
            filled: s.filled &- recBase.filled,
            droppedSource: s.dropped_rate &- recBase.dropped_rate))
        verifier = v
        checkedFile = sess.video
        checks = []
        checkProgress = 0
        v.run(progress: { p in
            DispatchQueue.main.async { if self.verifier === v { self.checkProgress = p } }
        }, completion: { results, record in
            guard self.verifier === v else { return }
            self.verifier = nil
            self.checkProgress = nil
            self.checks = results
            sess.verification = record
            sess.writeJSON()
        })
    }

    func cancelCheck() {
        verifier?.cancel()
    }

    // MARK: - capture information for the sidecar

    private func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f.string(from: d)
    }

    private func captureInfo(ffmpegPath: String, arguments: [String]) -> [String: Any] {
        let bundle = Bundle.main.infoDictionary ?? [:]
        var regs: [String: String] = [:]
        var raw = [UInt8](repeating: 0, count: Int(GVS_DECODER_REGS))
        if gvs_get_decoder_regs(gv, &raw) == 0 {
            for row in stride(from: 0, to: raw.count, by: 16) {
                regs[String(format: "%02x", row)] = raw[row..<min(row + 16, raw.count)]
                    .map { String(format: "%02x", $0) }.joined(separator: " ")
            }
        }
        var s = gvs_stats()
        gvs_get_stats(gv, &s)
        let names = PictureControl.all.map { $0.name.lowercased() }
        var pic: [String: Int] = [:], picDefault: [String: Int] = [:]
        for (k, n) in names.enumerated() {
            pic[n] = picture[k]
            if let d = pictureDefaults { picDefault[n] = d[k] }
        }
        return [
            "tape": ["label": tapeLabel, "notes": tapeNotes, "deck": deckName],
            "software": [
                "app": "GV Capture \(bundle["CFBundleShortVersionString"] as? String ?? "?")",
                "source_revision": bundle["GVSourceRevision"] as? String ?? "unknown",
                "macos": ProcessInfo.processInfo.operatingSystemVersionString,
                "machine": Self.sysctlString("hw.model"),
                "ffmpeg": ffmpegVersion,
                "ffmpeg_path": ffmpegPath,
                "ffmpeg_arguments": arguments,
            ],
            "device": [
                "name": "I-O DATA GV-USB2",
                "usb_id": "04bb:0532",
                "bridge": "Syntek STK1150",
                "decoder": "Techwell TW9910",
                "decoder_registers_at_start": regs,
                "decoder_status_at_start": s.decoder_status >= 0 ? String(format: "%02x", s.decoder_status) : "unknown",
            ],
            "video": [
                "input": input == .svideo ? "S-Video" : "composite",
                "standard": standard.title,
                "width": 720,
                "height": standard.height,
                "frame_rate": standard.rate,
                "pixel_format": "UYVY 4:2:2, 8-bit, as delivered by the decoder",
                "levels": "BT.601 studio range",
                "scan": "interlaced, top field first (even lines of each frame)",
                "pixel_aspect_ratio": standard.sar.replacingOccurrences(of: "/", with: ":"),
                "active_width": 704,
                "horizontal_delay": hdelay,
                "picture_controls": pic,
                "picture_controls_default": picDefault,
                "notes": "The bottom few lines carry VHS head-switching noise. Frames are kept on the USB clock: a frame is repeated when the tape runs slow or data is lost and dropped when it runs fast; each is marked in the frame log.",
            ],
            "audio": [
                "source": audioSource == GVS_AUDIO_SYSTEM ? "macOS input \"I-O DATA GV-USB2\" (usbaudiod)" : "GV-USB2 isochronous endpoint 0x84 (libusb)",
                "sample_rate": 48000, "channels": 2, "format": "PCM s16le",
                "alignment": audioSource == GVS_AUDIO_SYSTEM
                    ? "placed by capture timestamp; gaps filled with silence, overlaps trimmed"
                    : "sample count from the first recorded frame",
            ],
            "frame_log_columns": [
                "slot": "position on the recording's timeline, in frames",
                "file_frame": "frame number in the video file (-1: not written)",
                "file_time_s": "time of that frame in the file",
                "usb_ms": "when the frame started, on the USB clock since the recording began",
                "audio_samples": "audio sample frames recorded when this frame was queued",
                "duplicate": "1: a repeat of the previous picture inserted to keep time; not a new picture",
                "short_field": "1: a field had missing or extra lines",
                "lost_field": "1: a field never arrived; its lines are left over from the previous frame",
                "not_written": "1: the encoder fell behind and this frame is missing from the file",
                "drop_before": "1: a source frame was dropped just before this one (tape ran fast)",
                "no_video": "1: no frame came from the decoder in time (signal lost, deck stopped or rewinding); the last picture is repeated so the video keeps time with the audio",
                "decoder_status": "TW9910 register 0x01 (hex), read every 100 ms",
                "no_signal/h_lock/v_lock/colour_lock/mono": "bits 7, 6, 3, 5 and 1 of decoder_status",
                "luma_mean/luma_sd": "brightness and its spread across the top field (0..255)",
                "vnoise": "difference between neighbouring lines / luma_sd: about 1 for snow, under 0.6 for pictures",
                "saturation": "mean |U-128| + |V-128|: 0 for black and white",
                "picture": "programme, snow, blank_screen, no_signal, or no_video for repeated frames standing in for missing video",
            ],
        ]
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buf)
    }

    private static func toolVersion(_ path: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-hide_banner", "-version"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "unknown" }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? "unknown"
    }

    // MARK: - files

    func revealLastRecording() {
        if let url = lastRecording {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        panel.message = "Choose where GV Capture saves recordings"
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func updateFreeSpace() {
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe.path) && probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                    .volumeAvailableCapacityKey])
        freeSpace = v?.volumeAvailableCapacityForImportantUsage
        let plain = v?.volumeAvailableCapacity.map { Int64($0) }
        switch (freeSpace, plain) {
        case let (a?, b?): writableSpace = min(a, b)
        case let (a, b): writableSpace = a ?? b
        }
    }

    /// Minutes of recording, in the current format, that fit before the
    /// recording would stop for lack of space.
    var recordingMinutesLeft: Int? {
        guard let w = writableSpace else { return nil }
        return Int(max(0, Double(w - Self.diskReserve)) / format.bytesPerHour * 60)
    }

    /// Before recording: warn if the tape may not fit. True to go ahead.
    private func confirmDiskSpace() -> Bool {
        updateFreeSpace()
        guard let minutes = recordingMinutesLeft else { return true }
        let wanted = max(120, stopAfter == .never ? 0 : stopAfter.rawValue)
        if minutes >= wanted { return true }
        let a = NSAlert()
        a.alertStyle = .warning
        if minutes < 1 {
            a.messageText = "The recordings disk is full"
            a.informativeText = "There is no room to record. Free some space or choose another folder, for example on an external drive."
            a.addButton(withTitle: "OK")
            a.runModal()
            return false
        }
        a.messageText = "Room for only about \(minutes) minutes"
        a.informativeText = "The recordings disk has room for about \(minutes) minutes of \(format.shortTitle). A 2-hour tape needs about \(Int(format.bytesPerHour * 2 / 1e9)) GB. If the disk fills, the recording stops and the file is kept.\n\nTo record whole tapes, choose a folder on an external drive."
        a.addButton(withTitle: "Record Anyway")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Keeps the Mac from going to sleep while recording or checking a file.
    /// (Closing a MacBook's lid still sleeps it, unless it is on power with
    /// an external display.)
    private func updateAwake() {
        let busy = recState != .idle || checkProgress != nil
        if busy && awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Recording a tape")
        } else if !busy, let a = awakeActivity {
            ProcessInfo.processInfo.endActivity(a)
            awakeActivity = nil
        }
    }

    // MARK: - quitting

    /// Finishes any recording, stops the stream and releases the device.
    func shutdown(_ done: @escaping () -> Void) {
        shuttingDown = true
        verifier?.cancel()
        let finish = { [self] in
            timer?.invalidate()
            systemAudio.stop()
            monitor.stop()
            let gv = self.gv
            engineQueue.async {
                gvs_stop(gv)
                DispatchQueue.main.async(execute: done)
            }
        }
        switch recState {
        case .idle:
            finish()
        case .recording:
            afterFinish.append(finish)
            stopRecording(.quit)
        case .finishing:
            afterFinish.append(finish)
        }
    }
}
