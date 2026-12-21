// SPDX-License-Identifier: BSD-3-Clause
/*
 * gvstream - GV-USB2 capture engine for front ends.
 *
 * The stream parser and the frame timeline are the same as gvcap's (see
 * gvcap.c for the stream format): fields are woven into frames, and frames
 * are kept on the USB microframe clock, duplicating or dropping one when
 * the source drifts a whole frame, so recorded audio stays in sync.
 *
 * Threads:
 *   - the event thread owns the device: it runs libusb, parses the stream
 *     and is the only one that talks to the decoder once streaming;
 *   - two writer threads per recording feed the video and audio pipes;
 *   - the UI pulls preview frames, stats and levels; an audio callback
 *     pulls monitor samples (lock-free ring).
 */
#include <errno.h>
#include <mach/mach_time.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "gvusb2.h"
#include "gvstream.h"

#define LINE_BYTES      GVS_LINE_BYTES
#define MAX_FRAME_BYTES ((size_t)GVS_MAX_HEIGHT * LINE_BYTES)

#define VID_XFERS       8
#define VID_PKTS        32		/* 4 ms per transfer */
#define AUD_XFERS       6
#define AUD_PKTS        16		/* 16 ms per transfer */

#define REC_QUEUE       64		/* ~2 s of frames between USB and ffmpeg */
#define REC_AUDIO_RING  (1 << 21)	/* ~11 s of audio */
#define MAX_CATCHUP     300

#define MON_FRAMES      32768		/* monitor ring, stereo frames, power of 2 */
#define MON_TARGET      2880		/* aim for 60 ms of buffered audio */
#define MON_MAX         9600		/* above 200 ms, skip back to the target */

#define STATUS_INTERVAL_NS 100000000ull
#define FRAME_LOG       8192		/* ~4.5 min of frame log lines */

enum { REC_IDLE, REC_ARMED, REC_ACTIVE };

#define HDELAY_BIT (1u << GVS_PIC_COUNT)
#define AUDIO_BIT  (1u << (GVS_PIC_COUNT + 1))

static const char *const pic_names[GVS_PIC_COUNT] = {
	"brightness", "contrast", "saturation", "hue", "sharpness"
};
static const int pic_min[GVS_PIC_COUNT] = { -128, 0, 0, -128, 0 };
static const int pic_max[GVS_PIC_COUNT] = { 127, 255, 255, 127, 15 };

struct gvs_engine {
	/* ---- lifecycle (caller's thread) ---- */
	int started;
	pthread_t thread;
	atomic_int stop_req;
	atomic_int running;
	atomic_int device_gone;
	atomic_int signal;
	atomic_int audio_source;
	uint64_t ticks_per_uframe;	/* mach_absolute_time ticks in 125 us */
	mach_timebase_info_data_t tb;

	/* ---- event thread only ---- */
	struct gvusb2 gv;
	struct libusb_transfer *vx[VID_XFERS], *ax[AUD_XFERS];
	int active_xfers;
	int usb_stop;

	int height, field_lines;
	size_t field_bytes, frame_bytes;
	double period_us;
	uint8_t *frame;			/* persistent: lines that never arrive
					 * keep their previous content */
	int in_sync, field, have[2], field_short;
	size_t field_pos;
	unsigned counter;
	int counter_valid;
	uint64_t uframes, frame_ts, t0;
	int have_t0;
	uint64_t frames_out;		/* slots on the output timeline */
	uint64_t pkt_host;		/* host time the current packet was captured */
	struct gvs_frame_metrics cur_m;	/* the frame being emitted */
	int drop_pending;		/* a frame was dropped before the next one */
	atomic_int dec_status;

	/* frame log (vq_lock) */
	struct gvs_frame_log *flog;
	size_t flog_head, flog_count;
	_Atomic uint64_t flog_overflow;

	uint8_t dregs[GVS_DECODER_REGS];
	int dregs_valid;

	/* ---- stats (event thread writes, anyone reads) ---- */
	_Atomic uint64_t st_frames, st_duplicated, st_filled, st_dropped_rate, st_short_fields,
		st_lost_fields, st_seq_errors, st_iso_errors;

	/* ---- preview ---- */
	pthread_mutex_t prev_lock;
	uint8_t *prev;
	uint64_t prev_seq;
	int prev_height;
	struct gvs_frame_metrics prev_m;

	/* ---- picture controls ---- */
	pthread_mutex_t pic_lock;
	int pic_pending[GVS_PIC_COUNT];
	int hdelay_pending;
	unsigned pic_mask;
	int pic_cur[GVS_PIC_COUNT];
	int pic_valid;

	/* ---- audio monitor (event thread produces, audio thread consumes) ---- */
	int16_t *mon;
	_Atomic uint64_t mon_w, mon_r;
	int mon_buffering;		/* consumer only */
	atomic_int peak[2];
	_Atomic uint64_t aud_sumsq, aud_count;

	/* ---- recording ---- */
	atomic_int rec_state;
	_Atomic uint64_t rec_start_host;	/* host time of the first recorded frame */
	uint64_t rec_start_uframes;		/* event thread */
	int aq_started;			/* first fed audio has been aligned (aq_lock) */
	atomic_int rec_error;
	int rec_threads;
	_Atomic uint64_t rec_frames, rec_stalled, rec_audio_bytes, rec_audio_overruns;

	pthread_mutex_t vq_lock;
	pthread_cond_t vq_cond;
	uint8_t *vq_buf[REC_QUEUE];
	int vq_head, vq_count, vq_done, vq_fd;
	size_t vq_frame_bytes;
	pthread_t vq_thread;

	pthread_mutex_t aq_lock;
	pthread_cond_t aq_cond;
	uint8_t *aq_buf;
	size_t aq_head, aq_count;
	int aq_done, aq_fd;
	pthread_t aq_thread;
};

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void set_err(char *err, size_t errlen, const char *fmt, const char *detail)
{
	if (err && errlen)
		snprintf(err, errlen, fmt, detail);
}

/* ---- create / destroy -------------------------------------------------- */

