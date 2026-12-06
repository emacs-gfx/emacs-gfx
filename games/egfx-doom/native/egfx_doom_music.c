/* egfx_doom_music.c --- Pure-C11 DOOM MUS sequencer & 2-op FM synthesizer  -*- c-file-style: "linux" -*-

   Implements a compact, zero-dependency DOOM `MUS\x1a` music engine:
     - Authentic DOOM `MUS\x1a` lump header validation & owned score copy
     - Full 140 Hz MUS event decoder:
         0: Release note
         1: Play note (with optional velocity byte)
         2: Pitch wheel (0..255 centered at 128 -> +/- 2 semitones)
         3: System event (all sounds off / all notes off / reset controllers)
         4: Controller change (instrument patch, volume, pan, expression, sustain)
         5: End of measure
         6: Score end (clean loop or stop)
         Variable-length delta ticks when bit 7 of event byte is set
     - 16-voice polyphonic 2-operator FM (OPL2-style) synthesizer with
       General MIDI family presets (piano, bell, organ, clean/distorted guitar,
       bass, strings, choir, brass, reed, flute, synth lead/pad/fx, ethnic)
     - Dedicated synthesized percussion engine on MUS channel 15
       (kick, snare, rim/clap, closed/open hi-hat, toms, crash/ride cymbals)
     - Thread-safe mutex locking for concurrent Doom & Emacs control calls

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include "egfx_doom_music.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION mus_mutex_t;
static inline void mus_mutex_init (mus_mutex_t *m)   { InitializeCriticalSection(m); }
static inline void mus_mutex_lock (mus_mutex_t *m)   { EnterCriticalSection(m); }
static inline void mus_mutex_unlock (mus_mutex_t *m) { LeaveCriticalSection(m); }
#else
#  include <pthread.h>
typedef pthread_mutex_t mus_mutex_t;
static inline void mus_mutex_init (mus_mutex_t *m)   { pthread_mutex_init(m, NULL); }
static inline void mus_mutex_lock (mus_mutex_t *m)   { pthread_mutex_lock(m); }
static inline void mus_mutex_unlock (mus_mutex_t *m) { pthread_mutex_unlock(m); }
#endif

#define MUS_TICK_RATE    140.0
#define MUS_MAX_CHANNELS 16
#define MUS_PERC_CHANNEL 15
#define MUS_MAX_VOICES   16
#define MUS_TWO_PI       6.28318530717958647692f
#define MUS_MASTER_GAIN  0.46f

enum {
	ENV_OFF     = 0,
	ENV_ATTACK  = 1,
	ENV_DECAY   = 2,
	ENV_SUSTAIN = 3,
	ENV_RELEASE = 4
};

enum {
	DRUM_KICK      = 0,
	DRUM_SNARE     = 1,
	DRUM_CLOSED_HH = 2,
	DRUM_OPEN_HH   = 3,
	DRUM_TOM       = 4,
	DRUM_CRASH     = 5,
	DRUM_CLAP      = 6,
	DRUM_MISC      = 7
};

typedef struct {
	float   mod_ratio;    /* modulator freq / note freq */
	float   car_ratio;    /* carrier freq / note freq */
	float   mod_index;    /* peak FM depth in radians */
	float   feedback;     /* modulator self-feedback (0..0.75) */
	float   attack;       /* seconds */
	float   decay;        /* seconds */
	float   sustain;      /* 0..1 */
	float   release;      /* seconds */
	float   mod_decay;    /* modulator envelope decay time (sec) */
	float   mod_sustain;  /* modulator sustain floor (0..1) */
	float   gain;         /* preset mix balance */
	uint8_t wave_shape;   /* 0=sine, 1=overdriven OPL rock carrier */
} fm_patch_t;

