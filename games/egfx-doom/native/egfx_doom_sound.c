/* egfx_doom_sound.c --- Zero-SDL DOOM DMX SFX & MUS/FM music mixer over egfx-audio  -*- c-file-style: "linux" -*-

   Implements doomgeneric's `DG_sound_module` and `DG_music_module` by decoding
   vanilla DOOM WAD DMX format-3 digital SFX lumps alongside our pure-C11
   `MUS\x1a` 2-operator FM + percussion synthesizer (`egfx_doom_music.c`), and
   mixing them directly into `packages/egfx-audio`'s `egfx_audio_stream_t`.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "doomgeneric/doomtype.h"
#include "doomgeneric/i_sound.h"
#include "doomgeneric/w_wad.h"
#include "doomgeneric/z_zone.h"
#include "egfx_audio.h"
#include "egfx_doom_music.h"

#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define DOOM_AUDIO_RATE    44100u
#define DOOM_MAX_CHANNELS  16
#define DOOM_MIX_CHUNK     1260u /* ~1/35 sec @ 44100 Hz */

typedef struct {
	bool active;
	int lumpnum;
	const uint8_t *samples;
	uint32_t sample_count;
	double pos;
	double step;
	float gain_l;
	float gain_r;
} doom_sfx_chan_t;

static doom_sfx_chan_t g_chans[DOOM_MAX_CHANNELS];
static boolean g_use_sfx_prefix = true;
static egfx_audio_stream_t *g_audio_stream = NULL;
static atomic_int g_audio_muted = 0;
static float g_audio_volume = 0.8f;

static void
doom_audio_ensure_stream (void)
{
	if (!g_audio_stream) {
		g_audio_stream = egfx_audio_stream_create(DOOM_AUDIO_RATE);
		if (g_audio_stream) {
			egfx_audio_stream_set_mute(
				g_audio_stream,
				atomic_load_explicit(&g_audio_muted, memory_order_acquire) != 0);
			egfx_audio_stream_set_volume(g_audio_stream, g_audio_volume);
		}
	}
}

void
egfx_doom_audio_set_mute (bool muted)
{
	atomic_store_explicit(&g_audio_muted, muted ? 1 : 0, memory_order_release);
	if (g_audio_stream)
		egfx_audio_stream_set_mute(g_audio_stream, muted);
}

void
egfx_doom_audio_set_volume (float vol)
{
	if (vol < 0.0f) vol = 0.0f;
	if (vol > 1.0f) vol = 1.0f;
	g_audio_volume = vol;
	if (g_audio_stream)
		egfx_audio_stream_set_volume(g_audio_stream, vol);
}

void
egfx_doom_audio_clear (void)
{
	if (g_audio_stream)
		egfx_audio_stream_clear(g_audio_stream);
}

void
egfx_doom_audio_shutdown (void)
{
	memset(g_chans, 0, sizeof g_chans);
	egfx_doom_music_shutdown();
	if (g_audio_stream) {
		egfx_audio_stream_destroy(g_audio_stream);
		g_audio_stream = NULL;
	}
}

/* Mix one Doom tic (~1/35s) of active DMX SFX + MUS/FM music into egfx-audio. */
void
egfx_doom_audio_mix_tic (void)
{
	if (!g_audio_stream)
		return;
	float mix_l[DOOM_MIX_CHUNK];
	float mix_r[DOOM_MIX_CHUNK];
	bool sfx_any = false;
	for (int c = 0; c < DOOM_MAX_CHANNELS; c++) {
		if (g_chans[c].active) {
			sfx_any = true;
			break;
		}
	}

	memset(mix_l, 0, sizeof mix_l);
	memset(mix_r, 0, sizeof mix_r);

	if (sfx_any) {
		for (uint32_t i = 0; i < DOOM_MIX_CHUNK; i++) {
			float fl = 0.0f;
			float fr = 0.0f;
			for (int c = 0; c < DOOM_MAX_CHANNELS; c++) {
				doom_sfx_chan_t *ch = &g_chans[c];
				if (!ch->active)
					continue;
				uint32_t idx = (uint32_t) ch->pos;
				if (idx >= ch->sample_count) {
					ch->active = false;
					continue;
				}
				float s0 = ((float) ch->samples[idx] - 128.0f) / 128.0f;
				float s1 = (idx + 1u < ch->sample_count)
					? (((float) ch->samples[idx + 1u] - 128.0f) / 128.0f)
					: s0;
				float frac = (float) (ch->pos - (double) idx);
				float sample = s0 + (s1 - s0) * frac;
				fl += sample * ch->gain_l;
				fr += sample * ch->gain_r;
				ch->pos += ch->step;
			}
			mix_l[i] = fl;
			mix_r[i] = fr;
		}
	}

	bool audible = (atomic_load_explicit(&g_audio_muted, memory_order_acquire) == 0)
		&& !egfx_audio_get_global_mute();
	bool mus_any = egfx_doom_music_mix(mix_l, mix_r, DOOM_MIX_CHUNK, audible);

	if (!sfx_any && !mus_any)
		return; /* egfx_audio_stream_t emits clean silence when its ring is empty */

	int16_t out[DOOM_MIX_CHUNK * 2u];
	for (uint32_t i = 0; i < DOOM_MIX_CHUNK; i++) {
		/* Smooth analog-style soft clipping to int16 PCM */
		float sl = tanhf(mix_l[i]);
		float sr = tanhf(mix_r[i]);
		out[i * 2u + 0u] = (int16_t) (sl * 30000.0f);
		out[i * 2u + 1u] = (int16_t) (sr * 30000.0f);
	}
	egfx_audio_stream_push(g_audio_stream, out, DOOM_MIX_CHUNK);
}

