/* egfx_retro_audio.c --- Native zero-dependency SPSC PCM audio sink  -*- c-file-style: "linux" -*-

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

#include "egfx_retro_audio.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)
#  include <AudioToolbox/AudioToolbox.h>
#elif defined(_WIN32)
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
#  include <mmsystem.h>
#elif defined(__linux__)
#  include <dlfcn.h>
#  include <pthread.h>
#  include <time.h>
#endif

#define RETRO_AUDIO_RING_FRAMES  8192u
#define RETRO_AUDIO_RING_MASK    (RETRO_AUDIO_RING_FRAMES - 1u)
#define RETRO_AUDIO_BUF_COUNT    3
#define RETRO_AUDIO_CHUNK_FRAMES 512u

struct egfx_retro_audio {
	uint32_t sample_rate;
	int16_t ring[RETRO_AUDIO_RING_FRAMES * 2u];
	atomic_uint read_pos;
	atomic_uint write_pos;
	atomic_int muted;
	atomic_int vol_milli;
	atomic_int stopping;
	bool dev_ready;

#if defined(__APPLE__)
	AudioQueueRef aq;
	AudioQueueBufferRef bufs[RETRO_AUDIO_BUF_COUNT];
#elif defined(_WIN32)
	HWAVEOUT hwo;
	WAVEHDR hdrs[RETRO_AUDIO_BUF_COUNT];
	int16_t pcm_bufs[RETRO_AUDIO_BUF_COUNT][RETRO_AUDIO_CHUNK_FRAMES * 2u];
#elif defined(__linux__)
	void *pa_dl;
	void *pa_simple;
	int (*pa_write)(void *, const void *, size_t, int *);
	void (*pa_free)(void *);
	pthread_t thread;
	bool thread_started;
#endif
};

static void
retro_audio_pull_frames (egfx_retro_audio_t *a, int16_t *out, uint32_t frame_count)
{
	if (!a || !out || atomic_load_explicit(&a->stopping, memory_order_acquire)) {
		if (out)
			memset(out, 0, (size_t) frame_count * 2u * sizeof(int16_t));
		return;
	}

	uint32_t r = atomic_load_explicit(&a->read_pos, memory_order_relaxed);
	uint32_t w = atomic_load_explicit(&a->write_pos, memory_order_acquire);
	uint32_t avail = w - r;
	uint32_t take = avail < frame_count ? avail : frame_count;

	bool muted = atomic_load_explicit(&a->muted, memory_order_relaxed) != 0;
	int vol_m = atomic_load_explicit(&a->vol_milli, memory_order_relaxed);
	if (vol_m < 0) vol_m = 0;
	if (vol_m > 1000) vol_m = 1000;

	if (muted || vol_m == 0) {
		memset(out, 0, (size_t) frame_count * 2u * sizeof(int16_t));
	} else {
		for (uint32_t i = 0; i < take; i++) {
			uint32_t idx = ((r + i) & RETRO_AUDIO_RING_MASK) * 2u;
			int32_t l = a->ring[idx + 0u];
			int32_t rr = a->ring[idx + 1u];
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

	atomic_store_explicit(&a->read_pos, r + take, memory_order_release);
}

#if defined(__APPLE__)
static void
aq_output_cb (void *user, AudioQueueRef aq, AudioQueueBufferRef buf)
{
	egfx_retro_audio_t *a = (egfx_retro_audio_t *) user;
	if (!a || atomic_load_explicit(&a->stopping, memory_order_acquire))
		return;
	retro_audio_pull_frames(a, (int16_t *) buf->mAudioData, RETRO_AUDIO_CHUNK_FRAMES);
	buf->mAudioDataByteSize = RETRO_AUDIO_CHUNK_FRAMES * 2u * sizeof(int16_t);
	AudioQueueEnqueueBuffer(aq, buf, 0, NULL);
}
#elif defined(_WIN32)
static void CALLBACK
waveout_cb (HWAVEOUT hwo, UINT msg, DWORD_PTR inst, DWORD_PTR p1, DWORD_PTR p2)
{
	(void) p2;
	if (msg != WOM_DONE)
		return;
	egfx_retro_audio_t *a = (egfx_retro_audio_t *) inst;
	WAVEHDR *hdr = (WAVEHDR *) p1;
	if (!a || !hdr || atomic_load_explicit(&a->stopping, memory_order_acquire))
		return;
	retro_audio_pull_frames(a, (int16_t *) hdr->lpData, RETRO_AUDIO_CHUNK_FRAMES);
	waveOutWrite(hwo, hdr, sizeof *hdr);
}
#elif defined(__linux__)
typedef struct {
	int format;
	uint32_t rate;
	uint8_t channels;
} retro_pa_sample_spec_t;

typedef struct {
	uint32_t maxlength;
	uint32_t tlength;
	uint32_t prebuf;
	uint32_t minreq;
	uint32_t fragsize;
} retro_pa_buffer_attr_t;

static void *
linux_audio_thread (void *raw)
{
	egfx_retro_audio_t *a = (egfx_retro_audio_t *) raw;
	int16_t chunk[RETRO_AUDIO_CHUNK_FRAMES * 2u];
	while (!atomic_load_explicit(&a->stopping, memory_order_acquire)) {
		retro_audio_pull_frames(a, chunk, RETRO_AUDIO_CHUNK_FRAMES);
		int err = 0;
		if (a->pa_write(a->pa_simple, chunk, sizeof chunk, &err) < 0)
			break;
	}
	return NULL;
}
#endif

egfx_retro_audio_t *
egfx_retro_audio_create (uint32_t sample_rate)
{
	if (sample_rate < 8000u || sample_rate > 192000u)
		sample_rate = 48000u;
	egfx_retro_audio_t *a = calloc(1, sizeof *a);
	if (!a)
		return NULL;
	a->sample_rate = sample_rate;
	atomic_init(&a->read_pos, 0u);
	atomic_init(&a->write_pos, 0u);
	atomic_init(&a->muted, 0);
	atomic_init(&a->vol_milli, 800);
	atomic_init(&a->stopping, 0);

#if defined(__APPLE__)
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

	if (AudioQueueNewOutput(&fmt, aq_output_cb, a, NULL, NULL, 0, &a->aq) == noErr && a->aq) {
		UInt32 bytes = RETRO_AUDIO_CHUNK_FRAMES * 2u * sizeof(int16_t);
		bool ok = true;
		for (int i = 0; i < RETRO_AUDIO_BUF_COUNT; i++) {
			if (AudioQueueAllocateBuffer(a->aq, bytes, &a->bufs[i]) != noErr) {
				ok = false;
				break;
			}
			memset(a->bufs[i]->mAudioData, 0, bytes);
			a->bufs[i]->mAudioDataByteSize = bytes;
			AudioQueueEnqueueBuffer(a->aq, a->bufs[i], 0, NULL);
		}
		if (ok && AudioQueueStart(a->aq, NULL) == noErr) {
			a->dev_ready = true;
		} else {
			AudioQueueDispose(a->aq, true);
			a->aq = NULL;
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
	if (waveOutOpen(&a->hwo, WAVE_MAPPER, &wf, (DWORD_PTR) waveout_cb,
	                (DWORD_PTR) a, CALLBACK_FUNCTION) == MMSYSERR_NOERROR) {
		DWORD bytes = RETRO_AUDIO_CHUNK_FRAMES * 2u * sizeof(int16_t);
		bool ok = true;
		for (int i = 0; i < RETRO_AUDIO_BUF_COUNT; i++) {
			a->hdrs[i].lpData = (LPSTR) a->pcm_bufs[i];
			a->hdrs[i].dwBufferLength = bytes;
			if (waveOutPrepareHeader(a->hwo, &a->hdrs[i], sizeof a->hdrs[i]) != MMSYSERR_NOERROR
			    || waveOutWrite(a->hwo, &a->hdrs[i], sizeof a->hdrs[i]) != MMSYSERR_NOERROR) {
				ok = false;
				break;
			}
		}
		if (ok) {
			a->dev_ready = true;
		} else {
			waveOutReset(a->hwo);
			waveOutClose(a->hwo);
			a->hwo = NULL;
		}
	}
#elif defined(__linux__)
	a->pa_dl = dlopen("libpulse-simple.so.0", RTLD_LAZY | RTLD_LOCAL);
	if (a->pa_dl) {
		typedef void *(*pa_new_fn)(const char *, const char *, int, const char *,
		                           const char *, const retro_pa_sample_spec_t *,
		                           const void *, const retro_pa_buffer_attr_t *, int *);
		pa_new_fn fn_new = NULL;
		*(void **) (&fn_new) = dlsym(a->pa_dl, "pa_simple_new");
		*(void **) (&a->pa_write) = dlsym(a->pa_dl, "pa_simple_write");
		*(void **) (&a->pa_free) = dlsym(a->pa_dl, "pa_simple_free");
		if (fn_new && a->pa_write && a->pa_free) {
			retro_pa_sample_spec_t ss = { 3 /* PA_SAMPLE_S16LE */, sample_rate, 2 };
			retro_pa_buffer_attr_t ba = {
				(uint32_t) -1, RETRO_AUDIO_CHUNK_FRAMES * 4u * 4u,
				(uint32_t) -1, (uint32_t) -1, (uint32_t) -1
			};
			int err = 0;
			a->pa_simple = fn_new(NULL, "egfx-retro", 1 /* PA_STREAM_PLAYBACK */,
			                      NULL, "game", &ss, NULL, &ba, &err);
			if (a->pa_simple
			    && pthread_create(&a->thread, NULL, linux_audio_thread, a) == 0) {
				a->thread_started = true;
				a->dev_ready = true;
			} else if (a->pa_simple) {
				a->pa_free(a->pa_simple);
				a->pa_simple = NULL;
			}
		}
	}