/* General MIDI instrument family presets tuned for classic DOOM / Freedoom soundtracks. */
static const fm_patch_t g_fm_patches[] = {
	/* 0: Acoustic / Electric Piano */
	{ 2.0f, 1.0f, 2.2f, 0.12f, 0.004f, 0.42f, 0.25f, 0.18f, 0.16f, 0.15f, 0.85f, 0 },
	/* 1: Bell / Chromatic Percussion / Tubular Bells */
	{ 3.5f, 1.0f, 3.1f, 0.05f, 0.003f, 0.90f, 0.08f, 0.45f, 0.50f, 0.10f, 0.72f, 0 },
	/* 2: Organ */
	{ 2.0f, 1.0f, 1.8f, 0.22f, 0.008f, 0.12f, 0.85f, 0.10f, 0.30f, 0.70f, 0.78f, 0 },
	/* 3: Clean / Acoustic / Jazz Guitar */
	{ 2.0f, 1.0f, 2.5f, 0.25f, 0.004f, 0.36f, 0.28f, 0.14f, 0.14f, 0.18f, 0.85f, 0 },
	/* 4: Overdriven / Distorted Metal Guitar (DOOM signature) */
	{ 1.0f, 1.0f, 3.4f, 0.58f, 0.003f, 0.22f, 0.72f, 0.10f, 0.28f, 0.65f, 0.82f, 1 },
	/* 5: Electric / Picked / Synth Bass */
	{ 1.0f, 1.0f, 2.6f, 0.32f, 0.003f, 0.24f, 0.58f, 0.09f, 0.12f, 0.25f, 1.05f, 0 },
	/* 6: Solo Strings */
	{ 2.0f, 1.0f, 1.6f, 0.26f, 0.045f, 0.20f, 0.76f, 0.22f, 0.40f, 0.65f, 0.78f, 0 },
	/* 7: Ensemble Strings / Choir */
	{ 1.0f, 1.0f, 1.3f, 0.18f, 0.090f, 0.30f, 0.82f, 0.35f, 0.60f, 0.75f, 0.74f, 0 },
	/* 8: Brass / Horns */
	{ 1.0f, 1.0f, 2.9f, 0.38f, 0.022f, 0.18f, 0.76f, 0.14f, 0.22f, 0.55f, 0.85f, 0 },
	/* 9: Reed / Saxophone */
	{ 2.0f, 1.0f, 2.3f, 0.30f, 0.015f, 0.18f, 0.72f, 0.12f, 0.25f, 0.50f, 0.80f, 0 },
	/* 10: Pipe / Flute */
	{ 2.0f, 1.0f, 0.65f, 0.04f, 0.030f, 0.15f, 0.82f, 0.15f, 0.30f, 0.70f, 0.76f, 0 },
	/* 11: Synth Lead (square / saw FM bite) */
	{ 1.0f, 1.0f, 3.1f, 0.48f, 0.005f, 0.16f, 0.78f, 0.12f, 0.24f, 0.60f, 0.82f, 1 },
	/* 12: Synth Pad */
	{ 1.0f, 1.0f, 1.1f, 0.14f, 0.130f, 0.35f, 0.78f, 0.42f, 0.80f, 0.65f, 0.68f, 0 },
	/* 13: Synth FX / Atmosphere */
	{ 2.5f, 1.0f, 2.7f, 0.20f, 0.035f, 0.48f, 0.45f, 0.32f, 0.35f, 0.35f, 0.72f, 0 },
	/* 14: Ethnic / Plucked */
	{ 3.0f, 1.0f, 2.8f, 0.22f, 0.003f, 0.28f, 0.18f, 0.12f, 0.11f, 0.12f, 0.82f, 0 },
	/* 15: Percussive / Sound FX */
	{ 1.5f, 1.0f, 3.3f, 0.35f, 0.002f, 0.18f, 0.05f, 0.10f, 0.08f, 0.05f, 0.84f, 0 }
};

static uint8_t
gm_program_to_patch (uint8_t gm)
{
	if (gm <= 7u)   return 0u;   /* Piano */
	if (gm <= 15u)  return 1u;   /* Chromatic / Bells */
	if (gm <= 23u)  return 2u;   /* Organ */
	if (gm <= 28u)  return 3u;   /* Clean Guitar */
	if (gm <= 31u)  return 4u;   /* Overdriven / Distortion Guitar */
	if (gm <= 39u)  return 5u;   /* Bass */
	if (gm <= 47u)  return 6u;   /* Solo Strings */
	if (gm <= 55u)  return 7u;   /* Ensemble Strings / Choir */
	if (gm <= 63u)  return 8u;   /* Brass */
	if (gm <= 71u)  return 9u;   /* Reed */
	if (gm <= 79u)  return 10u;  /* Pipe */
	if (gm <= 87u)  return 11u;  /* Synth Lead */
	if (gm <= 95u)  return 12u;  /* Synth Pad */
	if (gm <= 103u) return 13u;  /* Synth FX */
	if (gm <= 111u) return 14u;  /* Ethnic */
	return 15u;                  /* Percussive / SFX */
}

typedef struct {
	uint8_t *score;
	uint32_t score_len;
	uint16_t channels;
	uint16_t sec_channels;
	uint16_t instr_cnt;
} doom_mus_song_t;

typedef struct {
	uint8_t patch;
	uint8_t volume;
	uint8_t expression;
	uint8_t pan;
	uint8_t last_vol;
	float   pitch_bend; /* semitones */
	float   pitch_mult;
	bool    sustain;
} doom_mus_chan_t;

typedef struct {
	bool     active;
	bool     is_drum;
	bool     sustained;
	uint8_t  ch;
	uint8_t  note;
	uint8_t  patch_idx;
	uint8_t  drum_kind;
	uint8_t  env_stage;
	uint64_t age;
	float    env;
	float    mod_env;
	float    base_freq;
	float    car_phase;
	float    mod_phase;
	float    mod_prev;
	float    vel_gain;
	/* Percussion state */
	float    drum_freq;
	float    drum_freq_end;
	float    drum_pitch_rate;
	float    drum_env_decay;
	float    drum_noise_mix;
	float    drum_hp_prev;
} doom_fm_voice_t;