static void
doom_sfx_calc_gains (int vol, int sep, float *gl, float *gr)
{
	/* Doom vol: 0..127, sep: 0 (left) .. 128 (center) .. 254 (right) */
	float v = (float) vol / 127.0f;
	if (v < 0.0f) v = 0.0f;
	if (v > 1.0f) v = 1.0f;
	float pan = ((float) sep - 128.0f) / 128.0f;
	if (pan < -1.0f) pan = -1.0f;
	if (pan > 1.0f) pan = 1.0f;
	float right_w = 0.5f * (1.0f + pan);
	float left_w  = 0.5f * (1.0f - pan);
	*gl = v * (0.35f + 0.65f * left_w);
	*gr = v * (0.35f + 0.65f * right_w);
}

static boolean
dg_snd_init (boolean use_sfx_prefix)
{
	g_use_sfx_prefix = use_sfx_prefix;
	memset(g_chans, 0, sizeof g_chans);
	doom_audio_ensure_stream();
	return true;
}

static void
dg_snd_shutdown (void)
{
	memset(g_chans, 0, sizeof g_chans);
	if (g_audio_stream)
		egfx_audio_stream_clear(g_audio_stream);
}

static int
dg_snd_get_lump (sfxinfo_t *sfx)
{
	char namebuf[16];
	if (!sfx || !sfx->name[0])
		return -1;
	if (g_use_sfx_prefix)
		snprintf(namebuf, sizeof namebuf, "ds%s", sfx->name);
	else
		snprintf(namebuf, sizeof namebuf, "%s", sfx->name);
	return W_GetNumForName(namebuf);
}

static void
dg_snd_update (void)
{
	/* Mixing is driven deterministically once per Doom tic from the engine loop. */
}

static void
dg_snd_update_params (int channel, int vol, int sep)
{
	if (channel < 0 || channel >= DOOM_MAX_CHANNELS || !g_chans[channel].active)
		return;
	doom_sfx_calc_gains(vol, sep, &g_chans[channel].gain_l, &g_chans[channel].gain_r);
}

static int
dg_snd_start (sfxinfo_t *sfxinfo, int channel, int vol, int sep)
{
	if (!sfxinfo || channel < 0 || channel >= DOOM_MAX_CHANNELS)
		return -1;
	int lumpnum = sfxinfo->lumpnum;
	if (lumpnum < 0)
		return -1;
	int lumplen = W_LumpLength(lumpnum);
	if (lumplen < 16)
		return -1;
	const uint8_t *data = (const uint8_t *) W_CacheLumpNum(lumpnum, PU_STATIC);
	if (!data)
		return -1;

	/* DMX sound lump format 3: u16 fmt(3), u16 rate, u32 count, 16 pad + pcm + 16 pad */
	uint16_t fmt = (uint16_t) (data[0] | ((uint16_t) data[1] << 8));
	uint16_t rate = (uint16_t) (data[2] | ((uint16_t) data[3] << 8));
	uint32_t count = (uint32_t) data[4]
		| ((uint32_t) data[5] << 8)
		| ((uint32_t) data[6] << 16)
		| ((uint32_t) data[7] << 24);
	if (fmt != 3u || rate < 4000u || count <= 32u)
		return -1;
	if ((size_t) lumplen < 8u + (size_t) count)
		count = (uint32_t) (lumplen - 8);
	if (count <= 32u)
		return -1;

	doom_sfx_chan_t *ch = &g_chans[channel];
	ch->active = true;
	ch->lumpnum = lumpnum;
	ch->samples = data + 8u + 16u;
	ch->sample_count = count - 32u;
	ch->pos = 0.0;
	ch->step = (double) rate / (double) DOOM_AUDIO_RATE;
	doom_sfx_calc_gains(vol, sep, &ch->gain_l, &ch->gain_r);
	return channel;
}

