/* SPDX-License-Identifier: BSD-3-Clause */
/*
 * gvstream - GV-USB2 capture engine for front ends (the GV Capture app).
 *
 * Runs the device on its own thread and offers three outputs that can be
 * used at the same time:
 *   - preview:   the latest assembled frame (raw UYVY), pulled by the UI
 *   - monitor:   live audio as float samples, pulled by an audio callback
 *   - recording: video and audio written to two file descriptors (pipes
 *                into ffmpeg), kept on the USB clock exactly as gvcap does
 *
 * This header is deliberately free of libusb so Swift can import it.
 */
#ifndef GVSTREAM_H
#define GVSTREAM_H

#include <stddef.h>
#include <stdint.h>

#define GVS_WIDTH        720
#define GVS_LINE_BYTES   (GVS_WIDTH * 2)
#define GVS_MAX_HEIGHT   576

#define GVS_INPUT_COMPOSITE 0
#define GVS_INPUT_SVIDEO    1
#define GVS_STD_NTSC        0
#define GVS_STD_PAL         1

/* gvs_start() results */
#define GVS_OK          0
#define GVS_ERR_NODEV   (-1)	/* no GV-USB2 plugged in (or it cannot be opened) */
#define GVS_ERR_BUSY    (-2)	/* another program (gvcap?) is using it */
#define GVS_ERR_INIT    (-3)	/* found it but setting it up failed */

/* picture controls, same units as gvcap */
#define GVS_PIC_BRIGHTNESS 0	/* -128..127 */
#define GVS_PIC_CONTRAST   1	/*    0..255 */
#define GVS_PIC_SATURATION 2	/*    0..255 */
#define GVS_PIC_HUE        3	/* -128..127 */
#define GVS_PIC_SHARPNESS  4	/*    0..15  */
#define GVS_PIC_COUNT      5

/* where the audio comes from (gvs_stats.audio_source) */
#define GVS_AUDIO_NONE   0
#define GVS_AUDIO_USB    1	/* read straight from the device by the engine */
#define GVS_AUDIO_SYSTEM 2	/* the OS's USB audio driver owns the audio
				 * interface (macOS 26: usbaudiod), so the device
				 * appears as an audio input named "I-O DATA
				 * GV-USB2"; the app captures it and hands the
				 * samples to gvs_audio_feed() */

#define GVS_HDELAY_MIN     1
#define GVS_HDELAY_MAX     0x3ff
#define GVS_HDELAY_DEFAULT 10

#define GVS_DECODER_REGS   0x70	/* TW9910 registers saved at start */

typedef struct gvs_engine gvs_engine;

/* Measurements of one frame, from its top field with the edges and the
 * head-switching lines at the bottom left out. */
struct gvs_frame_metrics {
	float luma_mean;	/* 0..255 */
	float luma_sd;		/* spread of luma across the picture: ~0 for a flat screen */
	float vnoise;		/* mean |difference| between neighbouring lines of the
				 * field / (luma_sd + 1): ~1 for snow, under ~0.6 for
				 * pictures, even worn ones */
	float saturation;	/* mean |U-128| + |V-128|: 0 for black and white */
	int status;		/* decoder status (TW9910 reg 0x01) when the frame
				 * ended, -1 if not read yet */
};

/* gvs_frame_log.flags */
#define GVS_FL_DUPLICATE   0x01	/* repeated to hold the clock: not a new picture */
#define GVS_FL_SHORT_FIELD 0x02	/* a field had missing or extra lines */
#define GVS_FL_LOST_FIELD  0x04	/* a field never arrived: its lines are left over
				 * from the previous frame */
#define GVS_FL_NOT_WRITTEN 0x08	/* the encoder fell behind: this slot is missing
				 * from the file */
#define GVS_FL_DROP_BEFORE 0x10	/* the source ran fast and a frame was dropped
				 * just before this one */
#define GVS_FL_NO_VIDEO    0x20	/* no frame came from the decoder in time (signal
				 * lost, deck rewinding or stopped): the last
				 * picture is repeated to keep the timeline,
				 * and audio, running. Always with DUPLICATE. */

/* One line per slot on a recording's timeline. */
struct gvs_frame_log {
	uint64_t slot;		/* frames since the recording started */
	int64_t file_frame;	/* frame number in the file, -1 if not written */
	double usb_ms;		/* start of the frame, ms on the USB clock since the
				 * recording started */
	uint64_t audio_samples;	/* audio sample frames recorded so far */
	uint32_t flags;		/* GVS_FL_* */
	struct gvs_frame_metrics m;
};

struct gvs_config {
	int input;		/* GVS_INPUT_* */
	int std;		/* GVS_STD_* */
	int hdelay;		/* horizontal position, GVS_HDELAY_MIN..MAX */
};