typedef struct {
	bool            mutex_inited;
	mus_mutex_t     mu;
	bool            inited;
	uint32_t        sample_rate;
	float           inv_sr;
	double          samples_per_tick;
	double          tick_sample_acc;
	float           music_vol; /* 0..1 */
	doom_mus_song_t *song;
	uint32_t        pos;
	uint32_t        delay_ticks;
	bool            playing;
	bool            paused;
	bool            looping;
	uint64_t        voice_clock;
	uint32_t        rng_state;
	doom_mus_chan_t chans[MUS_MAX_CHANNELS];
	doom_fm_voice_t voices[MUS_MAX_VOICES];
} doom_mus_state_t;

static doom_mus_state_t g_mus;

static void
mus_ensure_mutex (void)
{
	if (!g_mus.mutex_inited) {
		mus_mutex_init(&g_mus.mu);
		g_mus.rng_state = 0x13579BDFu;
		g_mus.music_vol = 64.0f / 127.0f;
		g_mus.sample_rate = 44100u;
		g_mus.inv_sr = 1.0f / 44100.0f;
		g_mus.samples_per_tick = 44100.0 / MUS_TICK_RATE;
		g_mus.mutex_inited = true;
	}
}

static inline float
mus_rand_signed (uint32_t *state)
{
	uint32_t x = *state;
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	*state = x;
	return ((float) (int32_t) x) * (1.0f / 2147483648.0f);
}

static inline float
mus_midi_note_hz (uint8_t note)
{
	return 440.0f * powf(2.0f, ((float) note - 69.0f) / 12.0f);
}

static void
mus_reset_channel_controllers_locked (int ch)
{
	g_mus.chans[ch].volume = 100u;
	g_mus.chans[ch].expression = 127u;
	g_mus.chans[ch].pan = 64u;
	g_mus.chans[ch].pitch_bend = 0.0f;
	g_mus.chans[ch].pitch_mult = 1.0f;
	g_mus.chans[ch].sustain = false;
}

static void
mus_reset_all_channels_locked (void)
{
	for (int c = 0; c < MUS_MAX_CHANNELS; c++) {
		g_mus.chans[c].patch = 0u;
		g_mus.chans[c].last_vol = 100u;
		mus_reset_channel_controllers_locked(c);
	}
}

static void
mus_clear_voices_locked (void)
{
	memset(g_mus.voices, 0, sizeof g_mus.voices);
}

static void
mus_release_channel_voices_locked (uint8_t ch, bool immediate)
{
	for (int i = 0; i < MUS_MAX_VOICES; i++) {
		doom_fm_voice_t *v = &g_mus.voices[i];
		if (!v->active || v->ch != ch)
			continue;
		if (immediate) {
			v->active = false;
			v->env_stage = ENV_OFF;
		} else if (!v->is_drum) {
			v->sustained = false;
			v->env_stage = ENV_RELEASE;
		}
	}
}

static doom_fm_voice_t *
mus_alloc_voice_locked (uint8_t ch, uint8_t note)
{
	/* Reuse an existing voice for the exact same melodic (ch, note) first. */
	if (ch != MUS_PERC_CHANNEL) {
		for (int i = 0; i < MUS_MAX_VOICES; i++) {
			doom_fm_voice_t *v = &g_mus.voices[i];
			if (v->active && !v->is_drum && v->ch == ch && v->note == note)
				return v;
		}
	}

	/* Free slot? */
	for (int i = 0; i < MUS_MAX_VOICES; i++) {
		if (!g_mus.voices[i].active)
			return &g_mus.voices[i];
	}

	/* Steal quietest voice already in RELEASE. */
	int best_rel = -1;
	float min_env = 2.0f;
	for (int i = 0; i < MUS_MAX_VOICES; i++) {
		doom_fm_voice_t *v = &g_mus.voices[i];
		if (v->env_stage == ENV_RELEASE && v->env < min_env) {
			min_env = v->env;
			best_rel = i;
		}
	}
	if (best_rel >= 0)
		return &g_mus.voices[best_rel];

	/* Otherwise steal oldest active voice. */
	int oldest = 0;
	uint64_t min_age = g_mus.voices[0].age;
	for (int i = 1; i < MUS_MAX_VOICES; i++) {
		if (g_mus.voices[i].age < min_age) {
			min_age = g_mus.voices[i].age;
			oldest = i;
		}
	}
	return &g_mus.voices[oldest];
}