#endif
	return a;
}

void
egfx_retro_audio_destroy (egfx_retro_audio_t *a)
{
	if (!a)
		return;
	atomic_store_explicit(&a->stopping, 1, memory_order_release);
#if defined(__APPLE__)
	if (a->aq) {
		AudioQueueStop(a->aq, true);
		AudioQueueDispose(a->aq, true);
		a->aq = NULL;
	}
#elif defined(_WIN32)
	if (a->hwo) {
		waveOutReset(a->hwo);
		for (int i = 0; i < RETRO_AUDIO_BUF_COUNT; i++)
			waveOutUnprepareHeader(a->hwo, &a->hdrs[i], sizeof a->hdrs[i]);
		waveOutClose(a->hwo);
		a->hwo = NULL;
	}
#elif defined(__linux__)
	if (a->thread_started) {
		pthread_join(a->thread, NULL);
		a->thread_started = false;
	}
	if (a->pa_simple && a->pa_free) {
		a->pa_free(a->pa_simple);
		a->pa_simple = NULL;
	}
	if (a->pa_dl) {
		dlclose(a->pa_dl);
		a->pa_dl = NULL;
	}
#endif
	a->dev_ready = false;
	free(a);
}

void
egfx_retro_audio_push (egfx_retro_audio_t *a, const int16_t *stereo_frames,
                       size_t frame_count)
{
	if (!a || !stereo_frames || frame_count == 0 || !a->dev_ready)
		return;
	uint32_t w = atomic_load_explicit(&a->write_pos, memory_order_relaxed);
	uint32_t r = atomic_load_explicit(&a->read_pos, memory_order_acquire);
	uint32_t used = w - r;
	uint32_t free_slots = (used < RETRO_AUDIO_RING_FRAMES)
		? (RETRO_AUDIO_RING_FRAMES - used) : 0u;
	uint32_t n = (uint32_t) frame_count;
	if (n > free_slots)
		n = free_slots;
	for (uint32_t i = 0; i < n; i++) {
		uint32_t idx = ((w + i) & RETRO_AUDIO_RING_MASK) * 2u;
		a->ring[idx + 0u] = stereo_frames[i * 2u + 0u];
		a->ring[idx + 1u] = stereo_frames[i * 2u + 1u];
	}
	atomic_store_explicit(&a->write_pos, w + n, memory_order_release);
}

