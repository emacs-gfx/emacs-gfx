/* egfx_audio.c --- Zero-dependency OS-native audio stream & 32-voice mixer  -*- c-file-style: "linux" -*-

   Cross-platform stereo int16 PCM playback using OS-native audio APIs:
     - macOS:   AudioToolbox (`AudioQueue`)
     - Windows: WinMM (`waveOut`)
     - Linux:   PulseAudio Simple (`libpulse-simple.so.0` via runtime `dlopen`)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include "egfx_audio.h"

#include <ctype.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)
#  ifndef EGFX_AUDIO_HEADLESS_TEST
#    include <AudioToolbox/AudioToolbox.h>
#  endif
#  include <pthread.h>
typedef pthread_mutex_t egfx_aud_mu_t;
static inline void aud_mu_init (egfx_aud_mu_t *m)    { pthread_mutex_init(m, NULL); }
static inline void aud_mu_destroy (egfx_aud_mu_t *m) { pthread_mutex_destroy(m); }
static inline void aud_mu_lock (egfx_aud_mu_t *m)    { pthread_mutex_lock(m); }
static inline void aud_mu_unlock (egfx_aud_mu_t *m)  { pthread_mutex_unlock(m); }
#elif defined(_WIN32)
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
#  ifndef EGFX_AUDIO_HEADLESS_TEST
#    include <mmsystem.h>
#  endif
typedef CRITICAL_SECTION egfx_aud_mu_t;
static inline void aud_mu_init (egfx_aud_mu_t *m)    { InitializeCriticalSection(m); }
static inline void aud_mu_destroy (egfx_aud_mu_t *m) { DeleteCriticalSection(m); }
static inline void aud_mu_lock (egfx_aud_mu_t *m)    { EnterCriticalSection(m); }
static inline void aud_mu_unlock (egfx_aud_mu_t *m)  { LeaveCriticalSection(m); }
#elif defined(__linux__)
#  ifndef EGFX_AUDIO_HEADLESS_TEST
#    include <dlfcn.h>
#  endif
#  include <pthread.h>
#  include <time.h>
typedef pthread_mutex_t egfx_aud_mu_t;
static inline void aud_mu_init (egfx_aud_mu_t *m)    { pthread_mutex_init(m, NULL); }
static inline void aud_mu_destroy (egfx_aud_mu_t *m) { pthread_mutex_destroy(m); }
static inline void aud_mu_lock (egfx_aud_mu_t *m)    { pthread_mutex_lock(m); }
static inline void aud_mu_unlock (egfx_aud_mu_t *m)  { pthread_mutex_unlock(m); }
#else
#  include <pthread.h>
typedef pthread_mutex_t egfx_aud_mu_t;
static inline void aud_mu_init (egfx_aud_mu_t *m)    { pthread_mutex_init(m, NULL); }
static inline void aud_mu_destroy (egfx_aud_mu_t *m) { pthread_mutex_destroy(m); }
static inline void aud_mu_lock (egfx_aud_mu_t *m)    { pthread_mutex_lock(m); }
static inline void aud_mu_unlock (egfx_aud_mu_t *m)  { pthread_mutex_unlock(m); }
#endif

#define AUD_BUF_COUNT    3
#define AUD_CHUNK_FRAMES 512u
#define AUD_RING_FRAMES  8192u
#define AUD_RING_MASK    (AUD_RING_FRAMES - 1u)
#define AUD_MAX_CLIPS    256
#define AUD_MAX_VOICES   32

static atomic_int g_global_mute = 0;

void
egfx_audio_set_global_mute (bool mute)
{
	atomic_store_explicit(&g_global_mute, mute ? 1 : 0, memory_order_release);
}

bool
egfx_audio_get_global_mute (void)
{
	return atomic_load_explicit(&g_global_mute, memory_order_acquire) != 0;
}

static float
clampf_range (float v, float lo, float hi)
{
	if (v < lo) return lo;
	if (v > hi) return hi;
	return v;
}

/* -------------------------------------------------------------------------
   Shared OS-native stereo int16 PCM pull output device
   ------------------------------------------------------------------------- */

typedef void (*aud_pull_fn_t)(void *user, int16_t *out_stereo, uint32_t frame_count);

typedef struct {
	uint32_t sample_rate;
	aud_pull_fn_t pull_fn;
	void *user;
	atomic_int stopping;
	bool ready;
#ifndef EGFX_AUDIO_HEADLESS_TEST
#if defined(__APPLE__)
	AudioQueueRef aq;
	AudioQueueBufferRef bufs[AUD_BUF_COUNT];
#elif defined(_WIN32)
	HWAVEOUT hwo;
	WAVEHDR hdrs[AUD_BUF_COUNT];
	int16_t pcm_bufs[AUD_BUF_COUNT][AUD_CHUNK_FRAMES * 2u];
#elif defined(__linux__)
	void *pa_dl;
	void *pa_simple;
	int (*pa_write)(void *, const void *, size_t, int *);
	void (*pa_free)(void *);
	pthread_t thread;
	bool thread_started;
#endif
#endif
} aud_device_t;

#ifndef EGFX_AUDIO_HEADLESS_TEST
#if defined(__APPLE__)
static void
aud_mac_cb (void *user, AudioQueueRef aq, AudioQueueBufferRef buf)
{
	aud_device_t *d = (aud_device_t *) user;
	if (!d || atomic_load_explicit(&d->stopping, memory_order_acquire))
		return;
	d->pull_fn(d->user, (int16_t *) buf->mAudioData, AUD_CHUNK_FRAMES);
	buf->mAudioDataByteSize = AUD_CHUNK_FRAMES * 2u * sizeof(int16_t);
	AudioQueueEnqueueBuffer(aq, buf, 0, NULL);
}
#elif defined(_WIN32)
static void CALLBACK
aud_w32_cb (HWAVEOUT hwo, UINT msg, DWORD_PTR inst, DWORD_PTR p1, DWORD_PTR p2)
{
	(void) p2;
	if (msg != WOM_DONE)
		return;
	aud_device_t *d = (aud_device_t *) inst;
	WAVEHDR *hdr = (WAVEHDR *) p1;
	if (!d || !hdr || atomic_load_explicit(&d->stopping, memory_order_acquire))
		return;
	d->pull_fn(d->user, (int16_t *) hdr->lpData, AUD_CHUNK_FRAMES);
	waveOutWrite(hwo, hdr, sizeof *hdr);
}
#elif defined(__linux__)
typedef struct {
	int format;
	uint32_t rate;
	uint8_t channels;
} aud_pa_spec_t;