static void
mus_trigger_drum_locked (uint8_t note, uint8_t vel)
{
	doom_fm_voice_t *v = mus_alloc_voice_locked(MUS_PERC_CHANNEL, note);
	memset(v, 0, sizeof *v);
	v->active = true;
	v->is_drum = true;
	v->ch = MUS_PERC_CHANNEL;
	v->note = note;
	v->env_stage = ENV_DECAY;
	v->age = ++g_mus.voice_clock;
	v->env = 1.0f;
	v->vel_gain = (float) vel / 127.0f;

	switch (note) {
	case 35: /* Acoustic Bass Drum */
	case 36: /* Bass Drum 1 */
		v->drum_kind = DRUM_KICK;
		v->drum_freq = 165.0f;
		v->drum_freq_end = 44.0f;
		v->drum_pitch_rate = 34.0f;
		v->drum_env_decay = 7.5f;
		v->drum_noise_mix = 0.08f;
		break;
	case 38: /* Acoustic Snare */
	case 40: /* Electric Snare */
		v->drum_kind = DRUM_SNARE;
		v->drum_freq = 205.0f;
		v->drum_freq_end = 125.0f;
		v->drum_pitch_rate = 18.0f;
		v->drum_env_decay = 10.5f;
		v->drum_noise_mix = 0.72f;
		break;
	case 37: /* Side Stick */
	case 39: /* Hand Clap */
		v->drum_kind = DRUM_CLAP;
		v->drum_freq = 360.0f;
		v->drum_freq_end = 260.0f;
		v->drum_pitch_rate = 25.0f;
		v->drum_env_decay = 16.0f;
		v->drum_noise_mix = 0.78f;
		break;
	case 42: /* Closed Hi-Hat */
	case 44: /* Pedal Hi-Hat */
		v->drum_kind = DRUM_CLOSED_HH;
		v->drum_freq = 329.0f;
		v->drum_freq_end = 329.0f;
		v->drum_pitch_rate = 0.0f;
		v->drum_env_decay = 28.0f;
		v->drum_noise_mix = 0.85f;
		break;
	case 46: /* Open Hi-Hat */
		v->drum_kind = DRUM_OPEN_HH;
		v->drum_freq = 311.0f;
		v->drum_freq_end = 311.0f;
		v->drum_pitch_rate = 0.0f;
		v->drum_env_decay = 5.5f;
		v->drum_noise_mix = 0.88f;
		break;
	case 41: /* Low Floor Tom */
	case 43: /* High Floor Tom */
	case 45: /* Low Tom */
	case 47: /* Low-Mid Tom */
	case 48: /* Hi-Mid Tom */
	case 50: /* High Tom */ {
		float base = 82.0f + (float) (note - 41) * 14.0f;
		v->drum_kind = DRUM_TOM;
		v->drum_freq = base * 1.45f;
		v->drum_freq_end = base;
		v->drum_pitch_rate = 14.0f;
		v->drum_env_decay = 6.2f;
		v->drum_noise_mix = 0.12f;
		break;
	}
	case 49: /* Crash Cymbal 1 */
	case 51: /* Ride Cymbal 1 */
	case 52: /* Chinese Cymbal */
	case 53: /* Ride Bell */
	case 55: /* Splash Cymbal */
	case 57: /* Crash Cymbal 2 */
	case 59: /* Ride Cymbal 2 */
		v->drum_kind = DRUM_CRASH;
		v->drum_freq = (note == 51 || note == 59) ? 418.0f : 293.0f;
		v->drum_freq_end = v->drum_freq;
		v->drum_pitch_rate = 0.0f;
		v->drum_env_decay = (note == 55) ? 4.8f : 2.3f;
		v->drum_noise_mix = 0.78f;
		break;
	default:
		v->drum_kind = DRUM_MISC;
		v->drum_freq = 180.0f + (float) (note % 24u) * 18.0f;
		v->drum_freq_end = v->drum_freq * 0.75f;
		v->drum_pitch_rate = 12.0f;
		v->drum_env_decay = 14.0f;
		v->drum_noise_mix = 0.45f;
		break;
	}
}

static void
mus_note_on_locked (uint8_t ch, uint8_t note, uint8_t vel)
{
	if (vel == 0u)
		return;
	if (ch == MUS_PERC_CHANNEL) {
		mus_trigger_drum_locked(note, vel);
		return;
	}
	doom_fm_voice_t *v = mus_alloc_voice_locked(ch, note);
	memset(v, 0, sizeof *v);
	v->active = true;
	v->is_drum = false;
	v->sustained = false;
	v->ch = ch;
	v->note = note;
	v->patch_idx = gm_program_to_patch(g_mus.chans[ch].patch);
	v->env_stage = ENV_ATTACK;
	v->age = ++g_mus.voice_clock;
	v->env = 0.0f;
	v->mod_env = 1.0f;
	v->base_freq = mus_midi_note_hz(note);
	v->vel_gain = (float) vel / 127.0f;
}

static void
mus_note_off_locked (uint8_t ch, uint8_t note)
{
	if (ch == MUS_PERC_CHANNEL)
		return;
	bool sustain_down = g_mus.chans[ch].sustain;
	for (int i = 0; i < MUS_MAX_VOICES; i++) {
		doom_fm_voice_t *v = &g_mus.voices[i];
		if (!v->active || v->is_drum || v->ch != ch || v->note != note)
			continue;
		if (v->env_stage == ENV_RELEASE || v->env_stage == ENV_OFF)
			continue;
		if (sustain_down)
			v->sustained = true;
		else
			v->env_stage = ENV_RELEASE;
	}
}