void
egfx_retro_audio_clear (egfx_retro_audio_t *a)
{
	if (!a)
		return;
	uint32_t w = atomic_load_explicit(&a->write_pos, memory_order_acquire);
	atomic_store_explicit(&a->read_pos, w, memory_order_release);
}

void
egfx_retro_audio_set_mute (egfx_retro_audio_t *a, bool mute)
{
	if (a)
		atomic_store_explicit(&a->muted, mute ? 1 : 0, memory_order_relaxed);
}

bool
egfx_retro_audio_get_mute (const egfx_retro_audio_t *a)
{
	return a && atomic_load_explicit(&a->muted, memory_order_relaxed) != 0;
}

void
egfx_retro_audio_set_volume (egfx_retro_audio_t *a, float volume)
{
	if (!a)
		return;
	if (volume < 0.0f) volume = 0.0f;
	if (volume > 1.0f) volume = 1.0f;
	atomic_store_explicit(&a->vol_milli, (int) (volume * 1000.0f + 0.5f),
	                      memory_order_relaxed);
}

float
egfx_retro_audio_get_volume (const egfx_retro_audio_t *a)
{
	if (!a)
		return 0.0f;
	return (float) atomic_load_explicit(&a->vol_milli, memory_order_relaxed) / 1000.0f;
}

uint32_t
egfx_retro_audio_sample_rate (const egfx_retro_audio_t *a)
{
	return a ? a->sample_rate : 48000u;
}