typedef struct {
	uint32_t maxlength;
	uint32_t tlength;
	uint32_t prebuf;
	uint32_t minreq;
	uint32_t fragsize;
} aud_pa_attr_t;

static void *
aud_lx_thread (void *raw)
{
	aud_device_t *d = (aud_device_t *) raw;
	int16_t chunk[AUD_CHUNK_FRAMES * 2u];
	while (!atomic_load_explicit(&d->stopping, memory_order_acquire)) {
		d->pull_fn(d->user, chunk, AUD_CHUNK_FRAMES);
		int err = 0;
		if (d->pa_write(d->pa_simple, chunk, sizeof chunk, &err) < 0)
			break;
	}
	return NULL;
}
#endif
#endif /* !EGFX_AUDIO_HEADLESS_TEST */

static bool
aud_device_open (aud_device_t *d, uint32_t sample_rate,
                 aud_pull_fn_t pull_fn, void *user, const char *client_name)
{
	memset(d, 0, sizeof *d);
	if (sample_rate < 8000u || sample_rate > 192000u)
		sample_rate = 48000u;
	d->sample_rate = sample_rate;
	d->pull_fn = pull_fn;
	d->user = user;
	atomic_init(&d->stopping, 0);
	(void) client_name;

#ifdef EGFX_AUDIO_HEADLESS_TEST
	d->ready = true;
	return true;
#elif defined(__APPLE__)
	AudioStreamBasicDescription fmt;
	memset(&fmt, 0, sizeof fmt);
	fmt.mSampleRate = (Float64) sample_rate;
	fmt.mFormatID = kAudioFormatLinearPCM;
	fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
	fmt.mBitsPerChannel = 16;
	fmt.mChannelsPerFrame = 2;
	fmt.mFramesPerPacket = 1;
	fmt.mBytesPerFrame = 4;
	fmt.mBytesPerPacket = 4;

	if (AudioQueueNewOutput(&fmt, aud_mac_cb, d, NULL, NULL, 0, &d->aq) == noErr && d->aq) {
		UInt32 bytes = AUD_CHUNK_FRAMES * 2u * sizeof(int16_t);
		bool ok = true;
		for (int i = 0; i < AUD_BUF_COUNT; i++) {
			if (AudioQueueAllocateBuffer(d->aq, bytes, &d->bufs[i]) != noErr) {
				ok = false;
				break;
			}
			memset(d->bufs[i]->mAudioData, 0, bytes);
			d->bufs[i]->mAudioDataByteSize = bytes;
			AudioQueueEnqueueBuffer(d->aq, d->bufs[i], 0, NULL);
		}
		if (ok && AudioQueueStart(d->aq, NULL) == noErr) {
			d->ready = true;
		} else {
			AudioQueueDispose(d->aq, true);
			d->aq = NULL;
		}
	}
#elif defined(_WIN32)
	WAVEFORMATEX wf;
	memset(&wf, 0, sizeof wf);
	wf.wFormatTag = WAVE_FORMAT_PCM;
	wf.nChannels = 2;
	wf.nSamplesPerSec = sample_rate;
	wf.wBitsPerSample = 16;
	wf.nBlockAlign = 4;
	wf.nAvgBytesPerSec = sample_rate * 4u;
	if (waveOutOpen(&d->hwo, WAVE_MAPPER, &wf, (DWORD_PTR) aud_w32_cb,
	                (DWORD_PTR) d, CALLBACK_FUNCTION) == MMSYSERR_NOERROR) {
		DWORD bytes = AUD_CHUNK_FRAMES * 2u * sizeof(int16_t);
		bool ok = true;
		for (int i = 0; i < AUD_BUF_COUNT; i++) {
			d->hdrs[i].lpData = (LPSTR) d->pcm_bufs[i];
			d->hdrs[i].dwBufferLength = bytes;
			if (waveOutPrepareHeader(d->hwo, &d->hdrs[i], sizeof d->hdrs[i]) != MMSYSERR_NOERROR
			    || waveOutWrite(d->hwo, &d->hdrs[i], sizeof d->hdrs[i]) != MMSYSERR_NOERROR) {
				ok = false;
				break;
			}
		}
		if (ok) {
			d->ready = true;
		} else {
			waveOutReset(d->hwo);
			waveOutClose(d->hwo);
			d->hwo = NULL;
		}
	}
#elif defined(__linux__)
	d->pa_dl = dlopen("libpulse-simple.so.0", RTLD_LAZY | RTLD_LOCAL);
	if (d->pa_dl) {
		typedef void *(*pa_new_fn)(const char *, const char *, int, const char *,
		                           const char *, const aud_pa_spec_t *,
		                           const void *, const aud_pa_attr_t *, int *);
		pa_new_fn fn_new = NULL;
		*(void **) (&fn_new) = dlsym(d->pa_dl, "pa_simple_new");
		*(void **) (&d->pa_write) = dlsym(d->pa_dl, "pa_simple_write");
		*(void **) (&d->pa_free) = dlsym(d->pa_dl, "pa_simple_free");
		if (fn_new && d->pa_write && d->pa_free) {
			aud_pa_spec_t ss = { 3 /* PA_SAMPLE_S16LE */, sample_rate, 2 };
			aud_pa_attr_t ba = {
				(uint32_t) -1, AUD_CHUNK_FRAMES * 4u * 4u,
				(uint32_t) -1, (uint32_t) -1, (uint32_t) -1
			};
			int err = 0;
			d->pa_simple = fn_new(NULL, client_name ? client_name : "egfx-audio",
			                      1 /* PA_STREAM_PLAYBACK */, NULL, "game",
			                      &ss, NULL, &ba, &err);
			if (d->pa_simple
			    && pthread_create(&d->thread, NULL, aud_lx_thread, d) == 0) {
				d->thread_started = true;
				d->ready = true;
			} else if (d->pa_simple) {
				d->pa_free(d->pa_simple);
				d->pa_simple = NULL;
			}
		}
	}
#endif
	return d->ready;
}

