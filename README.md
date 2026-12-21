# GV-USB2 drivers


Open-source **macOS and Linux** drivers for the I-O DATA **GV-USB2**, a USB 2.0
standard-definition capture device with composite and S-Video inputs and stereo
audio (USB ID `04bb:0532`). I-O DATA only ships Windows drivers.

This fork adds **GV Capture**, a Mac app for archiving VHS and other analog
tapes:

- live preview with deinterlacing, and audio monitoring
- one-click lossless recording (FFV1), or ProRes or H.264
- automatic stop at the end of the tape
- a per-frame capture log and a JSON record of each recording, for later
  restoration work
- an optional read-back check with a SHA-256 checksum

It needs no kernel extension, no driver install and no root. Tested on an
M1 Pro MacBook Pro running macOS 26. See [GV Capture app](#gv-capture-app).

![GV Capture: preview on the left; source, picture, deinterlacing, tape and recording settings on the right](docs/gv-capture.jpg)

| Platform | What | Folder |
|---|---|---|
| Linux | Kernel driver: V4L2 video device + ALSA sound card | [`linux/`](linux/) |
| macOS | GV Capture app (live preview, recording) and `gvcap`, a command-line capture tool. User space (libusb), no kext | [`macos/`](macos/) |

```
.
├── linux/      Linux kernel modules (gvusb2-video, gvusb2-sound)
├── macos/      GV Capture app, gvcap capture tool, gvdump diagnostic tool
│   ├── app/    the app (SwiftUI)
│   └── src/    device layer and capture engine (C)
└── README.md
```

## Linux

The original driver by Isaac Lozano, unchanged in this fork apart from moving
into `linux/`. It builds two out-of-tree modules against your running kernel and
uses the kernel's own `tw9910` decoder driver.

```bash
cd linux
make
sudo modprobe tw9910
sudo insmod gvusb2-video.ko
sudo insmod gvusb2-sound.ko
```

You need the headers for your kernel (for example `linux-headers-$(uname -r)` on
Debian/Ubuntu). The device then appears as a `/dev/video*` capture device
(720×480 or 720×576, UYVY) and an ALSA card named `gvusb2` (48 kHz stereo).
Arch users can install the `gv-usb2-driver-dkms-git` package from the AUR instead.

## macOS

Two ways to capture, both entirely in user space (no kernel extension, no
DriverKit, no root):

- **GV Capture**, a Mac app with a live preview, audio monitoring and a
  Record button.
- **`gvcap`**, a command-line tool that writes raw video to stdout for ffmpeg.

### Build

```bash
brew install libusb pkg-config
cd macos
make
```

This produces `build/gvcap` and `build/gvdump`. It builds on Intel and Apple Silicon.

### GV Capture app

```bash
brew install ffmpeg      # used for recording
make app
open build/GVCapture.app
```

The app builds with the Command Line Tools alone; Xcode is not needed.
It finds the GV-USB2 when it is plugged in and shows:

- a live preview, with preview-only deinterlacing (Off, Blend, or Smooth, which
  shows each field on its own at 59.94 per second)
- live audio with level meters, volume and mute
- input (composite or S-Video), NTSC/PAL, picture controls and horizontal
  position, applied live
- a Record button (⌘R) with three formats:

| Format | What it is |
|---|---|
| Lossless archive (FFV1 `.mkv`) | Bit-exact, interlaced, PCM audio. For archiving. |
| ProRes 422 HQ (`.mov`) | Interlaced, 10-bit, PCM audio. Opens in QuickTime, Final Cut, Premiere. |
| H.264 (`.mp4`) | Deinterlaced to 59.94 fps, cropped to the 704-sample active picture, square pixels, AAC. For sharing. |

Recordings go to `~/Movies/GV Capture` by default, named after the tape label
if you enter one. Quitting while recording finishes the file properly.

FFV1 takes about 22 GB an hour, so a 2-hour tape needs about 45 GB: record to
an external drive. The sidebar shows how many minutes fit. If there is room
for less than 2 hours, the app warns when you press Record. A recording stops
safely, keeping the file, when less than 2 GB is left. While recording or
checking a file the app keeps the Mac awake, but closing a MacBook's lid
still puts it to sleep unless it is on power with an external display. Frames
are kept on the USB clock exactly as in gvcap, so audio stays in sync; the
status line counts any repeated or dropped frames.

**End of tape.** The app judges every frame as picture, snow (unrecorded tape),
blank screen or no signal, and shows the result next to the level meters. With
*End of tape* set, a recording stops once the picture has been blank for the
chosen time (30 s to 5 min), but only after at least 10 s of real picture. So
leader at the start of a tape, or pressing Record before Play, does not stop
it. Home tapes often have blank gaps between recordings: choose a time longer
than those. The JSON file records where the picture went blank
(`programme_end_s`). Snow is detected by comparing neighbouring lines: they
are unrelated in snow (ratio about 1.0) and similar in pictures (0.14 to 0.51
on worn VHS).

**Capture info.** Next to each recording the app writes:

- `NAME.json`: tape label, deck and notes; the input, standard, picture
  controls and the decoder's register values; software versions and the exact
  ffmpeg command; why the recording stopped; and frame, field and audio totals.
- `NAME.frames.csv`: one line per frame. It shows where the frame is in the
  file and on the USB clock, and whether the capture repeated it, got a short or
  lost field, could not write it, dropped a frame before it, or had no video at
  all. It also has the decoder's lock status (signal, horizontal and vertical
  lock, colour lock) and picture measurements (brightness, contrast spread,
  noise, colour).