static void
mus_process_tick_locked (void)
{
	if (!g_mus.playing || g_mus.paused || !g_mus.song)
		return;

	if (g_mus.delay_ticks > 0u) {
		g_mus.delay_ticks--;
		return;
	}

	const uint8_t *score = g_mus.song->score;
	const uint32_t slen = g_mus.song->score_len;
	bool looped_once = false;

	for (int guard = 0; guard < 512 && g_mus.playing && g_mus.delay_ticks == 0u; guard++) {
		if (g_mus.pos >= slen) {
			if (g_mus.looping && !looped_once && slen > 0u) {
				g_mus.pos = 0u;
				mus_reset_all_channels_locked();
				for (int c = 0; c < MUS_MAX_CHANNELS; c++)
					mus_release_channel_voices_locked((uint8_t) c, false);
				looped_once = true;
				continue;
			}
			g_mus.playing = false;
			for (int c = 0; c < MUS_MAX_CHANNELS; c++)
				mus_release_channel_voices_locked((uint8_t) c, false);
			break;
		}

		uint8_t ev = score[g_mus.pos++];
		bool last = (ev & 0x80u) != 0u;
		uint8_t ev_type = (ev >> 4) & 0x07u;
		uint8_t ch = ev & 0x0Fu;

		switch (ev_type) {
		case 0u: /* Release note */
			if (g_mus.pos < slen) {
				uint8_t b = score[g_mus.pos++];
				mus_note_off_locked(ch, b & 0x7Fu);
			}
			break;

		case 1u: /* Play note */
			if (g_mus.pos < slen) {
				uint8_t b = score[g_mus.pos++];
				uint8_t note = b & 0x7Fu;
				if ((b & 0x80u) != 0u && g_mus.pos < slen) {
					uint8_t v = score[g_mus.pos++] & 0x7Fu;
					g_mus.chans[ch].last_vol = v;
				}
				mus_note_on_locked(ch, note, g_mus.chans[ch].last_vol);
			}
			break;

		case 2u: /* Pitch wheel (0..255 centered at 128 -> +/- 2 semitones) */
			if (g_mus.pos < slen) {
				uint8_t b = score[g_mus.pos++];
				float semis = ((float) ((int) b - 128)) / 64.0f;
				g_mus.chans[ch].pitch_bend = semis;
				g_mus.chans[ch].pitch_mult = powf(2.0f, semis / 12.0f);
			}
			break;

		case 3u: /* System event */
			if (g_mus.pos < slen) {
				uint8_t sys = score[g_mus.pos++] & 0x7Fu;
				if (sys == 10u) {
					/* All sounds off */
					mus_release_channel_voices_locked(ch, true);
				} else if (sys == 11u) {
					/* All notes off */
					mus_release_channel_voices_locked(ch, false);
				} else if (sys == 14u) {
					/* Reset all controllers */
					mus_reset_channel_controllers_locked((int) ch);
				}
			}
			break;

		case 4u: /* Controller change */
			if (g_mus.pos + 1u < slen) {
				uint8_t ctrl = score[g_mus.pos++] & 0x7Fu;
				uint8_t val  = score[g_mus.pos++] & 0x7Fu;
				switch (ctrl) {
				case 0u: /* Instrument patch */
					g_mus.chans[ch].patch = val;
					break;
				case 3u: /* Channel volume */
					g_mus.chans[ch].volume = val;
					break;
				case 4u: /* Pan */
					g_mus.chans[ch].pan = val;
					break;
				case 5u: /* Expression */
					g_mus.chans[ch].expression = val;
					break;
				case 8u: /* Sustain pedal */
					g_mus.chans[ch].sustain = (val >= 64u);
					if (!g_mus.chans[ch].sustain) {
						for (int i = 0; i < MUS_MAX_VOICES; i++) {
							doom_fm_voice_t *v = &g_mus.voices[i];
							if (v->active && !v->is_drum && v->ch == ch && v->sustained) {
								v->sustained = false;
								v->env_stage = ENV_RELEASE;
							}
						}
					}
					break;
				default:
					break;
				}
			}
			break;

		case 5u: /* End of measure */
			break;

		case 6u: /* Score end */
			if (g_mus.looping && !looped_once && slen > 0u) {
				g_mus.pos = 0u;
				g_mus.delay_ticks = 0u;
				mus_reset_all_channels_locked();
				for (int c = 0; c < MUS_MAX_CHANNELS; c++)
					mus_release_channel_voices_locked((uint8_t) c, false);
				looped_once = true;
				/* Wait 1 tick on wrap only if no delay precedes loop restart */
				continue;
			}
			g_mus.playing = false;
			for (int c = 0; c < MUS_MAX_CHANNELS; c++)
				mus_release_channel_voices_locked((uint8_t) c, false);
			return;

		default: /* Unused event 7: consume 1 data byte safely */
			if (g_mus.pos < slen)
				g_mus.pos++;
			break;
		}

		if (last) {
			uint32_t delay = 0u;
			for (int d = 0; d < 5 && g_mus.pos < slen; d++) {
				uint8_t db = score[g_mus.pos++];
				delay = (delay << 7) | (uint32_t) (db & 0x7Fu);
				if ((db & 0x80u) == 0u)
					break;
			}
			if (delay > 0u) {
				g_mus.delay_ticks = delay - 1u;
				break;
			}
		}
	}
}