static void
aud_device_close (aud_device_t *d)
{
	if (!d)
		return;
	atomic_store_explicit(&d->stopping, 1, memory_order_release);
#ifdef EGFX_AUDIO_HEADLESS_TEST
	d->ready = false;
	return;
#elif defined(__APPLE__)
	if (d->aq) {
		AudioQueueStop(d->aq, true);
		AudioQueueDispose(d->aq, true);
		d->aq = NULL;
	}
#elif defined(_WIN32)
	if (d->hwo) {
		waveOutReset(d->hwo);
		for (int i = 0; i < AUD_BUF_COUNT; i++)
			waveOutUnprepareHeader(d->hwo, &d->hdrs[i], sizeof d->hdrs[i]);
		waveOutClose(d->hwo);
		d->hwo = NULL;
	}
#elif defined(__linux__)
	if (d->thread_started) {
		pthread_join(d->thread, NULL);
		d->thread_started = false;
	}
	if (d->pa_simple && d->pa_free) {
		d->pa_free(d->pa_simple);
		d->pa_simple = NULL;
	}
	if (d->pa_dl) {
		dlclose(d->pa_dl);
		d->pa_dl = NULL;
	}
#endif
	d->ready = false;
}

/* -------------------------------------------------------------------------
   Mode 1: Lock-free SPSC Streaming PCM Sink
   ------------------------------------------------------------------------- */

struct egfx_audio_stream {
	aud_device_t dev;
	int16_t ring[AUD_RING_FRAMES * 2u];
	atomic_uint read_pos;
	atomic_uint write_pos;
	atomic_int muted;
	atomic_int vol_milli;
};

static void
stream_pull_cb (void *user, int16_t *out, uint32_t frame_count)
{
	egfx_audio_stream_t *s = (egfx_audio_stream_t *) user;
	if (!s || !out)
		return;

	uint32_t r = atomic_load_explicit(&s->read_pos, memory_order_relaxed);
	uint32_t w = atomic_load_explicit(&s->write_pos, memory_order_acquire);
	uint32_t avail = w - r;
	uint32_t take = avail < frame_count ? avail : frame_count;

	bool muted = egfx_audio_get_global_mute()
		|| atomic_load_explicit(&s->muted, memory_order_relaxed) != 0;
	int vol_m = atomic_load_explicit(&s->vol_milli, memory_order_relaxed);
	if (vol_m < 0) vol_m = 0;
	if (vol_m > 1000) vol_m = 1000;

	if (muted || vol_m == 0) {
		memset(out, 0, (size_t) frame_count * 2u * sizeof(int16_t));
	} else {
		for (uint32_t i = 0; i < take; i++) {
			uint32_t idx = ((r + i) & AUD_RING_MASK) * 2u;
			int32_t l = s->ring[idx + 0u];
			int32_t rr = s->ring[idx + 1u];
			if (vol_m < 1000) {
				l = (l * vol_m) / 1000;
				rr = (rr * vol_m) / 1000;
			}
			out[i * 2u + 0u] = (int16_t) l;
			out[i * 2u + 1u] = (int16_t) rr;
		}
		if (take < frame_count) {
			memset(out + take * 2u, 0,
			       (size_t) (frame_count - take) * 2u * sizeof(int16_t));
		}
	}
	atomic_store_explicit(&s->read_pos, r + take, memory_order_release);
}

egfx_audio_stream_t *
egfx_audio_stream_create (uint32_t sample_rate)
{
	egfx_audio_stream_t *s = calloc(1, sizeof *s);
	if (!s)
		return NULL;
	atomic_init(&s->read_pos, 0u);
	atomic_init(&s->write_pos, 0u);
	atomic_init(&s->muted, 0);
	atomic_init(&s->vol_milli, 800);
	aud_device_open(&s->dev, sample_rate, stream_pull_cb, s, "egfx-audio-stream");
	return s;
}

void
egfx_audio_stream_destroy (egfx_audio_stream_t *s)
{
	if (!s)
		return;
	aud_device_close(&s->dev);
	free(s);
}

void
egfx_audio_stream_push (egfx_audio_stream_t *s, const int16_t *stereo_frames,
                        size_t frame_count)
{
	if (!s || !stereo_frames || frame_count == 0 || !s->dev.ready)
		return;
	uint32_t w = atomic_load_explicit(&s->write_pos, memory_order_relaxed);
	uint32_t r = atomic_load_explicit(&s->read_pos, memory_order_acquire);
	uint32_t used = w - r;
	uint32_t free_slots = (used < AUD_RING_FRAMES) ? (AUD_RING_FRAMES - used) : 0u;
	uint32_t n = (uint32_t) frame_count;
	if (n > free_slots)
		n = free_slots;
	for (uint32_t i = 0; i < n; i++) {
		uint32_t idx = ((w + i) & AUD_RING_MASK) * 2u;
		s->ring[idx + 0u] = stereo_frames[i * 2u + 0u];
		s->ring[idx + 1u] = stereo_frames[i * 2u + 1u];
	}
	atomic_store_explicit(&s->write_pos, w + n, memory_order_release);
}

void
egfx_audio_stream_clear (egfx_audio_stream_t *s)
{
	if (!s)
		return;
	uint32_t w = atomic_load_explicit(&s->write_pos, memory_order_acquire);
	atomic_store_explicit(&s->read_pos, w, memory_order_release);
}

void
egfx_audio_stream_set_mute (egfx_audio_stream_t *s, bool mute)
{
	if (s)
		atomic_store_explicit(&s->muted, mute ? 1 : 0, memory_order_relaxed);
}

bool
egfx_audio_stream_get_mute (const egfx_audio_stream_t *s)
{
	return s && atomic_load_explicit(&s->muted, memory_order_relaxed) != 0;
}