static void
dg_snd_stop (int channel)
{
	if (channel >= 0 && channel < DOOM_MAX_CHANNELS)
		g_chans[channel].active = false;
}

static boolean
dg_snd_is_playing (int channel)
{
	if (channel < 0 || channel >= DOOM_MAX_CHANNELS)
		return false;
	return g_chans[channel].active ? true : false;
}

static void
dg_snd_cache (sfxinfo_t *sounds, int num_sounds)
{
	(void) sounds; (void) num_sounds;
}

static snddevice_t g_doom_sound_devices[] = {
	SNDDEVICE_SB,
	SNDDEVICE_PAS,
	SNDDEVICE_GUS,
	SNDDEVICE_WAVEBLASTER,
	SNDDEVICE_SOUNDCANVAS,
	SNDDEVICE_AWE32,
};

sound_module_t DG_sound_module = {
	.sound_devices     = g_doom_sound_devices,
	.num_sound_devices = (int) (sizeof(g_doom_sound_devices) / sizeof(g_doom_sound_devices[0])),
	.Init              = dg_snd_init,
	.Shutdown          = dg_snd_shutdown,
	.GetSfxLumpNum     = dg_snd_get_lump,
	.Update            = dg_snd_update,
	.UpdateSoundParams = dg_snd_update_params,
	.StartSound        = dg_snd_start,
	.StopSound         = dg_snd_stop,
	.SoundIsPlaying    = dg_snd_is_playing,
	.CacheSounds       = dg_snd_cache,
};

/* Pure-C11 DOOM MUS sequencer + 2-op FM & percussion synthesizer */
static boolean
dg_mus_init (void)
{
	doom_audio_ensure_stream();
	return egfx_doom_music_init(DOOM_AUDIO_RATE) ? true : false;
}

static void
dg_mus_shutdown (void)
{
	egfx_doom_music_shutdown();
}

static void
dg_mus_set_vol (int vol)
{
	egfx_doom_music_set_volume(vol);
}

static void
dg_mus_pause (void)
{
	egfx_doom_music_pause();
}

static void
dg_mus_resume (void)
{
	egfx_doom_music_resume();
}

static void *
dg_mus_reg (void *data, int len)
{
	return egfx_doom_music_register_song(data, len);
}

static void
dg_mus_unreg (void *h)
{
	egfx_doom_music_unregister_song(h);
}

static void
dg_mus_play (void *h, boolean loop)
{
	egfx_doom_music_play_song(h, loop != 0);
}

static void
dg_mus_stop (void)
{
	egfx_doom_music_stop_song();
}

static boolean
dg_mus_playing (void)
{
	return egfx_doom_music_is_playing() ? true : false;
}

static void
dg_mus_poll (void)
{
	egfx_doom_music_poll();
}

static snddevice_t g_doom_music_devices[] = {
	SNDDEVICE_SB,
	SNDDEVICE_ADLIB,
	SNDDEVICE_GENMIDI,
};

music_module_t DG_music_module = {
	.sound_devices     = g_doom_music_devices,
	.num_sound_devices = (int) (sizeof(g_doom_music_devices) / sizeof(g_doom_music_devices[0])),
	.Init              = dg_mus_init,
	.Shutdown          = dg_mus_shutdown,
	.SetMusicVolume    = dg_mus_set_vol,
	.PauseMusic        = dg_mus_pause,
	.ResumeMusic       = dg_mus_resume,
	.RegisterSong      = dg_mus_reg,
	.UnRegisterSong    = dg_mus_unreg,
	.PlaySong          = dg_mus_play,
	.StopSong          = dg_mus_stop,
	.MusicIsPlaying    = dg_mus_playing,
	.Poll              = dg_mus_poll,
};
