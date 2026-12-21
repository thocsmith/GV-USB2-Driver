// SPDX-License-Identifier: BSD-3-Clause
import AVFoundation
import CoreMedia

/// Plays the engine's live audio on the default output device.
final class AudioMonitor {
    private let engine = AVAudioEngine()
    private let source: AVAudioSourceNode
    private var wanted = false

    init(gv: OpaquePointer) {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        source = AVAudioSourceNode(format: fmt) { _, _, frameCount, ablPointer -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(ablPointer)
            guard abl.count >= 2,
                  let l = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            gvs_monitor_read(gv, l, r, Int(frameCount))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: fmt)
        // headphones plugged in, output device changed: the engine stops itself
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                               object: engine, queue: .main) { [weak self] _ in
            guard let self = self, self.wanted else { return }
            self.engine.stop()
            try? self.engine.start()
        }
    }

    var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = newValue }
    }

    func start() {
        wanted = true
        guard !engine.isRunning else { return }
        engine.prepare()
        do { try engine.start() } catch { NSLog("GV Capture: audio output: \(error)") }
    }

    func stop() {
        wanted = false
        engine.stop()
    }
}

/// On macOS 26 the system's USB audio driver owns the GV-USB2's audio
/// interface and publishes it as an input device. This captures that input
/// and hands the samples, with their capture time, to the engine.
final class SystemAudioCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let gv: OpaquePointer
    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "GVCapture.system-audio", qos: .userInteractive)
    private(set) var deviceName: String?
    private let statsLock = NSLock()
    private var buffersReceived = 0
    private var buffersRejected = 0
    private var rejectedFormat = ""

    /// (buffers accepted, buffers in a format we cannot use, that format)
    var counters: (Int, Int, String) {
        statsLock.lock(); defer { statsLock.unlock() }
        return (buffersReceived, buffersRejected, rejectedFormat)
    }

    init(gv: OpaquePointer) {
        self.gv = gv
    }

    var isRunning: Bool { session != nil }

    static func findDevice() -> AVCaptureDevice? {
        AVCaptureDevice.devices(for: .audio).first {
            $0.localizedName.localizedCaseInsensitiveContains("GV-USB2")
        }
    }

    /// Calls back on the main queue with nil on success, else a reason.
    func start(completion: @escaping (String?) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(startSession())
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    completion(granted ? self.startSession()
                               : "No access to the GV-USB2's audio. Allow GV Capture under System Settings › Privacy & Security › Microphone.")
                }
            }
        default:
            completion("No access to the GV-USB2's audio. Allow GV Capture under System Settings › Privacy & Security › Microphone, then reopen the app.")
        }
    }

    private func startSession() -> String? {
        if session != nil { return nil }
        // The device appears a moment after streaming starts on some systems.
        guard let device = Self.findDevice() else {
            return "The GV-USB2 audio input was not found."
        }
        let s = AVCaptureSession()
        s.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard s.canAddInput(input) else { return "Cannot use the GV-USB2 audio input." }
            s.addInput(input)
        } catch {
            return "Cannot open the GV-USB2 audio input: \(error.localizedDescription)"
        }
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddOutput(out) else { return "Cannot read the GV-USB2 audio input." }
        s.addOutput(out)
        s.commitConfiguration()
        session = s
        deviceName = device.localizedName
        queue.async { s.startRunning() }
        return nil
    }

    func stop() {
        guard let s = session else { return }
        session = nil
        queue.async { s.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { return }
        guard asbd.mSampleRate == 48000, asbd.mChannelsPerFrame == 2, asbd.mBitsPerChannel == 16,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat == 0,
              asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else {
            statsLock.lock()
            buffersRejected += 1
            rejectedFormat = "\(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch, \(asbd.mBitsPerChannel) bit, flags \(asbd.mFormatFlags)"
            statsLock.unlock()
            return
        }
        statsLock.lock()
        buffersReceived += 1
        let first = buffersReceived == 1
        statsLock.unlock()
        // the system has now selected the audio interface: make sure the
        // ADC is still powered up
        if first { gvs_audio_reenable(gv) }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }

        // capture time of the first sample, as mach_absolute_time
        var pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let clock = session?.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        let host = CMClockConvertHostTimeToSystemUnits(pts)

        var abl = AudioBufferList()
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: &abl,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block)
        guard st == noErr, let data = abl.mBuffers.mData else { return }
        gvs_audio_feed(gv, data.assumingMemoryBound(to: Int16.self), frames, host)
    }
}