void
egfx_audio_stream_set_volume (egfx_audio_stream_t *s, float volume)
{
	if (!s)
		return;
	volume = clampf_range(volume, 0.0f, 1.0f);
	atomic_store_explicit(&s->vol_milli, (int) (volume * 1000.0f + 0.5f),
	                      memory_order_relaxed);
}

float
egfx_audio_stream_get_volume (const egfx_audio_stream_t *s)
{
	if (!s)
		return 0.0f;
	return (float) atomic_load_explicit(&s->vol_milli, memory_order_relaxed) / 1000.0f;
}

uint32_t
egfx_audio_stream_sample_rate (const egfx_audio_stream_t *s)
{
	return s ? s->dev.sample_rate : 48000u;
}

bool
egfx_audio_stream_ready (const egfx_audio_stream_t *s)
{
	return s && s->dev.ready;
}

/* -------------------------------------------------------------------------
   Mode 2: 32-Voice Stereo Software Mixer (BGM + SFX + WAV + Tone Synth)
   ------------------------------------------------------------------------- */

typedef struct {
	bool in_use;
	int id;
	int16_t *pcm; /* Stereo interleaved int16 at mixer sample rate */
	size_t frames;
} aud_clip_t;

typedef struct {
	bool active;
	bool is_bgm;
	bool loop;
	int voice_id;
	int clip_slot;
	double pos;
	double rate;
	float gain_l;
	float gain_r;
} aud_voice_t;

struct egfx_audio_mixer {
	aud_device_t dev;
	egfx_aud_mu_t mu;
	aud_clip_t clips[AUD_MAX_CLIPS];
	aud_voice_t voices[AUD_MAX_VOICES];
	int next_clip_id;
	int next_voice_id;
	bool muted;
	float master_vol;
	float bgm_vol;
};

static int16_t
clamp_s16 (int32_t v)
{
	if (v > 32767)  return 32767;
	if (v < -32768) return -32768;
	return (int16_t) v;
}

static void
mixer_pull_cb (void *user, int16_t *out, uint32_t frame_count)
{
	egfx_audio_mixer_t *m = (egfx_audio_mixer_t *) user;
	if (!m || !out)
		return;
	int32_t mix[AUD_CHUNK_FRAMES * 2u];
	uint32_t n = frame_count <= AUD_CHUNK_FRAMES ? frame_count : AUD_CHUNK_FRAMES;
	memset(mix, 0, (size_t) n * 2u * sizeof(int32_t));

	bool global_m = egfx_audio_get_global_mute();
	aud_mu_lock(&m->mu);
	bool silent = global_m || m->muted || m->master_vol <= 0.0001f;
	float master = m->master_vol;
	float bgm_g = m->bgm_vol;

	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		aud_voice_t *vc = &m->voices[v];
		if (!vc->active)
			continue;
		aud_clip_t *cl = &m->clips[vc->clip_slot];
		if (!cl->in_use || !cl->pcm || cl->frames == 0) {
			vc->active = false;
			continue;
		}
		float g_mul = master * (vc->is_bgm ? bgm_g : 1.0f);
		float gl = vc->gain_l * g_mul;
		float gr = vc->gain_r * g_mul;
		double max_pos = (double) cl->frames;

		for (uint32_t i = 0; i < n; i++) {
			if (vc->pos >= max_pos) {
				if (vc->loop) {
					vc->pos = fmod(vc->pos, max_pos);
				} else {
					vc->active = false;
					break;
				}
			}
			if (!silent) {
				size_t idx0 = (size_t) vc->pos;
				size_t idx1 = idx0 + 1u;
				if (idx1 >= cl->frames)
					idx1 = vc->loop ? 0u : (cl->frames - 1u);
				float frac = (float) (vc->pos - (double) idx0);
				float s0l = (float) cl->pcm[idx0 * 2u + 0u];
				float s0r = (float) cl->pcm[idx0 * 2u + 1u];
				float s1l = (float) cl->pcm[idx1 * 2u + 0u];
				float s1r = (float) cl->pcm[idx1 * 2u + 1u];
				float sl = s0l + (s1l - s0l) * frac;
				float sr = s0r + (s1r - s0r) * frac;
				mix[i * 2u + 0u] += (int32_t) (sl * gl);
				mix[i * 2u + 1u] += (int32_t) (sr * gr);
			}
			vc->pos += vc->rate;
		}
	}
	aud_mu_unlock(&m->mu);

	if (silent) {
		memset(out, 0, (size_t) frame_count * 2u * sizeof(int16_t));
	} else {
		for (uint32_t i = 0; i < n * 2u; i++)
			out[i] = clamp_s16(mix[i]);
		if (n < frame_count)
			memset(out + n * 2u, 0, (size_t) (frame_count - n) * 2u * sizeof(int16_t));
	}
}

egfx_audio_mixer_t *
egfx_audio_mixer_create (uint32_t sample_rate)
{
	egfx_audio_mixer_t *m = calloc(1, sizeof *m);
	if (!m)
		return NULL;
	aud_mu_init(&m->mu);
	m->next_clip_id = 1;
	m->next_voice_id = 1;
	m->master_vol = 0.85f;
	m->bgm_vol = 0.70f;
	aud_device_open(&m->dev, sample_rate ? sample_rate : 48000u,
	                mixer_pull_cb, m, "egfx-audio-mixer");
	return m;
}

void
egfx_audio_mixer_destroy (egfx_audio_mixer_t *m)
{
	if (!m)
		return;
	aud_device_close(&m->dev);
	aud_mu_lock(&m->mu);
	for (int i = 0; i < AUD_MAX_CLIPS; i++) {
		free(m->clips[i].pcm);
		m->clips[i].pcm = NULL;
		m->clips[i].in_use = false;
	}
	aud_mu_unlock(&m->mu);
	aud_mu_destroy(&m->mu);
	free(m);
}

