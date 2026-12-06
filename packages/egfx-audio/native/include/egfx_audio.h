/* egfx_audio.h --- Zero-dependency OS-native audio streaming & 32-voice mixer  -*- c-file-style: "linux" -*-

   Cross-platform stereo int16 PCM playback using OS-native audio APIs:
     - macOS:   AudioToolbox (`AudioQueue`)
     - Windows: WinMM (`waveOut`)
     - Linux:   PulseAudio Simple (`libpulse-simple.so.0` via runtime `dlopen`)

   Provides two composable modes sharing the same native backend:
     1. `egfx_audio_stream_t`: lock-free SPSC stereo int16 PCM stream sink
        (for emulators like `egfx-retro` and native C engines like Doom).
     2. `egfx_audio_mixer_t`: real-time 32-voice stereo software mixer with
        built-in WAV & OGG/Vorbis decoding, linear resampling, procedural
        tone/SFX synthesis, dedicated BGM channel, stereo pan, pitch rate,
        and master/global mute.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_AUDIO_H
#define EGFX_AUDIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Process-wide Boss Key mute (silences all streams and mixers atomically). */
void egfx_audio_set_global_mute (bool mute);
bool egfx_audio_get_global_mute (void);

/* -------------------------------------------------------------------------
   Mode 1: Low-latency SPSC Streaming PCM Sink
   ------------------------------------------------------------------------- */

typedef struct egfx_audio_stream egfx_audio_stream_t;

egfx_audio_stream_t *egfx_audio_stream_create (uint32_t sample_rate);
void egfx_audio_stream_destroy (egfx_audio_stream_t *s);
void egfx_audio_stream_push (egfx_audio_stream_t *s, const int16_t *stereo_frames,
                             size_t frame_count);
void egfx_audio_stream_clear (egfx_audio_stream_t *s);
void egfx_audio_stream_set_mute (egfx_audio_stream_t *s, bool mute);
bool egfx_audio_stream_get_mute (const egfx_audio_stream_t *s);
void egfx_audio_stream_set_volume (egfx_audio_stream_t *s, float volume);
float egfx_audio_stream_get_volume (const egfx_audio_stream_t *s);
uint32_t egfx_audio_stream_sample_rate (const egfx_audio_stream_t *s);
bool egfx_audio_stream_ready (const egfx_audio_stream_t *s);

/* -------------------------------------------------------------------------
   Mode 2: 32-Voice Stereo Game Audio Mixer (BGM + SFX + WAV/OGG + Tone Synth)
   ------------------------------------------------------------------------- */

typedef enum {
	EGFX_AUDIO_WAVE_SINE     = 0,
	EGFX_AUDIO_WAVE_SQUARE   = 1,
	EGFX_AUDIO_WAVE_TRIANGLE = 2,
	EGFX_AUDIO_WAVE_SAW      = 3,
	EGFX_AUDIO_WAVE_NOISE    = 4
} egfx_audio_wave_t;

typedef struct {
	bool dev_ready;
	uint32_t sample_rate;
	int loaded_clips;
	int active_voices;
	bool bgm_playing;
	bool muted;
	bool global_muted;
	float master_volume;
	float bgm_volume;
} egfx_audio_mixer_stats_t;

typedef struct egfx_audio_mixer egfx_audio_mixer_t;

egfx_audio_mixer_t *egfx_audio_mixer_create (uint32_t sample_rate);
void egfx_audio_mixer_destroy (egfx_audio_mixer_t *m);

/* Clip management: returns handle >= 1 on success, or 0 on failure. */
int egfx_audio_mixer_load_wav (egfx_audio_mixer_t *m, const char *path,
                               char *err_buf, size_t err_cap);
int egfx_audio_mixer_load_ogg (egfx_audio_mixer_t *m, const char *path,
                               char *err_buf, size_t err_cap);
int egfx_audio_mixer_load_file (egfx_audio_mixer_t *m, const char *path,
                                char *err_buf, size_t err_cap);
int egfx_audio_mixer_load_pcm (egfx_audio_mixer_t *m, const int16_t *samples,
                               size_t frame_count, int channels,
                               uint32_t sample_rate);
int egfx_audio_mixer_make_tone (egfx_audio_mixer_t *m, egfx_audio_wave_t wave,
                                float freq_hz, float duration_sec, float volume);
bool egfx_audio_mixer_unload (egfx_audio_mixer_t *m, int clip_id);

/* Playback: returns voice handle >= 1 on success, or 0 on failure. */
int egfx_audio_mixer_play (egfx_audio_mixer_t *m, int clip_id,
                           float volume, float pan, float rate, bool loop);
int egfx_audio_mixer_play_bgm (egfx_audio_mixer_t *m, int clip_id,
                               float volume, bool loop);
void egfx_audio_mixer_stop_bgm (egfx_audio_mixer_t *m);
void egfx_audio_mixer_stop_voice (egfx_audio_mixer_t *m, int voice_id);
void egfx_audio_mixer_stop_all (egfx_audio_mixer_t *m);

void egfx_audio_mixer_set_master_volume (egfx_audio_mixer_t *m, float volume);
void egfx_audio_mixer_set_bgm_volume (egfx_audio_mixer_t *m, float volume);
void egfx_audio_mixer_set_mute (egfx_audio_mixer_t *m, bool mute);
void egfx_audio_mixer_get_stats (egfx_audio_mixer_t *m, egfx_audio_mixer_stats_t *out);

#ifdef EGFX_AUDIO_HEADLESS_TEST
/* Deterministic pull drivers for standalone headless C unit tests. */
void egfx_audio_stream_test_pull (egfx_audio_stream_t *s,
                                  int16_t *out_stereo, uint32_t frame_count);
void egfx_audio_mixer_test_pull (egfx_audio_mixer_t *m,
                                 int16_t *out_stereo, uint32_t frame_count);
#endif

#ifdef __cplusplus
}
#endif

#endif /* EGFX_AUDIO_H */