struct gvs_stats {
	int running;		/* streaming; drops to 0 if the device goes away */
	int device_gone;	/* the device was unplugged */
	int signal;		/* 1 = decoder locked, 0 = no signal, -1 = unknown */
	int audio_source;	/* GVS_AUDIO_* */
	int decoder_status;	/* TW9910 reg 0x01, -1 unknown */

	uint64_t frames;	/* frames assembled from the device */
	uint64_t duplicated;	/* frames repeated to hold the USB clock */
	uint64_t filled;	/* of those, repeated because no video arrived */
	uint64_t dropped_rate;	/* frames dropped because the source ran fast */
	uint64_t short_fields;
	uint64_t lost_fields;
	uint64_t seq_errors;
	uint64_t iso_errors;

	int recording;		/* 0 idle, 1 waiting for a frame start, 2 recording */
	int rec_error;		/* errno of a failed write (ffmpeg went away), else 0 */
	uint64_t rec_frames;	/* frames written to the recording */
	uint64_t rec_stalled;	/* frames lost because the encoder fell behind */
	uint64_t rec_audio_samples;	/* stereo sample frames queued for the recording */
	uint64_t rec_audio_overruns;	/* bytes of audio lost because the encoder fell behind */
	uint64_t frame_log_overflow;	/* log lines lost because nobody read them */
};

gvs_engine *gvs_create(void);
void gvs_destroy(gvs_engine *e);

/* Opens the device, programs it and starts streaming on a background
 * thread. err (may be NULL) receives a human-readable reason on failure. */
int  gvs_start(gvs_engine *e, const struct gvs_config *cfg, char *err, size_t errlen);
/* Stops any recording, then the stream, and releases the device. */
void gvs_stop(gvs_engine *e);

void gvs_get_stats(gvs_engine *e, struct gvs_stats *st);

/* Queued and applied by the streaming thread; the latest value per control
 * wins. Out-of-range values are ignored. */
void gvs_set_picture(gvs_engine *e, int which, int value);
void gvs_set_hdelay(gvs_engine *e, int hdelay);
/* Values read back from the decoder (at start and after each change).
 * Returns 0 when vals is filled, -1 if nothing has been read yet. */
int  gvs_get_picture(gvs_engine *e, int vals[GVS_PIC_COUNT]);

/* Preview: always pair acquire with release (acquire takes a lock).
 * Returns the latest frame (UYVY, GVS_LINE_BYTES per line, interlaced,
 * top field on even lines) or NULL if none yet. *seq increases with
 * every new frame. */
const uint8_t *gvs_preview_acquire(gvs_engine *e, uint64_t *seq, int *height);
void gvs_preview_release(gvs_engine *e);

/* Live audio for monitoring, de-interleaved to floats. Always fills all
 * n frames (silence when nothing is buffered). Safe to call from a
 * real-time audio thread. Returns the number of real samples. */
size_t gvs_monitor_read(gvs_engine *e, float *left, float *right, size_t n);
/* Peak levels (0..1) since the last call. */
void gvs_audio_levels(gvs_engine *e, float *left, float *right);

/* Audio from the system input (GVS_AUDIO_SYSTEM): interleaved s16 stereo
 * at 48 kHz. host_time is the mach_absolute_time() at which the first
 * sample was captured; it lines the recording's audio up with its first
 * video frame. Feeds both the monitor and the recording. */
void gvs_audio_feed(gvs_engine *e, const int16_t *samples, size_t frames,
		    uint64_t host_time);

/* Powers the audio ADC path up again (on the streaming thread). Call it
 * once the system has started streaming the audio interface, in case
 * selecting the interface reset the bridge's audio registers. */
void gvs_audio_reenable(gvs_engine *e);

/* Measurements of the latest frame. Returns -1 if there is none yet. */
int gvs_get_frame_metrics(gvs_engine *e, struct gvs_frame_metrics *m);

/* RMS level of the live audio (0..1) since the last call. */
float gvs_audio_rms(gvs_engine *e);

/* The decoder's registers 0x00..GVS_DECODER_REGS-1 as read when the stream
 * started (later picture changes are not included). Returns -1 if none. */
int gvs_get_decoder_regs(gvs_engine *e, uint8_t regs[GVS_DECODER_REGS]);

/* Takes up to max lines of the recording's frame log (oldest first). Read
 * it regularly while recording: it holds a few minutes at most. */
size_t gvs_frame_log_read(gvs_engine *e, struct gvs_frame_log *out, size_t max);

/* Starts recording at the next frame boundary. Raw UYVY frames go to
 * video_fd and raw 48 kHz s16le stereo to audio_fd. On success the engine
 * owns both descriptors and closes them when the recording ends; on
 * failure (<0) the caller still owns them. */
int  gvs_record_start(gvs_engine *e, int video_fd, int audio_fd);
/* Ends the recording: drains both queues, closes both descriptors and
 * returns once everything has been written (or the reader went away). */
void gvs_record_stop(gvs_engine *e);

#endif