static int
mixer_store_stereo (egfx_audio_mixer_t *m, int16_t *stereo_pcm, size_t frames)
{
	if (!m || !stereo_pcm || frames == 0) {
		free(stereo_pcm);
		return 0;
	}
	aud_mu_lock(&m->mu);
	int slot = -1;
	for (int i = 0; i < AUD_MAX_CLIPS; i++) {
		if (!m->clips[i].in_use) {
			slot = i;
			break;
		}
	}
	if (slot < 0) {
		aud_mu_unlock(&m->mu);
		free(stereo_pcm);
		return 0;
	}
	int cid = m->next_clip_id++;
	if (m->next_clip_id <= 0) m->next_clip_id = 1;
	m->clips[slot].in_use = true;
	m->clips[slot].id = cid;
	m->clips[slot].pcm = stereo_pcm;
	m->clips[slot].frames = frames;
	aud_mu_unlock(&m->mu);
	return cid;
}

int
egfx_audio_mixer_load_pcm (egfx_audio_mixer_t *m, const int16_t *samples,
                           size_t frame_count, int channels,
                           uint32_t sample_rate)
{
	if (!m || !samples || frame_count == 0 || (channels != 1 && channels != 2))
		return 0;
	if (sample_rate < 4000u || sample_rate > 192000u)
		sample_rate = m->dev.sample_rate;

	uint32_t dst_rate = m->dev.sample_rate;
	size_t dst_frames = (sample_rate == dst_rate)
		? frame_count
		: (size_t) llround((double) frame_count * ((double) dst_rate / (double) sample_rate));
	if (dst_frames == 0)
		dst_frames = 1;
	if (dst_frames > 60u * 60u * 48000u) /* cap at 1 hour */
		return 0;

	int16_t *dst = malloc(dst_frames * 2u * sizeof(int16_t));
	if (!dst)
		return 0;

	if (sample_rate == dst_rate) {
		if (channels == 2) {
			memcpy(dst, samples, dst_frames * 2u * sizeof(int16_t));
		} else {
			for (size_t i = 0; i < dst_frames; i++) {
				dst[i * 2u + 0u] = samples[i];
				dst[i * 2u + 1u] = samples[i];
			}
		}
	} else {
		double step = (double) sample_rate / (double) dst_rate;
		for (size_t i = 0; i < dst_frames; i++) {
			double sp = (double) i * step;
			size_t i0 = (size_t) sp;
			if (i0 >= frame_count) i0 = frame_count - 1u;
			size_t i1 = (i0 + 1u < frame_count) ? (i0 + 1u) : i0;
			float f = (float) (sp - (double) i0);
			if (channels == 1) {
				float v = (float) samples[i0] + ((float) samples[i1] - (float) samples[i0]) * f;
				int16_t s16 = clamp_s16((int32_t) lrintf(v));
				dst[i * 2u + 0u] = s16;
				dst[i * 2u + 1u] = s16;
			} else {
				float l = (float) samples[i0 * 2u + 0u]
					+ ((float) samples[i1 * 2u + 0u] - (float) samples[i0 * 2u + 0u]) * f;
				float r = (float) samples[i0 * 2u + 1u]
					+ ((float) samples[i1 * 2u + 1u] - (float) samples[i0 * 2u + 1u]) * f;
				dst[i * 2u + 0u] = clamp_s16((int32_t) lrintf(l));
				dst[i * 2u + 1u] = clamp_s16((int32_t) lrintf(r));
			}
		}
	}
	return mixer_store_stereo(m, dst, dst_frames);
}

static uint16_t
rd_u16_le (const uint8_t *p)
{
	return (uint16_t) ((uint16_t) p[0] | ((uint16_t) p[1] << 8));
}

static uint32_t
rd_u32_le (const uint8_t *p)
{
	return (uint32_t) p[0]
		| ((uint32_t) p[1] << 8)
		| ((uint32_t) p[2] << 16)
		| ((uint32_t) p[3] << 24);
}

static void
set_err (char *buf, size_t cap, const char *msg)
{
	if (buf && cap > 0 && msg)
		snprintf(buf, cap, "%s", msg);
}

static FILE *
aud_fopen_utf8 (const char *path)
{
#ifdef _WIN32
	int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	if (wlen <= 0) return fopen(path, "rb");
	wchar_t *wp = malloc((size_t) wlen * sizeof(wchar_t));
	if (!wp) return fopen(path, "rb");
	MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen);
	FILE *fp = _wfopen(wp, L"rb");
	free(wp);
	return fp;
#else
	return fopen(path, "rb");
#endif
}

/* Forward declaration satisfied by vendored stb_vorbis.c at bottom of TU. */
extern int stb_vorbis_decode_memory (const unsigned char *mem, int len,
                                     int *channels, int *sample_rate,
                                     short **output);

static uint8_t *
aud_read_file_bytes (const char *path, size_t min_size, size_t max_size,
                     size_t *out_len, char *err_buf, size_t err_cap)
{
	if (!path || !path[0]) {
		set_err(err_buf, err_cap, "Invalid audio file path");
		return NULL;
	}
	FILE *fp = aud_fopen_utf8(path);
	if (!fp) {
		set_err(err_buf, err_cap, "Cannot open audio file");
		return NULL;
	}
	if (fseek(fp, 0, SEEK_END) != 0) {
		fclose(fp);
		set_err(err_buf, err_cap, "Cannot seek audio file");
		return NULL;
	}
	long fsz = ftell(fp);
	if (fsz < (long) min_size || (size_t) fsz > max_size) {
		fclose(fp);
		set_err(err_buf, err_cap, "Audio file empty or too large");
		return NULL;
	}
	rewind(fp);
	uint8_t *raw = malloc((size_t) fsz);
	if (!raw) {
		fclose(fp);
		set_err(err_buf, err_cap, "Out of memory reading audio file");
		return NULL;
	}
	if (fread(raw, 1, (size_t) fsz, fp) != (size_t) fsz) {
		free(raw);
		fclose(fp);
		set_err(err_buf, err_cap, "Short read on audio file");
		return NULL;
	}
	fclose(fp);
	*out_len = (size_t) fsz;
	return raw;
}