None of this can be recovered from the video afterwards, and restoration tools
can use it: frames marked `duplicate` or `no_video` are stand-ins, not new
pictures, and should be interpolated, not used as sources. Fields marked short
or lost have damaged lines.

**Checking recordings.** With *Check the file after recording* on, the app reads
each recording back in the background (about a quarter of its length) and
reports:

- whether every frame decodes (for FFV1 this includes its slice CRCs)
- the frame count against what was written
- audio length against video length
- field order, repeated frames, silent stretches and peak level
- a SHA-256 checksum, saved in the JSON for later fixity checks

**Audio on macOS 26.** On macOS 26 the system's USB audio driver (`usbaudiod`)
claims the GV-USB2's audio interface and lists the device as an audio input
named "I-O DATA GV-USB2". The app still powers up the device's audio converter
itself, then reads that input, so macOS asks once for microphone access. Each
audio buffer is placed in the recording by its capture timestamp. Where an older
macOS leaves the interface free, the app reads the audio over USB directly, as
gvcap does.

### Capture

From `macos/`:

```bash
build/gvcap --input composite | ffmpeg -f rawvideo -pix_fmt uyvy422 -s 720x480 -r 30000/1001 -i - \
    -vf setfield=tff -c:v ffv1 -level 3 out.mkv
```

With audio. The device's audio is not standard USB Audio, so macOS does not list
it as an input; gvcap reads it itself and writes raw 48 kHz 16-bit stereo to a
file or FIFO:

```bash
mkfifo /tmp/gv.pcm
build/gvcap -i composite -a /tmp/gv.pcm | ffmpeg \
    -analyzeduration 0 -probesize 32 -f rawvideo -pix_fmt uyvy422 -s 720x480 -r 30000/1001 -i - \
    -analyzeduration 0 -probesize 32 -f s16le -ar 48000 -ac 2 -i /tmp/gv.pcm \
    -vf setfield=tff -c:v ffv1 -level 3 -c:a pcm_s16le out.mkv
```

Keep `-vf setfield=tff`: the frames are interlaced, top field first, and without
it ffmpeg marks them progressive, so players won't deinterlace them correctly.
(`-top 1` on the input, used in earlier versions of this README, does not do this
with ffmpeg 8: the files come out marked progressive.) Keep the
`-analyzeduration 0 -probesize 32` too: otherwise ffmpeg spends about 5 seconds
analysing the live audio before it reads any video, and frames back up in the
meantime.

`-a` does not work on macOS 26, where the system's audio driver holds the audio
interface ("claim audio interface: Access denied"). Use the GV Capture app, which
reads the audio through macOS instead.

Stop with Ctrl-C. Every 5 s gvcap prints a status line to stderr with frame,
duplicate, drop and error counts and whether the decoder sees a signal.

### Options

| Option | Meaning |
|---|---|
| `-i`, `--input composite\|svideo` | Video input (default composite) |
| `-s`, `--std ntsc\|pal` | 720×480 at 29.97 fps, or 720×576 at 25 fps (default NTSC) |
| `-a`, `--audio PATH` | Also write audio to a file or FIFO |
| `-n`, `--frames N` | Stop after N frames |
| `-t`, `--timestamps PATH` | Per-frame CSV: index, time on the USB clock, audio sample count, flag |
| `--no-resync` | Never duplicate or drop frames to hold real time |
| `--hdelay N` | Horizontal picture position (lower moves the picture right; default 10) |
| `--brightness N` | Decoder brightness offset, -128..127 (0 = none) |
| `--contrast N` | Decoder luma gain, 0..255 |
| `--saturation N` | Decoder colour gain (U and V), 0..255 |
| `--hue N` | Decoder hue, -128..127 (0 = none) |
| `--sharpness N` | Decoder sharpness, 0..15 |
| `--control PATH` | Read `NAME VALUE` lines (picture option names) from a file or FIFO and apply them live |
| `-q`, `--quiet` | No periodic status line |

Picture options you leave out keep the decoder's own values. At start-up, and
after each change made through `--control`, gvcap prints the values actually in
the decoder, for example
`gvcap: picture: brightness 0, contrast 100, saturation 128, hue 0, sharpness 1`.
For an archive capture it's usually best to leave these alone, or set them once
and keep them for the whole tape. Sharpening in particular can't be undone later.

```bash
mkfifo /tmp/gv.ctl
build/gvcap -i composite --control /tmp/gv.ctl | ffplay -f rawvideo -pixel_format uyvy422 -video_size 720x480 -
echo "brightness 10" > /tmp/gv.ctl     # from another terminal
```

`build/gvdump` prints the device's USB descriptors. `build/gvdump --regs [svideo]`
also initialises the device and dumps the decoder registers; register `01` bit 7
set means no video signal.