gvs_engine *gvs_create(void)
{
	gvs_engine *e = calloc(1, sizeof(*e));

	if (!e)
		return NULL;
	pthread_mutex_init(&e->prev_lock, NULL);
	pthread_mutex_init(&e->pic_lock, NULL);
	pthread_mutex_init(&e->vq_lock, NULL);
	pthread_cond_init(&e->vq_cond, NULL);
	pthread_mutex_init(&e->aq_lock, NULL);
	pthread_cond_init(&e->aq_cond, NULL);
	e->frame = malloc(MAX_FRAME_BYTES);
	e->prev = malloc(MAX_FRAME_BYTES);
	e->mon = calloc(MON_FRAMES * 2, sizeof(int16_t));
	e->flog = calloc(FRAME_LOG, sizeof(*e->flog));
	if (!e->frame || !e->prev || !e->mon || !e->flog) {
		free(e->frame);
		free(e->prev);
		free(e->mon);
		free(e->flog);
		free(e);
		return NULL;
	}
	e->mon_buffering = 1;
	atomic_store(&e->signal, -1);
	mach_timebase_info(&e->tb);
	e->ticks_per_uframe = 125000ull * e->tb.denom / e->tb.numer;
	return e;
}

void gvs_destroy(gvs_engine *e)
{
	if (!e)
		return;
	gvs_stop(e);
	free(e->frame);
	free(e->prev);
	free(e->mon);
	free(e->flog);
	free(e);
}

/* ---- recording writers --------------------------------------------------- */