static bool
aud_has_ext_ci (const char *path, const char *ext)
{
	if (!path || !ext)
		return false;
	size_t plen = strlen(path);
	size_t elen = strlen(ext);
	if (plen < elen)
		return false;
	const char *tail = path + (plen - elen);
	for (size_t i = 0; i < elen; i++) {
		if (tolower((unsigned char) tail[i]) != tolower((unsigned char) ext[i]))
			return false;
	}
	return true;
}

static int
mixer_load_wav_mem (egfx_audio_mixer_t *m, const uint8_t *raw, size_t n,
                    char *err_buf, size_t err_cap)
{
	if (n < 44 || memcmp(raw, "RIFF", 4) != 0 || memcmp(raw + 8, "WAVE", 4) != 0) {
		set_err(err_buf, err_cap, "Not a RIFF WAVE file");
		return 0;
	}

	uint16_t audio_fmt = 0, channels = 0, bits = 0;
	uint32_t srate = 0;
	const uint8_t *data_ptr = NULL;
	size_t data_len = 0;

	size_t off = 12;
	while (off + 8 <= n) {
		uint32_t csz = rd_u32_le(raw + off + 4);
		if (off + 8 + csz > n)
			csz = (uint32_t) (n - (off + 8));
		if (memcmp(raw + off, "fmt ", 4) == 0 && csz >= 16) {
			audio_fmt = rd_u16_le(raw + off + 8);
			channels  = rd_u16_le(raw + off + 10);
			srate     = rd_u32_le(raw + off + 12);
			bits      = rd_u16_le(raw + off + 22);
		} else if (memcmp(raw + off, "data", 4) == 0) {
			data_ptr = raw + off + 8;
			data_len = csz;
		}
		off += 8u + csz + (csz & 1u);
	}

	if (!data_ptr || data_len == 0 || audio_fmt != 1
	    || (channels != 1 && channels != 2) || (bits != 8 && bits != 16)) {
		set_err(err_buf, err_cap, "Unsupported WAV format (need PCM 8/16-bit mono/stereo)");
		return 0;
	}

	size_t bytes_per_frame = (size_t) channels * (size_t) (bits / 8);
	size_t frames = data_len / bytes_per_frame;
	int cid = 0;
	if (bits == 16) {
		int16_t *pcm = malloc(frames * (size_t) channels * sizeof(int16_t));
		if (pcm) {
			for (size_t i = 0; i < frames * (size_t) channels; i++)
				pcm[i] = (int16_t) rd_u16_le(data_ptr + i * 2u);
			cid = egfx_audio_mixer_load_pcm(m, pcm, frames, channels, srate);
			free(pcm);
		}
	} else {
		int16_t *pcm = malloc(frames * (size_t) channels * sizeof(int16_t));
		if (pcm) {
			for (size_t i = 0; i < frames * (size_t) channels; i++)
				pcm[i] = (int16_t) (((int) data_ptr[i] - 128) << 8);
			cid = egfx_audio_mixer_load_pcm(m, pcm, frames, channels, srate);
			free(pcm);
		}
	}
	if (cid == 0)
		set_err(err_buf, err_cap, "Audio clip bank full");
	return cid;
}

static int
mixer_load_ogg_mem (egfx_audio_mixer_t *m, const uint8_t *raw, size_t n,
                    char *err_buf, size_t err_cap)
{
	if (n < 4 || memcmp(raw, "OggS", 4) != 0) {
		set_err(err_buf, err_cap, "Not an OggS Vorbis file");
		return 0;
	}
	if (n > (size_t) INT_MAX) {
		set_err(err_buf, err_cap, "OGG file too large");
		return 0;
	}

	int channels = 0;
	int srate = 0;
	short *pcm = NULL;
	int frames = stb_vorbis_decode_memory(raw, (int) n, &channels, &srate, &pcm);
	if (frames <= 0 || !pcm || channels <= 0 || srate <= 0) {
		free(pcm);
		set_err(err_buf, err_cap, "Failed to decode OGG/Vorbis stream");
		return 0;
	}

	int cid = 0;
	if (channels == 1 || channels == 2) {
		cid = egfx_audio_mixer_load_pcm(m, (const int16_t *) pcm, (size_t) frames,
		                                channels, (uint32_t) srate);
	} else {
		/* Downmix multi-channel Vorbis (>2 ch) to front stereo L/R. */
		int16_t *stereo = malloc((size_t) frames * 2u * sizeof(int16_t));
		if (stereo) {
			for (size_t i = 0; i < (size_t) frames; i++) {
				stereo[i * 2u + 0u] = (int16_t) pcm[i * (size_t) channels + 0u];
				stereo[i * 2u + 1u] = (int16_t) pcm[i * (size_t) channels + 1u];
			}
			cid = egfx_audio_mixer_load_pcm(m, stereo, (size_t) frames, 2, (uint32_t) srate);
			free(stereo);
		}
	}
	free(pcm);
	if (cid == 0)
		set_err(err_buf, err_cap, "Audio clip bank full");
	return cid;
}

int
egfx_audio_mixer_load_wav (egfx_audio_mixer_t *m, const char *path,
                           char *err_buf, size_t err_cap)
{
	if (!m || !path || !path[0]) {
		set_err(err_buf, err_cap, "Invalid WAV path");
		return 0;
	}
	size_t n = 0;
	uint8_t *raw = aud_read_file_bytes(path, 44u, 128u * 1024u * 1024u, &n, err_buf, err_cap);
	if (!raw)
		return 0;
	int cid = mixer_load_wav_mem(m, raw, n, err_buf, err_cap);
	free(raw);
	return cid;
}

int
egfx_audio_mixer_load_ogg (egfx_audio_mixer_t *m, const char *path,
                           char *err_buf, size_t err_cap)
{
	if (!m || !path || !path[0]) {
		set_err(err_buf, err_cap, "Invalid OGG path");
		return 0;
	}
	size_t n = 0;
	uint8_t *raw = aud_read_file_bytes(path, 4u, 128u * 1024u * 1024u, &n, err_buf, err_cap);
	if (!raw)
		return 0;
	int cid = mixer_load_ogg_mem(m, raw, n, err_buf, err_cap);
	free(raw);
	return cid;
}