### Timing and A/V sync

Each isochronous packet is one USB microframe (125 µs), so the packet count is a
clock shared by video and audio. gvcap holds output frames to that clock: it
repeats a frame when the source falls a full frame behind (slow tape, lost data)
and drops one when it gets a full frame ahead, so video stays aligned with the
audio. `--timestamps` records where each frame sits on that clock and flags
duplicates (`D`) and frames with short fields (`S`).

Lines that never arrive keep the previous frame's content instead of going black,
and the decoder is pinned to the chosen standard so it keeps a steady frame rate
through signal dropouts.

A deck that is stopped, rewinding or fast-forwarding can make the decoder stop
delivering lines altogether: the bridge still sends field markers, but empty.
gvcap then outputs no frames until the picture returns and, after a gap longer
than 10 s, re-anchors its timeline, which leaves the audio out of step for the
rest of the capture. The GV Capture engine (`src/gvstream.c`) instead repeats
the last frame on schedule and marks those frames `no_video`.

### Picture

- **Field order:** top field first (confirmed with ffmpeg's `idet` filter on a live tape).
- **Horizontal position:** the default puts the whole ~708-pixel active line
  inside the 720-pixel frame with a few pixels of blanking each side. Decks
  differ slightly; adjust with `--hdelay`.
- **Levels:** BT.601 studio range as the decoder outputs it (black ≈ 16–20, white ≈ 235).
- The bottom line or two carry VHS head-switching noise, as on any VHS capture.

### Status

Tested on an iMac Pro (Intel, macOS 15.8) with a VHS deck on composite: picture,
sound, field order and the ffmpeg FFV1 pipeline all work. A 20-second capture
delivered 600/600 frames with no duplicates, drops or packet errors.

Not yet tested:

- S-Video and PAL with a live source.
- macOS 12 Monterey (Mac Pro 6,1). The code targets 12.3, but Homebrew's libusb
  is built for the macOS it was installed on, so build on that machine or link a
  static libusb.
GV Capture was tested on an M1 Pro MacBook Pro (Apple Silicon, macOS 26) with a JVC
HR-S7600U on S-Video. Picture, audio through the system input, and FFV1
recording work: a 91-second recording had every frame, audio within 17 ms of the
video length, and the correct field order. The file check gives the same results
as checking by hand.

Not yet tested with a live tape:

- end-of-tape auto-stop
- the per-frame log
- repeating frames while the deck is stopped or rewinding

ProRes and H.264 have been checked with test footage only. Composite and PAL
have not been tested in the app.

Planned: a CoreMediaIO Camera Extension so the device shows up in OBS and QuickTime.

## Hardware notes

What both drivers talk to:

| Part | Details |
|---|---|
| USB bridge | Syntek STK1150. Registers via vendor control requests (`0x00` read, `0x01` write, register number in wIndex) |
| Video decoder | Techwell TW9910 at I2C address `0x44`, reached through the bridge's I2C master (bridge registers `0x0200`–`0x0209`) |
| Video stream | Interface 0, alt setting 5, endpoint `0x82`, isochronous, 3 × 1024 bytes per microframe |
| Audio stream | Interface 2, alt setting 1, endpoint `0x84`, isochronous, raw PCM 48 kHz s16le stereo (vendor class, not USB Audio) |

**Start-up:** pulse the decoder reset through a bridge GPIO, write the bridge
register table, write the decoder table, set the colour standard and input
(decoder register `02`), set the decoder crop and the bridge capture window
(bridge registers `0x0110`–`0x0117`), then start capture with bridge register
`0x0100 = 0xb3` (stop: `0x33`).

**Video stream format:** every isochronous packet starts with a 4-byte header. If
byte 0 bit 7 is set it is a status packet marking the start of a field (bit 6 set
= top field). Otherwise it is a data packet: byte 1 is a 6-bit sequence counter
and the payload is UYVY video at 1440 bytes per line. The two fields are woven
into one frame.

## License

- `linux/`: dual-licensed, BSD-3-Clause or GPL-2.0 at your choice
  ([LICENSE.bsd](linux/LICENSE.bsd), [LICENSE.gpl](linux/LICENSE.gpl)).
- `macos/`: BSD-3-Clause ([LICENSE](macos/LICENSE)). It ports device logic from
  the Linux driver under that driver's BSD option.

## Credits

- Linux driver and the reverse engineering behind both drivers: Isaac Lozano
  ([Isaac-Lozano/GV-USB2-Driver](https://github.com/Isaac-Lozano/GV-USB2-Driver)).
- macOS port (`gvcap`, `gvdump`, the libusb device layer): Brandon Tebedo
  ([btebedo/GV-USB2-Driver](https://github.com/btebedo/GV-USB2-Driver)).
- GV Capture app and its capture engine (`macos/app/`, `macos/src/gvstream.c`):
  this fork, written with [Claude Code](https://claude.com/claude-code).

The macOS port and this fork are independent projects. They are not affiliated
with or endorsed by Isaac Lozano, Brandon Tebedo or I-O DATA. GV-USB2 is a product name of I-O DATA DEVICE, INC.