static inline float
mus_synth_drum_sample (doom_fm_voice_t *v, float inv_sr, uint32_t *rng)
{
	/* Exponential pitch glide + amplitude decay */
	v->drum_freq += (v->drum_freq_end - v->drum_freq) * (v->drum_pitch_rate * inv_sr);
	v->env -= v->env * (v->drum_env_decay * inv_sr);
	if (v->env < 0.0015f) {
		v->active = false;
		v->env_stage = ENV_OFF;
		return 0.0f;
	}

	float white = mus_rand_signed(rng);
	float hp = white - v->drum_hp_prev * 0.85f;
	v->drum_hp_prev = white;

	float body = 0.0f;
	if (v->drum_kind == DRUM_CLOSED_HH || v->drum_kind == DRUM_OPEN_HH || v->drum_kind == DRUM_CRASH) {
		/* Metallic inharmonic 2-op FM ring + high-pass noise shimmer */
		float f1 = v->drum_freq;
		float f2 = f1 * 1.483f;
		v->mod_phase += MUS_TWO_PI * f2 * inv_sr;
		if (v->mod_phase >= MUS_TWO_PI) v->mod_phase -= MUS_TWO_PI;
		v->car_phase += MUS_TWO_PI * f1 * inv_sr;
		if (v->car_phase >= MUS_TWO_PI) v->car_phase -= MUS_TWO_PI;
		float m = sinf(v->mod_phase);
		float ring = sinf(v->car_phase + 2.6f * m);
		body = ring * (1.0f - v->drum_noise_mix) + hp * v->drum_noise_mix;
	} else {
		v->car_phase += MUS_TWO_PI * v->drum_freq * inv_sr;
		if (v->car_phase >= MUS_TWO_PI) v->car_phase -= MUS_TWO_PI;
		float tone = sinf(v->car_phase);
		float noise = (v->drum_kind == DRUM_KICK || v->drum_kind == DRUM_TOM)
			? (white * v->env * v->env)
			: hp;
		body = tone * (1.0f - v->drum_noise_mix) + noise * v->drum_noise_mix;
	}

	float boost = (v->drum_kind == DRUM_KICK) ? 1.35f
		: (v->drum_kind == DRUM_SNARE) ? 1.15f
		: (v->drum_kind == DRUM_CLOSED_HH || v->drum_kind == DRUM_OPEN_HH) ? 0.65f
		: (v->drum_kind == DRUM_CRASH) ? 0.72f
		: 0.95f;
	return body * v->env * v->vel_gain * boost;
}

static inline float
mus_synth_fm_sample (doom_fm_voice_t *v, const doom_mus_chan_t *ch, float inv_sr)
{
	const fm_patch_t *p = &g_fm_patches[v->patch_idx];

	/* ADSR amplitude envelope */
	switch (v->env_stage) {
	case ENV_ATTACK:
		v->env += inv_sr / (p->attack > 0.001f ? p->attack : 0.001f);
		if (v->env >= 1.0f) {
			v->env = 1.0f;
			v->env_stage = ENV_DECAY;
		}
		break;
	case ENV_DECAY:
		v->env -= (1.0f - p->sustain) * (inv_sr / (p->decay > 0.005f ? p->decay : 0.005f));
		if (v->env <= p->sustain) {
			v->env = p->sustain;
			v->env_stage = ENV_SUSTAIN;
		}
		break;
	case ENV_SUSTAIN:
		if (p->sustain <= 0.002f) {
			v->active = false;
			v->env_stage = ENV_OFF;
			return 0.0f;
		}
		break;
	case ENV_RELEASE:
		v->env -= inv_sr / (p->release > 0.01f ? p->release : 0.01f);
		if (v->env <= 0.0008f) {
			v->active = false;
			v->env_stage = ENV_OFF;
			return 0.0f;
		}
		break;
	default:
		v->active = false;
		return 0.0f;
	}

	/* Modulator brightness decay toward sustain floor */
	if (v->mod_env > p->mod_sustain) {
		v->mod_env -= (v->mod_env - p->mod_sustain) * (inv_sr * 3.0f / (p->mod_decay > 0.01f ? p->mod_decay : 0.01f));
		if (v->mod_env < p->mod_sustain)
			v->mod_env = p->mod_sustain;
	}

	float freq = v->base_freq * ch->pitch_mult;
	if (freq < 18.0f) freq = 18.0f;
	if (freq > 14000.0f) freq = 14000.0f;

	float mod_inc = MUS_TWO_PI * (freq * p->mod_ratio) * inv_sr;
	float car_inc = MUS_TWO_PI * (freq * p->car_ratio) * inv_sr;

	v->mod_phase += mod_inc;
	if (v->mod_phase >= MUS_TWO_PI)
		v->mod_phase -= MUS_TWO_PI * floorf(v->mod_phase / MUS_TWO_PI);
	v->car_phase += car_inc;
	if (v->car_phase >= MUS_TWO_PI)
		v->car_phase -= MUS_TWO_PI * floorf(v->car_phase / MUS_TWO_PI);

	float m = sinf(v->mod_phase + p->feedback * v->mod_prev);
	v->mod_prev = m;

	float s = sinf(v->car_phase + m * p->mod_index * v->mod_env);
	if (p->wave_shape == 1u) {
		/* Warm asymmetric OPL overdrive for rock/metal guitars & heavy leads */
		s = tanhf(s * 1.85f + 0.14f * s * s);
	}

	return s * v->env * v->vel_gain * p->gain;
}