int
egfx_audio_mixer_load_file (egfx_audio_mixer_t *m, const char *path,
                            char *err_buf, size_t err_cap)
{
	if (!m || !path || !path[0]) {
		set_err(err_buf, err_cap, "Invalid audio file path");
		return 0;
	}
	size_t n = 0;
	uint8_t *raw = aud_read_file_bytes(path, 4u, 128u * 1024u * 1024u, &n, err_buf, err_cap);
	if (!raw)
		return 0;

	int cid = 0;
	if (n >= 12u && memcmp(raw, "RIFF", 4) == 0 && memcmp(raw + 8, "WAVE", 4) == 0) {
		cid = mixer_load_wav_mem(m, raw, n, err_buf, err_cap);
	} else if (n >= 4u && memcmp(raw, "OggS", 4) == 0) {
		cid = mixer_load_ogg_mem(m, raw, n, err_buf, err_cap);
	} else if (aud_has_ext_ci(path, ".ogg") || aud_has_ext_ci(path, ".oga")) {
		cid = mixer_load_ogg_mem(m, raw, n, err_buf, err_cap);
	} else if (aud_has_ext_ci(path, ".wav")) {
		cid = mixer_load_wav_mem(m, raw, n, err_buf, err_cap);
	} else {
		set_err(err_buf, err_cap, "Unsupported audio format (expected WAV or OGG/Vorbis)");
	}
	free(raw);
	return cid;
}

int
egfx_audio_mixer_make_tone (egfx_audio_mixer_t *m, egfx_audio_wave_t wave,
                            float freq_hz, float duration_sec, float volume)
{
	if (!m)
		return 0;
	freq_hz = clampf_range(freq_hz, 20.0f, 16000.0f);
	duration_sec = clampf_range(duration_sec, 0.01f, 10.0f);
	volume = clampf_range(volume, 0.0f, 1.0f);

	uint32_t sr = m->dev.sample_rate;
	size_t frames = (size_t) llround((double) sr * (double) duration_sec);
	if (frames < 16) frames = 16;
	int16_t *dst = malloc(frames * 2u * sizeof(int16_t));
	if (!dst)
		return 0;

	uint32_t rng = 0x12345678u;
	double phase = 0.0;
	double step = (double) freq_hz / (double) sr;
	size_t atk = (size_t) (sr * 0.005);
	size_t rel = (size_t) (sr * 0.025);
	if (atk > frames / 4u) atk = frames / 4u;
	if (rel > frames / 2u) rel = frames / 2u;

	for (size_t i = 0; i < frames; i++) {
		double s = 0.0;
		switch (wave) {
		case EGFX_AUDIO_WAVE_SQUARE:
			s = (phase < 0.5) ? 0.85 : -0.85;
			break;
		case EGFX_AUDIO_WAVE_TRIANGLE:
			s = 4.0 * fabs(phase - 0.5) - 1.0;
			break;
		case EGFX_AUDIO_WAVE_SAW:
			s = 2.0 * phase - 1.0;
			break;
		case EGFX_AUDIO_WAVE_NOISE:
			rng = rng * 1664525u + 1013904223u;
			s = ((double) ((int32_t) (rng >> 16) - 32768)) / 32768.0;
			break;
		case EGFX_AUDIO_WAVE_SINE:
		default:
			s = sin(phase * 6.283185307179586);
			break;
		}
		double env = 1.0;
		if (atk > 0 && i < atk)
			env = (double) i / (double) atk;
		else if (rel > 0 && i + rel > frames)
			env = (double) (frames - i) / (double) rel;
		int16_t v = clamp_s16((int32_t) llround(s * env * (double) volume * 28000.0));
		dst[i * 2u + 0u] = v;
		dst[i * 2u + 1u] = v;
		phase += step;
		if (phase >= 1.0)
			phase -= floor(phase);
	}
	return mixer_store_stereo(m, dst, frames);
}

bool
egfx_audio_mixer_unload (egfx_audio_mixer_t *m, int clip_id)
{
	if (!m || clip_id <= 0)
		return false;
	aud_mu_lock(&m->mu);
	int slot = -1;
	for (int i = 0; i < AUD_MAX_CLIPS; i++) {
		if (m->clips[i].in_use && m->clips[i].id == clip_id) {
			slot = i;
			break;
		}
	}
	if (slot < 0) {
		aud_mu_unlock(&m->mu);
		return false;
	}
	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		if (m->voices[v].active && m->voices[v].clip_slot == slot)
			m->voices[v].active = false;
	}
	free(m->clips[slot].pcm);
	m->clips[slot].pcm = NULL;
	m->clips[slot].frames = 0;
	m->clips[slot].id = 0;
	m->clips[slot].in_use = false;
	aud_mu_unlock(&m->mu);
	return true;
}

static int
mixer_play_internal (egfx_audio_mixer_t *m, int clip_id,
                     float volume, float pan, float rate, bool loop, bool is_bgm)
{
	if (!m || clip_id <= 0)
		return 0;
	volume = clampf_range(volume, 0.0f, 2.0f);
	pan = clampf_range(pan, -1.0f, 1.0f);
	rate = clampf_range(rate, 0.25f, 4.0f);

	aud_mu_lock(&m->mu);
	int cslot = -1;
	for (int i = 0; i < AUD_MAX_CLIPS; i++) {
		if (m->clips[i].in_use && m->clips[i].id == clip_id) {
			cslot = i;
			break;
		}
	}
	if (cslot < 0) {
		aud_mu_unlock(&m->mu);
		return 0;
	}

	if (is_bgm) {
		for (int v = 0; v < AUD_MAX_VOICES; v++) {
			if (m->voices[v].active && m->voices[v].is_bgm)
				m->voices[v].active = false;
		}
	}

	int vslot = -1;
	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		if (!m->voices[v].active) {
			vslot = v;
			break;
		}
	}
	if (vslot < 0) {
		/* Steal oldest non-BGM voice */
		int oldest_id = 0x7fffffff;
		for (int v = 0; v < AUD_MAX_VOICES; v++) {
			if (!m->voices[v].is_bgm && m->voices[v].voice_id < oldest_id) {
				oldest_id = m->voices[v].voice_id;
				vslot = v;
			}
		}
	}
	if (vslot < 0) {
		aud_mu_unlock(&m->mu);
		return 0;
	}

	int vid = m->next_voice_id++;
	if (m->next_voice_id <= 0) m->next_voice_id = 1;
	float angle = (pan + 1.0f) * 0.78539816339f; /* 0..pi/2 equal-power pan */
	m->voices[vslot].active = true;
	m->voices[vslot].is_bgm = is_bgm;
	m->voices[vslot].loop = loop;
	m->voices[vslot].voice_id = vid;
	m->voices[vslot].clip_slot = cslot;
	m->voices[vslot].pos = 0.0;
	m->voices[vslot].rate = (double) rate;
	m->voices[vslot].gain_l = volume * cosf(angle) * 1.41421356f;
	m->voices[vslot].gain_r = volume * sinf(angle) * 1.41421356f;
	aud_mu_unlock(&m->mu);
	return vid;
}