static int write_all(int fd, const uint8_t *p, size_t n)
{
	while (n > 0) {
		ssize_t w = write(fd, p, n);

		if (w < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += w;
		n -= (size_t)w;
	}
	return 0;
}

static void *video_writer(void *arg)
{
	gvs_engine *e = arg;
	uint8_t *local = malloc(e->vq_frame_bytes);

	for (;;) {
		pthread_mutex_lock(&e->vq_lock);
		while (e->vq_count == 0 && !e->vq_done)
			pthread_cond_wait(&e->vq_cond, &e->vq_lock);
		if (e->vq_count == 0) {
			pthread_mutex_unlock(&e->vq_lock);
			break;
		}
		memcpy(local, e->vq_buf[e->vq_head], e->vq_frame_bytes);
		e->vq_head = (e->vq_head + 1) % REC_QUEUE;
		e->vq_count--;
		pthread_mutex_unlock(&e->vq_lock);

		/* after a failed write keep draining, so the queue never backs up */
		if (e->vq_fd >= 0 && write_all(e->vq_fd, local, e->vq_frame_bytes) < 0) {
			atomic_store(&e->rec_error, errno ? errno : EIO);
			close(e->vq_fd);
			e->vq_fd = -1;
		}
	}
	if (e->vq_fd >= 0)
		close(e->vq_fd);
	e->vq_fd = -1;
	free(local);
	return NULL;
}

static void *audio_writer(void *arg)
{
	gvs_engine *e = arg;
	uint8_t *local = malloc(65536);

	for (;;) {
		size_t n, first;

		pthread_mutex_lock(&e->aq_lock);
		while (e->aq_count == 0 && !e->aq_done)
			pthread_cond_wait(&e->aq_cond, &e->aq_lock);
		if (e->aq_count == 0) {
			pthread_mutex_unlock(&e->aq_lock);
			break;
		}
		n = e->aq_count < 65536 ? e->aq_count : 65536;
		first = REC_AUDIO_RING - e->aq_head;
		if (first > n)
			first = n;
		memcpy(local, e->aq_buf + e->aq_head, first);
		memcpy(local + first, e->aq_buf, n - first);
		e->aq_head = (e->aq_head + n) % REC_AUDIO_RING;
		e->aq_count -= n;
		pthread_mutex_unlock(&e->aq_lock);

		if (e->aq_fd >= 0 && write_all(e->aq_fd, local, n) < 0) {
			atomic_store(&e->rec_error, errno ? errno : EIO);
			close(e->aq_fd);
			e->aq_fd = -1;
		}
	}
	if (e->aq_fd >= 0)
		close(e->aq_fd);
	e->aq_fd = -1;
	free(local);
	return NULL;
}

static void rec_push_video(gvs_engine *e, const uint8_t *frame, uint32_t flags, uint64_t ts)
{
	pthread_mutex_lock(&e->vq_lock);
	if (atomic_load(&e->rec_state) == REC_ACTIVE) {
		struct gvs_frame_log l;

		l.slot = e->rec_frames + e->rec_stalled;
		if (e->vq_count < REC_QUEUE) {
			memcpy(e->vq_buf[(e->vq_head + e->vq_count) % REC_QUEUE], frame,
			       e->vq_frame_bytes);
			e->vq_count++;
			l.file_frame = (int64_t)e->rec_frames;
			e->rec_frames++;
			pthread_cond_signal(&e->vq_cond);
		} else {
			/* the slot on the timeline is still consumed */
			l.file_frame = -1;
			flags |= GVS_FL_NOT_WRITTEN;
			e->rec_stalled++;
		}
		l.usb_ms = (double)(int64_t)(ts - e->rec_start_uframes) * 0.125;
		l.audio_samples = e->rec_audio_bytes / 4;
		l.flags = flags;
		l.m = e->cur_m;
		if (e->flog_count < FRAME_LOG) {
			e->flog[(e->flog_head + e->flog_count) % FRAME_LOG] = l;
			e->flog_count++;
		} else {
			e->flog_overflow++;
		}
	}
	pthread_mutex_unlock(&e->vq_lock);
}

size_t gvs_frame_log_read(gvs_engine *e, struct gvs_frame_log *out, size_t max)
{
	size_t n = 0;

	pthread_mutex_lock(&e->vq_lock);
	while (n < max && e->flog_count > 0) {
		out[n++] = e->flog[e->flog_head];
		e->flog_head = (e->flog_head + 1) % FRAME_LOG;
		e->flog_count--;
	}
	pthread_mutex_unlock(&e->vq_lock);
	return n;
}

/* aq_lock held */
static void aq_put(gvs_engine *e, const uint8_t *p, size_t n)
{
	size_t tail, first;

	if (n > REC_AUDIO_RING - e->aq_count) {
		e->rec_audio_overruns += n;
		return;
	}
	tail = (e->aq_head + e->aq_count) % REC_AUDIO_RING;
	first = REC_AUDIO_RING - tail;
	if (first > n)
		first = n;
	if (p) {
		memcpy(e->aq_buf + tail, p, first);
		memcpy(e->aq_buf, p + first, n - first);
	} else {			/* silence */
		memset(e->aq_buf + tail, 0, first);
		memset(e->aq_buf, 0, n - first);
	}
	e->aq_count += n;
	e->rec_audio_bytes += n;
	pthread_cond_signal(&e->aq_cond);
}

static void rec_push_audio(gvs_engine *e, const uint8_t *p, size_t n)
{
	pthread_mutex_lock(&e->aq_lock);
	if (atomic_load(&e->rec_state) == REC_ACTIVE)
		aq_put(e, p, n & ~(size_t)3);
	pthread_mutex_unlock(&e->aq_lock);
}

/* A new frame is starting: an armed recording begins here, so video and
 * audio both start at the same point on the USB clock. */
static void rec_frame_start(gvs_engine *e)
{
	if (atomic_load(&e->rec_state) != REC_ARMED)
		return;
	pthread_mutex_lock(&e->vq_lock);
	pthread_mutex_lock(&e->aq_lock);
	if (atomic_load(&e->rec_state) == REC_ARMED) {
		atomic_store(&e->rec_start_host, e->pkt_host);
		e->rec_start_uframes = e->frame_ts;
		e->flog_head = e->flog_count = 0;
		e->flog_overflow = 0;
		e->drop_pending = 0;
		/* USB audio is already in step with the video packets; fed audio
		 * is aligned by timestamp when its first buffer arrives */
		e->aq_started = atomic_load(&e->audio_source) != GVS_AUDIO_SYSTEM;
		atomic_store(&e->rec_state, REC_ACTIVE);
	}
	pthread_mutex_unlock(&e->aq_lock);
	pthread_mutex_unlock(&e->vq_lock);
}

int gvs_record_start(gvs_engine *e, int video_fd, int audio_fd)
{
	int i;

	if (!e->started || !atomic_load(&e->running) || e->rec_threads)
		return -1;

	e->vq_frame_bytes = e->frame_bytes;
	for (i = 0; i < REC_QUEUE; i++) {
		e->vq_buf[i] = malloc(e->vq_frame_bytes);
		if (!e->vq_buf[i])
			goto nomem;
	}
	e->aq_buf = malloc(REC_AUDIO_RING);
	if (!e->aq_buf)
		goto nomem;

	e->vq_head = e->vq_count = e->vq_done = 0;
	e->vq_fd = video_fd;
	e->aq_head = e->aq_count = 0;
	e->aq_done = 0;
	e->aq_fd = audio_fd;
	e->rec_frames = e->rec_stalled = 0;
	e->rec_audio_bytes = e->rec_audio_overruns = 0;
	atomic_store(&e->rec_error, 0);

	if (pthread_create(&e->vq_thread, NULL, video_writer, e) != 0)
		goto nomem;
	if (pthread_create(&e->aq_thread, NULL, audio_writer, e) != 0) {
		/* stop the video writer without letting it close the caller's fd */
		pthread_mutex_lock(&e->vq_lock);
		e->vq_fd = -1;
		e->vq_done = 1;
		pthread_cond_signal(&e->vq_cond);
		pthread_mutex_unlock(&e->vq_lock);
		pthread_join(e->vq_thread, NULL);
		goto nomem;
	}
	e->rec_threads = 1;

	pthread_mutex_lock(&e->vq_lock);
	pthread_mutex_lock(&e->aq_lock);
	atomic_store(&e->rec_state, REC_ARMED);
	pthread_mutex_unlock(&e->aq_lock);
	pthread_mutex_unlock(&e->vq_lock);
	return 0;

nomem:
	for (i = 0; i < REC_QUEUE; i++) {
		free(e->vq_buf[i]);
		e->vq_buf[i] = NULL;
	}
	free(e->aq_buf);
	e->aq_buf = NULL;
	return -1;
}

void gvs_record_stop(gvs_engine *e)
{
	int i;

	if (!e->rec_threads)
		return;
	/* End both streams at the same moment (see gvcap.c: ending them one
	 * after the other can deadlock a reader that interleaves them). */
	pthread_mutex_lock(&e->vq_lock);
	pthread_mutex_lock(&e->aq_lock);
	atomic_store(&e->rec_state, REC_IDLE);
	e->vq_done = 1;
	e->aq_done = 1;
	pthread_cond_signal(&e->vq_cond);
	pthread_cond_signal(&e->aq_cond);
	pthread_mutex_unlock(&e->aq_lock);
	pthread_mutex_unlock(&e->vq_lock);

	pthread_join(e->vq_thread, NULL);
	pthread_join(e->aq_thread, NULL);
	e->rec_threads = 0;
	for (i = 0; i < REC_QUEUE; i++) {
		free(e->vq_buf[i]);
		e->vq_buf[i] = NULL;
	}
	free(e->aq_buf);
	e->aq_buf = NULL;
}

/* ---- audio monitor -------------------------------------------------------- */

static void peak_update(atomic_int *p, int v)
{
	int cur = atomic_load_explicit(p, memory_order_relaxed);

	while (v > cur && !atomic_compare_exchange_weak(p, &cur, v))
		;
}

static void monitor_push(gvs_engine *e, const uint8_t *p, size_t n)
{
	size_t frames = n / 4, i;
	uint64_t w = atomic_load_explicit(&e->mon_w, memory_order_relaxed);
	uint64_t r = atomic_load_explicit(&e->mon_r, memory_order_acquire);
	int pk[2] = { 0, 0 };

	for (i = 0; i < frames; i++) {
		int16_t s[2];
		int c;

		memcpy(s, p + i * 4, 4);
		for (c = 0; c < 2; c++) {
			int a = s[c] < 0 ? -(int)s[c] : s[c];

			if (a > pk[c])
				pk[c] = a;
		}
		if (w - r + i < MON_FRAMES) {
			size_t idx = (size_t)((w + i) & (MON_FRAMES - 1));

			e->mon[idx * 2] = s[0];
			e->mon[idx * 2 + 1] = s[1];
		}
	}
	peak_update(&e->peak[0], pk[0]);
	peak_update(&e->peak[1], pk[1]);
	{
		uint64_t sq = 0;

		for (i = 0; i < frames; i++) {
			int16_t s[2];

			memcpy(s, p + i * 4, 4);
			sq += (uint64_t)((int32_t)s[0] * s[0]) + (uint64_t)((int32_t)s[1] * s[1]);
		}
		e->aud_sumsq += sq >> 8;
		e->aud_count += frames * 2;
	}
	if (w - r + frames <= MON_FRAMES)
		atomic_store_explicit(&e->mon_w, w + frames, memory_order_release);
	/* else: ring full (nobody listening); drop this packet */
}

size_t gvs_monitor_read(gvs_engine *e, float *left, float *right, size_t n)
{
	uint64_t w = atomic_load_explicit(&e->mon_w, memory_order_acquire);
	uint64_t r = atomic_load_explicit(&e->mon_r, memory_order_relaxed);
	uint64_t avail = w - r;
	size_t k = 0, i;

	if (avail > MON_MAX) {		/* fell behind (or first call): catch up */
		r = w - MON_TARGET;
		avail = MON_TARGET;
	}
	if (e->mon_buffering && avail >= MON_TARGET)
		e->mon_buffering = 0;
	if (!e->mon_buffering) {
		k = avail < n ? (size_t)avail : n;
		for (i = 0; i < k; i++) {
			size_t idx = (size_t)((r + i) & (MON_FRAMES - 1));

			left[i] = e->mon[idx * 2] * (1.0f / 32768.0f);
			right[i] = e->mon[idx * 2 + 1] * (1.0f / 32768.0f);
		}
		if (k < n)		/* ran dry: rebuild the cushion first */
			e->mon_buffering = 1;
	}
	for (i = k; i < n; i++)
		left[i] = right[i] = 0.0f;
	atomic_store_explicit(&e->mon_r, r + k, memory_order_release);
	return k;
}

void gvs_audio_levels(gvs_engine *e, float *left, float *right)
{
	*left = atomic_exchange(&e->peak[0], 0) / 32768.0f;
	*right = atomic_exchange(&e->peak[1], 0) / 32768.0f;
}

/*
 * Audio from the system input runs on its own timestamps, so each buffer is
 * placed where its capture time says it belongs on the recording: small
 * jitter is ignored, a gap (lost buffers) becomes silence and an overlap is
 * trimmed. If the input delivers nothing at all (no microphone permission,
 * device stalled) the event thread writes silence, so ffmpeg always gets an
 * audio stream that runs alongside the video.
 */
#define FEED_TOLERANCE  4800		/* 100 ms */
#define FEED_STALL      9600		/* 200 ms with no audio: fill with silence */
#define FEED_MARGIN     4800		/* ...up to 100 ms ago */
#define FEED_MAX_PAD    (48000 * 10)

static int64_t rec_pos_samples(gvs_engine *e, uint64_t host_time)
{
	int64_t dt = (int64_t)(host_time - atomic_load(&e->rec_start_host));
	int64_t ns = dt * (int64_t)e->tb.numer / (int64_t)e->tb.denom;

	return ns * 48 / 1000000;
}

/* aq_lock held, recording active */
static void place_audio(gvs_engine *e, const uint8_t *p, size_t frames, int64_t pos)
{
	int64_t written = (int64_t)(e->rec_audio_bytes / 4);
	int64_t tol = e->aq_started ? FEED_TOLERANCE : 0;
	int64_t d = pos - written;

	e->aq_started = 1;
	if (d > tol) {
		aq_put(e, NULL, (size_t)(d < FEED_MAX_PAD ? d : FEED_MAX_PAD) * 4);
	} else if (d < -tol) {
		size_t skip = (size_t)-d < frames ? (size_t)-d : frames;

		p += skip * 4;
		frames -= skip;
	}
	if (frames)
		aq_put(e, p, frames * 4);
}

void gvs_audio_feed(gvs_engine *e, const int16_t *samples, size_t frames,
		    uint64_t host_time)
{
	if (!atomic_load(&e->running) || atomic_load(&e->audio_source) != GVS_AUDIO_SYSTEM)
		return;
	monitor_push(e, (const uint8_t *)samples, frames * 4);

	pthread_mutex_lock(&e->aq_lock);
	if (atomic_load(&e->rec_state) == REC_ACTIVE)
		place_audio(e, (const uint8_t *)samples, frames, rec_pos_samples(e, host_time));
	pthread_mutex_unlock(&e->aq_lock);
}

/* event thread: keep the recording's audio going when no input arrives */
static void feed_watchdog(gvs_engine *e)
{
	int64_t now_pos, written;

	if (atomic_load(&e->audio_source) != GVS_AUDIO_SYSTEM ||
	    atomic_load(&e->rec_state) != REC_ACTIVE)
		return;
	pthread_mutex_lock(&e->aq_lock);
	if (atomic_load(&e->rec_state) == REC_ACTIVE) {
		now_pos = rec_pos_samples(e, mach_absolute_time());
		written = (int64_t)(e->rec_audio_bytes / 4);
		if (now_pos - written > FEED_STALL) {
			int64_t pad = now_pos - FEED_MARGIN - written;

			aq_put(e, NULL, (size_t)(pad < FEED_MAX_PAD ? pad : FEED_MAX_PAD) * 4);
			e->aq_started = 1;
		}
	}
	pthread_mutex_unlock(&e->aq_lock);
}

/* ---- video stream parser (event thread) ----------------------------------- */

static void emit_one(gvs_engine *e, uint32_t flags, uint64_t ts)
{
	if (e->drop_pending) {
		flags |= GVS_FL_DROP_BEFORE;
		e->drop_pending = 0;
	}
	rec_push_video(e, e->frame, flags, ts);
	e->frames_out++;
}

/*
 * Event thread, every pass: if the decoder has stopped delivering frames
 * (no signal, a deck rewinding or stopped: it still sends field markers
 * but no lines), keep the output timeline moving by repeating the last
 * frame. Otherwise video would fall behind the audio, and after a long
 * gap frame_done would re-anchor the timeline and leave the rest of the
 * recording out of sync. A frame normally completes about one frame
 * period after it starts, so three periods without one means it is late.
 */
static void timeline_fill(gvs_engine *e)
{
	double pos;
	int n = 0;

	if (!e->have_t0 || e->usb_stop)
		return;
	pos = (double)(e->uframes - e->t0) * 125.0 / e->period_us;
	while (pos - (double)e->frames_out >= 3.0 && n < 60) {
		uint64_t ts = e->t0 + (uint64_t)((double)e->frames_out * e->period_us / 125.0);

		e->cur_m.status = atomic_load(&e->dec_status);
		emit_one(e, GVS_FL_DUPLICATE | GVS_FL_NO_VIDEO, ts);
		e->st_duplicated++;
		e->st_filled++;
		n++;
	}
}

/* Cheap picture statistics on a grid over the top field (see
 * gvs_frame_metrics). About 20 000 samples, a few microseconds. */
static void frame_metrics(gvs_engine *e, struct gvs_frame_metrics *m)
{
	uint64_t n = 0, sum = 0, sumsq = 0, vd = 0, sat = 0;
	double mean, var;
	int l, q;

	for (l = 8; l < e->height - 24; l += 4) {
		const uint8_t *a = e->frame + (size_t)l * LINE_BYTES;
		const uint8_t *b = a + 2 * LINE_BYTES;

		for (q = 4; q < 356; q += 2) {
			const uint8_t *pa = a + q * 4, *pb = b + q * 4;
			int y = pa[1], d = y - pb[1];

			n++;
			sum += (uint64_t)y;
			sumsq += (uint64_t)(y * y);
			vd += (uint64_t)(d < 0 ? -d : d);
			sat += (uint64_t)abs(pa[0] - 128) + (uint64_t)abs(pa[2] - 128);
		}
	}
	mean = (double)sum / (double)n;
	var = (double)sumsq / (double)n - mean * mean;
	m->luma_mean = (float)mean;
	m->luma_sd = (float)sqrt(var > 0 ? var : 0);
	m->vnoise = (float)((double)vd / (double)n / (m->luma_sd + 1.0));
	m->saturation = (float)((double)sat / (double)n);
	m->status = atomic_load(&e->dec_status);
}

static void frame_done(gvs_engine *e)
{
	double pos, lag;
	uint32_t flags = 0;
	int n = 0;

	if (!e->have[0] || !e->have[1]) {
		e->st_lost_fields++;
		flags |= GVS_FL_LOST_FIELD;
	}
	if (e->field_short)
		flags |= GVS_FL_SHORT_FIELD;
	e->st_frames++;
	frame_metrics(e, &e->cur_m);

	pthread_mutex_lock(&e->prev_lock);
	memcpy(e->prev, e->frame, e->frame_bytes);
	e->prev_height = e->height;
	e->prev_m = e->cur_m;
	e->prev_seq++;
	pthread_mutex_unlock(&e->prev_lock);

	if (!e->have_t0) {
		e->have_t0 = 1;
		e->t0 = e->frame_ts;
	}
	pos = (double)(e->frame_ts - e->t0) * 125.0 / e->period_us;
	lag = pos - (double)e->frames_out;
	if (lag <= -1.0) {
		e->st_dropped_rate++;
		e->drop_pending = 1;
		return;
	}
	while (lag >= 1.0 && n < MAX_CATCHUP && !e->usb_stop) {
		emit_one(e, flags | GVS_FL_DUPLICATE, e->frame_ts);
		e->st_duplicated++;
		lag -= 1.0;
		n++;
	}
	if (lag >= 1.0) {
		e->t0 += (uint64_t)(lag * e->period_us / 125.0);
		fprintf(stderr, "gvstream: gap of %.1f s in the video stream, "
			"timeline re-anchored\n", (n + lag) * e->period_us / 1e6);
	}
	if (!e->usb_stop)
		emit_one(e, flags, e->frame_ts);
}

static void field_finish(gvs_engine *e)
{
	if (e->field_pos != e->field_bytes) {
		e->st_short_fields++;
		e->field_short = 1;
	}
}

static void status_packet(gvs_engine *e, uint8_t b)
{
	int next = (b & 0x40) ? 0 : 1;

	if (!e->in_sync) {
		if (next != 0)
			return;
		e->in_sync = 1;
	} else {
		field_finish(e);
		if (next == 0 || e->have[1]) {
			frame_done(e);
			e->have[0] = e->have[1] = 0;
			e->field_short = 0;
		}
	}
	if (!e->have[0] && !e->have[1]) {
		e->frame_ts = e->uframes;
		rec_frame_start(e);
	}
	e->have[next] = 1;
	e->field = next;
	e->field_pos = 0;
}

static void data_packet(gvs_engine *e, const uint8_t *p, size_t len)
{
	while (len > 0) {
		size_t line = e->field_pos / LINE_BYTES;
		size_t col = e->field_pos % LINE_BYTES;
		size_t n = LINE_BYTES - col;

		if (line >= (size_t)e->field_lines) {
			e->field_pos += len;
			return;
		}
		if (n > len)
			n = len;
		memcpy(e->frame + (line * 2 + (size_t)e->field) * LINE_BYTES + col, p, n);
		e->field_pos += n;
		p += n;
		len -= n;
	}
}

static void video_packet(gvs_engine *e, const uint8_t *p, size_t len)
{
	if (len < 4)
		return;
	if (p[0] & 0x80) {
		e->counter = (e->counter + 1) % 64;
		status_packet(e, p[0]);
		return;
	}
	if (e->counter_valid && e->counter != p[1])
		e->st_seq_errors++;
	e->counter = (p[1] + 1u) % 64;
	e->counter_valid = 1;
	if (e->in_sync)
		data_packet(e, p + 4, len - 4);
}

/* ---- USB transfers ----------------------------------------------------------- */

static void device_lost(gvs_engine *e)
{
	if (!atomic_load(&e->device_gone))
		fprintf(stderr, "gvstream: device disconnected\n");
	atomic_store(&e->device_gone, 1);
	e->usb_stop = 1;
}

static void LIBUSB_CALL video_cb(struct libusb_transfer *xfer)
{
	gvs_engine *e = xfer->user_data;
	int i;

	if (xfer->status == LIBUSB_TRANSFER_COMPLETED) {
		const uint8_t *p = xfer->buffer;
		/* the last packet was captured about one microframe ago */
		uint64_t done = mach_absolute_time();

		for (i = 0; i < xfer->num_iso_packets; i++) {
			const struct libusb_iso_packet_descriptor *d = &xfer->iso_packet_desc[i];

			e->pkt_host = done - (uint64_t)(xfer->num_iso_packets - i) * e->ticks_per_uframe;
			if (d->status != LIBUSB_TRANSFER_COMPLETED)
				e->st_iso_errors++;
			else if (!e->usb_stop)
				video_packet(e, p, d->actual_length);
			p += d->length;
			e->uframes++;
		}
	} else {
		e->uframes += (uint64_t)xfer->num_iso_packets;
		if (xfer->status == LIBUSB_TRANSFER_NO_DEVICE)
			device_lost(e);
		else if (xfer->status != LIBUSB_TRANSFER_CANCELLED)
			e->st_iso_errors += (uint64_t)xfer->num_iso_packets;
	}
	if (e->usb_stop || libusb_submit_transfer(xfer) < 0) {
		e->active_xfers--;
		e->usb_stop = 1;
	}
}

static void LIBUSB_CALL audio_cb(struct libusb_transfer *xfer)
{
	gvs_engine *e = xfer->user_data;
	int i;

	if (xfer->status == LIBUSB_TRANSFER_COMPLETED && !e->usb_stop) {
		const uint8_t *p = xfer->buffer;

		for (i = 0; i < xfer->num_iso_packets; i++) {
			const struct libusb_iso_packet_descriptor *d = &xfer->iso_packet_desc[i];

			if (d->status == LIBUSB_TRANSFER_COMPLETED && d->actual_length >= 4) {
				monitor_push(e, p, d->actual_length);
				rec_push_audio(e, p, d->actual_length);
			}
			p += d->length;
		}
	} else if (xfer->status == LIBUSB_TRANSFER_NO_DEVICE) {
		device_lost(e);
	}
	if (e->usb_stop || libusb_submit_transfer(xfer) < 0)
		e->active_xfers--;
}

static int start_iso(gvs_engine *e, struct libusb_transfer **xfers, int count,
		     uint8_t ep, int pkts, int pktsize, libusb_transfer_cb_fn cb)
{
	int i, ret;

	for (i = 0; i < count; i++) {
		uint8_t *buf = calloc((size_t)pkts, (size_t)pktsize);

		xfers[i] = libusb_alloc_transfer(pkts);
		if (!buf || !xfers[i]) {
			free(buf);
			return LIBUSB_ERROR_NO_MEM;
		}
		libusb_fill_iso_transfer(xfers[i], e->gv.h, ep, buf, pkts * pktsize,
					 pkts, cb, e, 0);
		xfers[i]->flags = LIBUSB_TRANSFER_FREE_BUFFER;
		libusb_set_iso_packet_lengths(xfers[i], (unsigned)pktsize);
	}
	for (i = 0; i < count; i++) {
		ret = libusb_submit_transfer(xfers[i]);
		if (ret < 0) {
			fprintf(stderr, "gvstream: submit iso transfer (ep 0x%02x): %s\n",
				ep, libusb_strerror(ret));
			return ret;
		}
		e->active_xfers++;
	}
	return 0;
}

/* Cancels the transfers, waits for them, stops capture, closes the device. */
static void teardown(gvs_engine *e)
{
	int i;

	e->usb_stop = 1;
	for (i = 0; i < VID_XFERS; i++)
		if (e->vx[i])
			libusb_cancel_transfer(e->vx[i]);
	for (i = 0; i < AUD_XFERS; i++)
		if (e->ax[i])
			libusb_cancel_transfer(e->ax[i]);
	for (i = 0; i < 50 && e->active_xfers > 0; i++) {
		struct timeval tv = { 0, 100000 };

		libusb_handle_events_timeout_completed(e->gv.ctx, &tv, NULL);
	}
	if (e->active_xfers == 0) {
		for (i = 0; i < VID_XFERS; i++)
			if (e->vx[i])
				libusb_free_transfer(e->vx[i]);
		for (i = 0; i < AUD_XFERS; i++)
			if (e->ax[i])
				libusb_free_transfer(e->ax[i]);
	} else {
		/* still owned by libusb: leaking beats a use-after-free */
		fprintf(stderr, "gvstream: %d transfers did not finish\n", e->active_xfers);
	}
	memset(e->vx, 0, sizeof(e->vx));
	memset(e->ax, 0, sizeof(e->ax));
	e->active_xfers = 0;
	if (!atomic_load(&e->device_gone))
		gvusb2_video_stop(&e->gv);
	gvusb2_close(&e->gv);
}

/* ---- picture controls ----------------------------------------------------------- */

static void read_picture(gvs_engine *e)
{
	int v[GVS_PIC_COUNT];

	if (gvusb2_picture_get(&e->gv, &v[0], &v[1], &v[2], &v[3], &v[4]) < 0)
		return;
	pthread_mutex_lock(&e->pic_lock);
	memcpy(e->pic_cur, v, sizeof(v));
	e->pic_valid = 1;
	pthread_mutex_unlock(&e->pic_lock);
}

/* HDELAY: reg 0x07 bits 3:2 hold bits 9:8, reg 0x0a bits 7:0 */
static int write_hdelay(gvs_engine *e, int hdelay)
{
	uint8_t v;
	int ret;

	if ((ret = gvusb2_i2c_read(&e->gv, 0x07, &v)) < 0 ||
	    (ret = gvusb2_i2c_write(&e->gv, 0x07,
				    (uint8_t)((v & ~0x0c) | (((hdelay >> 8) & 3) << 2)))) < 0)
		return ret;
	return gvusb2_i2c_write(&e->gv, 0x0a, (uint8_t)(hdelay & 0xff));
}

static void apply_picture(gvs_engine *e)
{
	int vals[GVS_PIC_COUNT], hdelay, k;
	unsigned mask;

	pthread_mutex_lock(&e->pic_lock);
	mask = e->pic_mask;
	e->pic_mask = 0;
	memcpy(vals, e->pic_pending, sizeof(vals));
	hdelay = e->hdelay_pending;
	pthread_mutex_unlock(&e->pic_lock);
	if (!mask)
		return;

	for (k = 0; k < GVS_PIC_COUNT; k++)
		if (mask & (1u << k))
			gvusb2_picture_set(&e->gv, pic_names[k], vals[k]);
	if (mask & HDELAY_BIT) {
		e->gv.hdelay = hdelay;
		write_hdelay(e, hdelay);
	}
	if (mask & AUDIO_BIT)
		gvusb2_audio_enable(&e->gv);
	if (mask & (HDELAY_BIT - 1))
		read_picture(e);
}

void gvs_set_picture(gvs_engine *e, int which, int value)
{
	if (which < 0 || which >= GVS_PIC_COUNT ||
	    value < pic_min[which] || value > pic_max[which])
		return;
	pthread_mutex_lock(&e->pic_lock);
	e->pic_pending[which] = value;
	e->pic_mask |= 1u << which;
	pthread_mutex_unlock(&e->pic_lock);
}

void gvs_set_hdelay(gvs_engine *e, int hdelay)
{
	if (hdelay < GVS_HDELAY_MIN || hdelay > GVS_HDELAY_MAX)
		return;
	pthread_mutex_lock(&e->pic_lock);
	e->hdelay_pending = hdelay;
	e->pic_mask |= HDELAY_BIT;
	pthread_mutex_unlock(&e->pic_lock);
}

void gvs_audio_reenable(gvs_engine *e)
{
	pthread_mutex_lock(&e->pic_lock);
	e->pic_mask |= AUDIO_BIT;
	pthread_mutex_unlock(&e->pic_lock);
}

int gvs_get_picture(gvs_engine *e, int vals[GVS_PIC_COUNT])
{
	int ok;

	pthread_mutex_lock(&e->pic_lock);
	ok = e->pic_valid;
	if (ok)
		memcpy(vals, e->pic_cur, sizeof(e->pic_cur));
	pthread_mutex_unlock(&e->pic_lock);
	return ok ? 0 : -1;
}

/* ---- event thread ----------------------------------------------------------------- */

static void *event_thread(void *arg)
{
	gvs_engine *e = arg;
	uint64_t last_status = 0;

	while (!atomic_load(&e->stop_req) && !e->usb_stop) {
		struct timeval tv = { 0, 50000 };
		uint64_t now;
		int ret;

		ret = libusb_handle_events_timeout_completed(e->gv.ctx, &tv, NULL);
		if (ret < 0 && ret != LIBUSB_ERROR_INTERRUPTED) {
			fprintf(stderr, "gvstream: usb event loop: %s\n", libusb_strerror(ret));
			break;
		}
		if (e->usb_stop)
			break;
		apply_picture(e);
		feed_watchdog(e);
		timeline_fill(e);

		now = now_ns();
		if (now - last_status >= STATUS_INTERVAL_NS) {
			uint8_t s;

			last_status = now;
			ret = gvusb2_video_status(&e->gv, &s);
			if (ret == 0) {
				atomic_store(&e->signal, (s & 0x80) ? 0 : 1);
				atomic_store(&e->dec_status, s);
			}
			else if (ret == LIBUSB_ERROR_NO_DEVICE)
				device_lost(e);
		}
	}
	teardown(e);
	atomic_store(&e->signal, -1);
	atomic_store(&e->running, 0);
	return NULL;
}

/* ---- start / stop ------------------------------------------------------------------ */

int gvs_start(gvs_engine *e, const struct gvs_config *cfg, char *err, size_t errlen)
{
	enum gvusb2_std std = cfg->std == GVS_STD_PAL ? GVUSB2_STD_PAL : GVUSB2_STD_NTSC;
	enum gvusb2_input in = cfg->input == GVS_INPUT_SVIDEO ?
		GVUSB2_INPUT_SVIDEO : GVUSB2_INPUT_COMPOSITE;
	size_t k;
	int ret;

	gvs_stop(e);
	if (err && errlen)
		err[0] = '\0';

	/* parser and timeline */
	e->height = std == GVUSB2_STD_PAL ? 576 : 480;
	e->field_lines = e->height / 2;
	e->field_bytes = (size_t)e->field_lines * LINE_BYTES;
	e->frame_bytes = (size_t)e->height * LINE_BYTES;
	e->period_us = std == GVUSB2_STD_PAL ? 40000.0 : 1001000.0 / 30.0;
	e->in_sync = e->field = e->field_short = 0;
	e->have[0] = e->have[1] = 0;
	e->field_pos = 0;
	e->counter = 0;
	e->counter_valid = 0;
	e->uframes = e->frame_ts = e->t0 = 0;
	e->have_t0 = 0;
	e->frames_out = 0;
	e->usb_stop = 0;
	e->active_xfers = 0;
	for (k = 0; k < e->frame_bytes; k += 2) {	/* black, not green */
		e->frame[k] = 0x80;
		e->frame[k + 1] = 0x10;
	}
	e->st_frames = e->st_duplicated = e->st_filled = e->st_dropped_rate = 0;
	e->st_short_fields = e->st_lost_fields = e->st_seq_errors = e->st_iso_errors = 0;
	atomic_store(&e->stop_req, 0);
	atomic_store(&e->device_gone, 0);
	atomic_store(&e->signal, -1);
	atomic_store(&e->audio_source, GVS_AUDIO_NONE);
	atomic_store(&e->dec_status, -1);
	e->dregs_valid = 0;
	pthread_mutex_lock(&e->prev_lock);
	e->prev_seq = 0;
	pthread_mutex_unlock(&e->prev_lock);

	pthread_mutex_lock(&e->pic_lock);
	e->pic_mask = 0;
	e->pic_valid = 0;
	pthread_mutex_unlock(&e->pic_lock);

	if (gvusb2_open(&e->gv) < 0) {
		set_err(err, errlen, "%s", "No GV-USB2 found. Plug it in and it will be picked up automatically.");
		return GVS_ERR_NODEV;
	}
	e->gv.hdelay = (cfg->hdelay >= GVS_HDELAY_MIN && cfg->hdelay <= GVS_HDELAY_MAX) ?
		cfg->hdelay : GVS_HDELAY_DEFAULT;

	ret = gvusb2_video_init(&e->gv, std, in);
	if (ret == 0) {
		atomic_store(&e->audio_source, GVS_AUDIO_USB);
		if (gvusb2_audio_init(&e->gv) < 0) {
			/* the system's audio driver has the interface: power the
			 * ADC up anyway and let the app read the system input */
			atomic_store(&e->audio_source, GVS_AUDIO_SYSTEM);
			ret = gvusb2_audio_enable(&e->gv);
		}
	}
	if (ret < 0) {
		int busy = ret == LIBUSB_ERROR_ACCESS || ret == LIBUSB_ERROR_BUSY;

		if (busy)
			set_err(err, errlen, "%s", "The GV-USB2 is in use by another program "
				"(is gvcap running?). Quit it and capture will start.");
		else
			set_err(err, errlen, "Could not set up the GV-USB2: %s",
				libusb_strerror(ret));
		gvusb2_close(&e->gv);
		return busy ? GVS_ERR_BUSY : GVS_ERR_INIT;
	}
	read_picture(e);
	{
		int r;

		e->dregs_valid = 1;
		for (r = 0; r < GVS_DECODER_REGS; r++)
			if (gvusb2_i2c_read(&e->gv, (uint8_t)r, &e->dregs[r]) < 0) {
				e->dregs_valid = 0;
				break;
			}
	}

	if ((ret = gvusb2_video_start(&e->gv)) < 0 ||
	    (ret = start_iso(e, e->vx, VID_XFERS, GVUSB2_VIDEO_EP, VID_PKTS,
			     GVUSB2_VIDEO_MAXPKT, video_cb)) < 0 ||
	    (atomic_load(&e->audio_source) == GVS_AUDIO_USB &&
	     (ret = start_iso(e, e->ax, AUD_XFERS, GVUSB2_AUDIO_EP, AUD_PKTS,
			      GVUSB2_AUDIO_MAXPKT, audio_cb)) < 0)) {
		set_err(err, errlen, "Could not start streaming: %s", libusb_strerror(ret));
		teardown(e);
		return GVS_ERR_INIT;
	}

	atomic_store(&e->running, 1);
	if (pthread_create(&e->thread, NULL, event_thread, e) != 0) {
		atomic_store(&e->running, 0);
		set_err(err, errlen, "%s", "Could not start the capture thread");
		teardown(e);
		return GVS_ERR_INIT;
	}
	e->started = 1;
	return GVS_OK;
}

void gvs_stop(gvs_engine *e)
{
	if (!e->started)
		return;
	gvs_record_stop(e);
	atomic_store(&e->stop_req, 1);
	pthread_join(e->thread, NULL);
	e->started = 0;
	atomic_store(&e->running, 0);
}

void gvs_get_stats(gvs_engine *e, struct gvs_stats *st)
{
	memset(st, 0, sizeof(*st));
	st->running = atomic_load(&e->running);
	st->device_gone = atomic_load(&e->device_gone);
	st->signal = atomic_load(&e->signal);
	st->audio_source = atomic_load(&e->audio_source);
	st->decoder_status = atomic_load(&e->dec_status);
	st->frame_log_overflow = e->flog_overflow;
	st->frames = e->st_frames;
	st->duplicated = e->st_duplicated;
	st->filled = e->st_filled;
	st->dropped_rate = e->st_dropped_rate;
	st->short_fields = e->st_short_fields;
	st->lost_fields = e->st_lost_fields;
	st->seq_errors = e->st_seq_errors;
	st->iso_errors = e->st_iso_errors;
	st->recording = atomic_load(&e->rec_state);
	st->rec_error = atomic_load(&e->rec_error);
	st->rec_frames = e->rec_frames;
	st->rec_stalled = e->rec_stalled;
	st->rec_audio_samples = e->rec_audio_bytes / 4;
	st->rec_audio_overruns = e->rec_audio_overruns;
}

int gvs_get_frame_metrics(gvs_engine *e, struct gvs_frame_metrics *m)
{
	int ok;

	pthread_mutex_lock(&e->prev_lock);
	ok = e->prev_seq != 0;
	if (ok)
		*m = e->prev_m;
	pthread_mutex_unlock(&e->prev_lock);
	return ok ? 0 : -1;
}

float gvs_audio_rms(gvs_engine *e)
{
	uint64_t sq = atomic_exchange(&e->aud_sumsq, 0);
	uint64_t n = atomic_exchange(&e->aud_count, 0);

	if (n == 0)
		return 0.0f;
	return (float)(sqrt((double)sq * 256.0 / (double)n) / 32768.0);
}

int gvs_get_decoder_regs(gvs_engine *e, uint8_t regs[GVS_DECODER_REGS])
{
	if (!e->dregs_valid)
		return -1;
	memcpy(regs, e->dregs, GVS_DECODER_REGS);
	return 0;
}

/* ---- preview ------------------------------------------------------------------------ */

const uint8_t *gvs_preview_acquire(gvs_engine *e, uint64_t *seq, int *height)
{
	pthread_mutex_lock(&e->prev_lock);
	*seq = e->prev_seq;
	*height = e->prev_height;
	return e->prev_seq ? e->prev : NULL;
}

void gvs_preview_release(gvs_engine *e)
{
	pthread_mutex_unlock(&e->prev_lock);
}