/* -------------------------------------------------------------------------
   Public API
   ------------------------------------------------------------------------- */

bool
egfx_doom_music_init (uint32_t sample_rate)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	if (sample_rate < 8000u)
		sample_rate = 44100u;
	g_mus.sample_rate = sample_rate;
	g_mus.inv_sr = 1.0f / (float) sample_rate;
	g_mus.samples_per_tick = (double) sample_rate / MUS_TICK_RATE;
	g_mus.tick_sample_acc = 0.0;
	g_mus.playing = false;
	g_mus.paused = false;
	g_mus.song = NULL;
	g_mus.pos = 0u;
	g_mus.delay_ticks = 0u;
	mus_reset_all_channels_locked();
	mus_clear_voices_locked();
	g_mus.inited = true;
	mus_mutex_unlock(&g_mus.mu);
	return true;
}

void
egfx_doom_music_shutdown (void)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	g_mus.playing = false;
	g_mus.paused = false;
	g_mus.song = NULL;
	g_mus.pos = 0u;
	g_mus.delay_ticks = 0u;
	mus_clear_voices_locked();
	g_mus.inited = false;
	mus_mutex_unlock(&g_mus.mu);
}

void
egfx_doom_music_set_volume (int volume)
{
	mus_ensure_mutex();
	if (volume < 0) volume = 0;
	if (volume > 127) volume = 127;
	mus_mutex_lock(&g_mus.mu);
	g_mus.music_vol = (float) volume / 127.0f;
	mus_mutex_unlock(&g_mus.mu);
}

void
egfx_doom_music_pause (void)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	g_mus.paused = true;
	mus_mutex_unlock(&g_mus.mu);
}

void
egfx_doom_music_resume (void)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	g_mus.paused = false;
	mus_mutex_unlock(&g_mus.mu);
}

void *
egfx_doom_music_register_song (const void *data, int len)
{
	if (!data || len < 16)
		return NULL;

	const uint8_t *b = (const uint8_t *) data;
	/* Authentic DOOM MUS header: "MUS\x1a" */
	if (b[0] != 'M' || b[1] != 'U' || b[2] != 'S' || b[3] != 0x1Au)
		return NULL;

	uint16_t score_len    = (uint16_t) (b[4]  | ((uint16_t) b[5]  << 8));
	uint16_t score_start  = (uint16_t) (b[6]  | ((uint16_t) b[7]  << 8));
	uint16_t channels     = (uint16_t) (b[8]  | ((uint16_t) b[9]  << 8));
	uint16_t sec_channels = (uint16_t) (b[10] | ((uint16_t) b[11] << 8));
	uint16_t instr_cnt    = (uint16_t) (b[12] | ((uint16_t) b[13] << 8));

	if (score_start < 16u || (int) score_start >= len)
		return NULL;

	uint32_t avail = (uint32_t) len - (uint32_t) score_start;
	uint32_t copy_len = (score_len > 0u && (uint32_t) score_len <= avail)
		? (uint32_t) score_len
		: avail;
	if (copy_len == 0u)
		return NULL;

	doom_mus_song_t *song = calloc(1u, sizeof *song);
	if (!song)
		return NULL;
	song->score = malloc(copy_len);
	if (!song->score) {
		free(song);
		return NULL;
	}
	memcpy(song->score, b + score_start, copy_len);
	song->score_len = copy_len;
	song->channels = channels;
	song->sec_channels = sec_channels;
	song->instr_cnt = instr_cnt;
	return song;
}

void
egfx_doom_music_unregister_song (void *handle)
{
	if (!handle)
		return;
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	if (g_mus.song == (doom_mus_song_t *) handle) {
		g_mus.song = NULL;
		g_mus.playing = false;
		g_mus.pos = 0u;
		g_mus.delay_ticks = 0u;
		mus_clear_voices_locked();
	}
	mus_mutex_unlock(&g_mus.mu);

	doom_mus_song_t *song = (doom_mus_song_t *) handle;
	free(song->score);
	free(song);
}