int
egfx_audio_mixer_play (egfx_audio_mixer_t *m, int clip_id,
                       float volume, float pan, float rate, bool loop)
{
	return mixer_play_internal(m, clip_id, volume, pan, rate, loop, false);
}

int
egfx_audio_mixer_play_bgm (egfx_audio_mixer_t *m, int clip_id,
                           float volume, bool loop)
{
	return mixer_play_internal(m, clip_id, volume, 0.0f, 1.0f, loop, true);
}

void
egfx_audio_mixer_stop_bgm (egfx_audio_mixer_t *m)
{
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		if (m->voices[v].active && m->voices[v].is_bgm)
			m->voices[v].active = false;
	}
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_stop_voice (egfx_audio_mixer_t *m, int voice_id)
{
	if (!m || voice_id <= 0)
		return;
	aud_mu_lock(&m->mu);
	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		if (m->voices[v].active && m->voices[v].voice_id == voice_id) {
			m->voices[v].active = false;
			break;
		}
	}
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_stop_all (egfx_audio_mixer_t *m)
{
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	for (int v = 0; v < AUD_MAX_VOICES; v++)
		m->voices[v].active = false;
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_set_master_volume (egfx_audio_mixer_t *m, float volume)
{
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	m->master_vol = clampf_range(volume, 0.0f, 1.0f);
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_set_bgm_volume (egfx_audio_mixer_t *m, float volume)
{
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	m->bgm_vol = clampf_range(volume, 0.0f, 1.0f);
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_set_mute (egfx_audio_mixer_t *m, bool mute)
{
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	m->muted = mute;
	aud_mu_unlock(&m->mu);
}

void
egfx_audio_mixer_get_stats (egfx_audio_mixer_t *m, egfx_audio_mixer_stats_t *out)
{
	if (!out)
		return;
	memset(out, 0, sizeof *out);
	out->global_muted = egfx_audio_get_global_mute();
	if (!m)
		return;
	aud_mu_lock(&m->mu);
	out->dev_ready = m->dev.ready;
	out->sample_rate = m->dev.sample_rate;
	out->muted = m->muted;
	out->master_volume = m->master_vol;
	out->bgm_volume = m->bgm_vol;
	for (int i = 0; i < AUD_MAX_CLIPS; i++) {
		if (m->clips[i].in_use)
			out->loaded_clips++;
	}
	for (int v = 0; v < AUD_MAX_VOICES; v++) {
		if (m->voices[v].active) {
			out->active_voices++;
			if (m->voices[v].is_bgm)
				out->bgm_playing = true;
		}
	}
	aud_mu_unlock(&m->mu);
}

#ifdef EGFX_AUDIO_HEADLESS_TEST
void
egfx_audio_stream_test_pull (egfx_audio_stream_t *s,
                             int16_t *out_stereo, uint32_t frame_count)
{
	stream_pull_cb(s, out_stereo, frame_count);
}

void
egfx_audio_mixer_test_pull (egfx_audio_mixer_t *m,
                            int16_t *out_stereo, uint32_t frame_count)
{
	mixer_pull_cb(m, out_stereo, frame_count);
}
#endif

/* -------------------------------------------------------------------------
   Vendored single-file public-domain/MIT OGG/Vorbis decoder (stb_vorbis.c)
   Included at end of translation unit so none of its internal short macros
   leak into egfx_audio.c and downstream games compiling egfx_audio.c directly
   require zero Makefile changes.
   ------------------------------------------------------------------------- */

#define STB_VORBIS_NO_PUSHDATA_API
#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_COMMENTS
#if defined(__APPLE__)
#  include <alloca.h>
#endif
#if defined(__clang__)
#  pragma clang diagnostic push
#  pragma clang diagnostic ignored "-Wunused-function"
#  pragma clang diagnostic ignored "-Wunused-parameter"
#  pragma clang diagnostic ignored "-Wunused-variable"
#  pragma clang diagnostic ignored "-Wsign-compare"
#  pragma clang diagnostic ignored "-Wshadow"
#  pragma clang diagnostic ignored "-Wimplicit-fallthrough"
#  pragma clang diagnostic ignored "-Wmissing-field-initializers"
#elif defined(__GNUC__)
#  pragma GCC diagnostic push
#  pragma GCC diagnostic ignored "-Wunused-function"
#  pragma GCC diagnostic ignored "-Wunused-parameter"
#  pragma GCC diagnostic ignored "-Wunused-variable"
#  pragma GCC diagnostic ignored "-Wsign-compare"
#  pragma GCC diagnostic ignored "-Wshadow"
#  pragma GCC diagnostic ignored "-Wmaybe-uninitialized"
#  pragma GCC diagnostic ignored "-Wimplicit-fallthrough"
#  pragma GCC diagnostic ignored "-Wmissing-field-initializers"
#endif
#include "stb_vorbis.c"
#if defined(__clang__)
#  pragma clang diagnostic pop
#elif defined(__GNUC__)
#  pragma GCC diagnostic pop
#endif
