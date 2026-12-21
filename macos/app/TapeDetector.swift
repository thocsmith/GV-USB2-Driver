// SPDX-License-Identifier: BSD-3-Clause
import Foundation

/// What the picture currently looks like, judged from the engine's per-frame
/// measurements. Thresholds come from frames captured on a JVC HR-S7600U:
/// snow measured vnoise 0.99, a worn but real picture 0.14 to 0.51, and a
/// flat (no signal) screen a luma spread of 0.6 against 21 or more for
/// real pictures.
enum PictureKind: String {
    case unknown
    case programme
    case snow
    case blank = "blank_screen"
    case noSignal = "no_signal"

    var title: String {
        switch self {
        case .unknown: return "…"
        case .programme: return "Picture"
        case .snow: return "Snow (unrecorded tape)"
        case .blank: return "Blank screen"
        case .noSignal: return "No signal"
        }
    }

    var isBlank: Bool { self == .snow || self == .blank || self == .noSignal }

    /// audioDB: RMS level of the sound in dBFS, or nil to judge the picture
    /// alone. A flat screen with clear sound is treated as programme (a
    /// fade to black over dialogue, a title card).
    static func classify(_ m: gvs_frame_metrics, audioDB: Float?) -> PictureKind {
        if m.status >= 0 && (m.status & 0x80) != 0 { return .noSignal }
        if m.vnoise > 0.75 && m.luma_sd > 10 { return .snow }
        if m.luma_sd < 8 {
            if let a = audioDB, a > -35 { return .programme }
            return .blank
        }
        return .programme
    }
}

/// Decides when a tape has ended: the picture has gone blank (snow, a
/// blank screen or no signal) for a while, after the programme has been
/// seen. Blank stretches before the programme starts (leader, pressing
/// Record before Play) do not count.
struct TapeEndDetector {
    /// seconds of programme needed before an end can be detected
    static let programmeNeeded: Double = 10
    /// seconds of continuous programme that cancel a blank stretch (a few
    /// good frames inside snow do not)
    static let programmeToReset: Double = 2

    private(set) var programmeSeen: Double = 0
    private(set) var blankFor: Double = 0
    /// recording time at which the current blank stretch began
    private(set) var blankStartedAt: Double?
    private var programmeRun: Double = 0

    var armed: Bool { programmeSeen >= Self.programmeNeeded }

    mutating func reset() {
        self = TapeEndDetector()
    }

    /// dt: seconds since the last call; elapsed: recording time now.
    mutating func update(kind: PictureKind, dt: Double, elapsed: Double) {
        if kind == .programme {
            programmeSeen += dt
            programmeRun += dt
            if programmeRun >= Self.programmeToReset {
                blankFor = 0
                blankStartedAt = nil
            }
        } else if kind.isBlank {
            programmeRun = 0
            if blankStartedAt == nil { blankStartedAt = max(0, elapsed - dt) }
            blankFor += dt
        }
    }
}
