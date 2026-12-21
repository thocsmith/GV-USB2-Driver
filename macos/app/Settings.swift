// SPDX-License-Identifier: BSD-3-Clause
import Foundation

enum VideoInput: Int, CaseIterable, Identifiable {
    case composite = 0   // GVS_INPUT_COMPOSITE
    case svideo = 1      // GVS_INPUT_SVIDEO
    var id: Int { rawValue }
    var title: String { self == .composite ? "Composite" : "S-Video" }
}

enum VideoStandard: Int, CaseIterable, Identifiable {
    case ntsc = 0        // GVS_STD_NTSC
    case pal = 1         // GVS_STD_PAL
    var id: Int { rawValue }
    var title: String { self == .ntsc ? "NTSC" : "PAL" }
    var height: Int { self == .ntsc ? 480 : 576 }
    /// ffmpeg frame rate
    var rate: String { self == .ntsc ? "30000/1001" : "25" }
    var frameDuration: Double { self == .ntsc ? 1001.0 / 30000.0 : 1.0 / 25.0 }
    /// ITU-R BT.601 pixel aspect: 704 active samples span the 4:3 picture
    var sar: String { self == .ntsc ? "10/11" : "12/11" }
    /// width of the 704-sample active picture scaled to square pixels
    var squareWidth: Int { self == .ntsc ? 640 : 768 }
}

/// Display aspect of the full 720-sample line (both standards).
let fullLineAspect = 720.0 * 10.0 / 11.0 / 480.0

enum DeinterlaceMode: Int, CaseIterable, Identifiable {
    case weave = 0, blend = 1, bob = 2
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .weave: return "Off"
        case .blend: return "Blend"
        case .bob: return "Smooth"
        }
    }
    var help: String {
        switch self {
        case .weave: return "Shows the frames as recorded: moving edges comb."
        case .blend: return "Averages the two fields: no combing, softer motion."
        case .bob: return "Shows each field on its own at 60 (50) per second, like a TV."
        }
    }
}

enum RecordingFormat: String, CaseIterable, Identifiable {
    case ffv1, prores, h264
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ffv1: return "Lossless archive (FFV1 .mkv)"
        case .prores: return "ProRes 422 HQ (.mov)"
        case .h264: return "H.264, deinterlaced (.mp4)"
        }
    }
    var shortTitle: String {
        switch self {
        case .ffv1: return "FFV1"
        case .prores: return "ProRes"
        case .h264: return "H.264"
        }
    }
    /// Rough file growth, a little on the high side: FFV1 measured 22 GB/h
    /// on worn VHS (noisier tapes compress worse); ProRes 422 HQ at SD is
    /// about 63 Mbit/s; H.264 at CRF 18 about 5 Mbit/s.
    var bytesPerHour: Double {
        switch self {
        case .ffv1: return 25e9
        case .prores: return 30e9
        case .h264: return 3e9
        }
    }
    var fileExtension: String {
        switch self {
        case .ffv1: return "mkv"
        case .prores: return "mov"
        case .h264: return "mp4"
        }
    }
    var help: String {
        switch self {
        case .ffv1:
            return "Bit-exact copy of what the GV-USB2 delivers, interlaced, with PCM audio. Best for archiving; convert later as needed. Plays in VLC and IINA, not QuickTime."
        case .prores:
            return "Interlaced, 10-bit, PCM audio. Opens in QuickTime, Final Cut and Premiere. Large files."
        case .h264:
            return "Deinterlaced to 60 (50) fps, cropped to the active picture and scaled to square pixels, AAC audio. Small files that play anywhere; not for archiving."
        }
    }

    func ffmpegArguments(standard: VideoStandard, output: String) -> [String] {
        let h = standard.height
        var a = ["-hide_banner", "-nostdin", "-loglevel", "error", "-y",
                 // no probing: the formats are given, and probing the live
                 // audio pipe makes ffmpeg wait ~5 s before reading any video
                 "-analyzeduration", "0", "-probesize", "32",
                 "-f", "rawvideo", "-pix_fmt", "uyvy422", "-video_size", "720x\(h)",
                 "-framerate", standard.rate, "-i", "pipe:0",
                 "-analyzeduration", "0", "-probesize", "32",
                 "-f", "s16le", "-ar", "48000", "-ac", "2", "-i", "pipe:3",
                 "-map", "0:v:0", "-map", "1:a:0"]
        // setfield marks the frames interlaced, top field first: without it
        // ffmpeg 8 tags the stream progressive.
        switch self {
        case .ffv1:
            a += ["-vf", "setfield=tff,setsar=\(standard.sar)",
                  "-c:v", "ffv1", "-level", "3", "-g", "1", "-slices", "16", "-slicecrc", "1",
                  "-c:a", "pcm_s16le"]
        case .prores:
            a += ["-vf", "setfield=tff,setsar=\(standard.sar)",
                  "-c:v", "prores_ks", "-profile:v", "3", "-vendor", "apl0",
                  "-pix_fmt", "yuv422p10le", "-flags", "+ildct+ilme",
                  "-c:a", "pcm_s16le"]
        case .h264:
            a += ["-vf", "bwdif=mode=send_field:parity=tff,crop=704:\(h):8:0,scale=\(standard.squareWidth):\(h),setsar=1",
                  "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
                  "-c:a", "aac", "-b:a", "192k"]
        }
        a.append(output)
        return a
    }
}

enum StopAfter: Int, CaseIterable, Identifiable {
    case never = 0, m30 = 30, m60 = 60, m90 = 90, m120 = 120, m180 = 180, m240 = 240, m360 = 360, m480 = 480
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .never: return "Never"
        case .m30: return "30 minutes"
        case .m90: return "1 h 30 min"
        default: return "\(rawValue / 60) hours".replacingOccurrences(of: "1 hours", with: "1 hour")
        }
    }
}

/// Picture controls, in the order of GVS_PIC_*.
struct PictureControl: Identifiable {
    let index: Int
    let name: String
    let range: ClosedRange<Double>
    var id: Int { index }

    static let all: [PictureControl] = [
        PictureControl(index: 0, name: "Brightness", range: -128...127),
        PictureControl(index: 1, name: "Contrast", range: 0...255),
        PictureControl(index: 2, name: "Saturation", range: 0...255),
        PictureControl(index: 3, name: "Hue", range: -128...127),
        PictureControl(index: 4, name: "Sharpness", range: 0...15),
    ]
}

/// Stop the recording when the tape has shown no programme for this long.
enum AutoStop: Int, CaseIterable, Identifiable {
    case off = 0, s30 = 30, m1 = 60, m2 = 120, m5 = 300
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .s30: return "After 30 s of blank"
        case .m1: return "After 1 min of blank"
        case .m2: return "After 2 min of blank"
        case .m5: return "After 5 min of blank"
        }
    }
}