void
egfx_doom_music_play_song (void *handle, bool looping)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	mus_clear_voices_locked();
	mus_reset_all_channels_locked();
	g_mus.song = (doom_mus_song_t *) handle;
	g_mus.pos = 0u;
	g_mus.delay_ticks = 0u;
	g_mus.tick_sample_acc = 0.0;
	g_mus.looping = looping;
	g_mus.paused = false;
	g_mus.playing = (g_mus.song != NULL);
	mus_mutex_unlock(&g_mus.mu);
}

void
egfx_doom_music_stop_song (void)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	g_mus.playing = false;
	g_mus.paused = false;
	g_mus.pos = 0u;
	g_mus.delay_ticks = 0u;
	mus_clear_voices_locked();
	mus_mutex_unlock(&g_mus.mu);
}

bool
egfx_doom_music_is_playing (void)
{
	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);
	bool p = g_mus.playing;
	mus_mutex_unlock(&g_mus.mu);
	return p;
}

void
egfx_doom_music_poll (void)
{
	/* Sequencer stepping is driven sample-accurately inside egfx_doom_music_mix(). */
}

bool
egfx_doom_music_mix (float *mix_l, float *mix_r, uint32_t frames, bool audible)
{
	if (!mix_l || !mix_r || frames == 0u)
		return false;

	mus_ensure_mutex();
	mus_mutex_lock(&g_mus.mu);

	if (!g_mus.inited || g_mus.paused) {
		mus_mutex_unlock(&g_mus.mu);
		return false;
	}

	bool any_voice = false;
	for (int i = 0; i < MUS_MAX_VOICES; i++) {
		if (g_mus.voices[i].active) {
			any_voice = true;
			break;
		}
	}
	if (!g_mus.playing && !any_voice) {
		mus_mutex_unlock(&g_mus.mu);
		return false;
	}

	const float master = audible ? (g_mus.music_vol * MUS_MASTER_GAIN) : 0.0f;
	const float inv_sr = g_mus.inv_sr;
	bool produced = false;

	/* Precompute per-channel stereo gains whenever a tick updates controllers. */
	float chan_gl[MUS_MAX_CHANNELS];
	float chan_gr[MUS_MAX_CHANNELS];

	uint32_t done = 0u;
	while (done < frames) {
		if (g_mus.playing && g_mus.tick_sample_acc <= 0.0) {
			mus_process_tick_locked();
			g_mus.tick_sample_acc += g_mus.samples_per_tick;
		}

		uint32_t chunk = frames - done;
		if (g_mus.playing && g_mus.tick_sample_acc > 0.0) {
			uint32_t until_tick = (uint32_t) ceil(g_mus.tick_sample_acc);
			if (until_tick < 1u)
				until_tick = 1u;
			if (until_tick < chunk)
				chunk = until_tick;
		}

		if (master > 0.0005f) {
			for (int c = 0; c < MUS_MAX_CHANNELS; c++) {
				const doom_mus_chan_t *ch = &g_mus.chans[c];
				float cv = ((float) ch->volume / 127.0f) * ((float) ch->expression / 127.0f);
				float pan = (float) ch->pan / 127.0f;
				chan_gl[c] = cv * (0.30f + 0.70f * (1.0f - pan)) * master;
				chan_gr[c] = cv * (0.30f + 0.70f * pan) * master;
			}

			for (uint32_t i = 0u; i < chunk; i++) {
				float sl = 0.0f;
				float sr = 0.0f;
				for (int vi = 0; vi < MUS_MAX_VOICES; vi++) {
					doom_fm_voice_t *v = &g_mus.voices[vi];
					if (!v->active)
						continue;
					float s = v->is_drum
						? mus_synth_drum_sample(v, inv_sr, &g_mus.rng_state)
						: mus_synth_fm_sample(v, &g_mus.chans[v->ch], inv_sr);
					sl += s * chan_gl[v->ch];
					sr += s * chan_gr[v->ch];
				}
				if (sl != 0.0f || sr != 0.0f)
					produced = true;
				mix_l[done + i] += sl;
				mix_r[done + i] += sr;
			}
		} else {
			/* Keep envelopes advancing quietly when volume is 0 or muted. */
			for (int vi = 0; vi < MUS_MAX_VOICES; vi++) {
				doom_fm_voice_t *v = &g_mus.voices[vi];
				if (!v->active)
					continue;
				if (v->is_drum) {
					v->env *= expf(-v->drum_env_decay * ((float) chunk * inv_sr));
					if (v->env < 0.0015f) {
						v->active = false;
						v->env_stage = ENV_OFF;
					}
				} else if (v->env_stage == ENV_RELEASE) {
					const fm_patch_t *p = &g_fm_patches[v->patch_idx];
					v->env -= ((float) chunk * inv_sr) / (p->release > 0.01f ? p->release : 0.01f);
					if (v->env <= 0.0008f) {
						v->active = false;
						v->env_stage = ENV_OFF;
					}
				}
			}
		}

		if (g_mus.playing)
			g_mus.tick_sample_acc -= (double) chunk;
		done += chunk;
	}

	mus_mutex_unlock(&g_mus.mu);
	return produced;
}
