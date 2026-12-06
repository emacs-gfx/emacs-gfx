/* egfx_doom_music.h --- Pure-C11 DOOM MUS sequencer & 2-op FM synthesizer  -*- c-file-style: "linux" -*-

   Zero-dependency DOOM `MUS\x1a` music parser, 140 Hz event sequencer,
   16-voice polyphonic 2-operator OPL2-style FM synthesizer (General MIDI
   instrument family mapping), and synthesized channel-15 percussion engine.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_DOOM_MUSIC_H
#define EGFX_DOOM_MUSIC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Initialize music subsystem at SAMPLE_RATE Hz (e.g. 44100). */
bool  egfx_doom_music_init (uint32_t sample_rate);

/* Stop playback and release internal synthesizer state. */
void  egfx_doom_music_shutdown (void);

/* Set music volume in DOOM range 0..127. */
void  egfx_doom_music_set_volume (int volume);

/* Pause / resume active MUS playback. */
void  egfx_doom_music_pause (void);
void  egfx_doom_music_resume (void);

/* Parse and copy a DOOM `MUS\x1a` lump into an owned song handle, or NULL. */
void *egfx_doom_music_register_song (const void *data, int len);

/* Stop if currently playing and free a registered song handle. */
void  egfx_doom_music_unregister_song (void *handle);

/* Start playing a registered song handle (looping if LOOPING is true). */
void  egfx_doom_music_play_song (void *handle, bool looping);

/* Stop current song immediately. */
void  egfx_doom_music_stop_song (void);

/* Query whether a song is currently active (playing and not ended). */
bool  egfx_doom_music_is_playing (void);

/* Periodic poll hook invoked by Doom's I_UpdateSound(). */
void  egfx_doom_music_poll (void);

/* Advance sequencer by FRAMES stereo samples and accumulate float audio into
   MIX_L / MIX_R when AUDIBLE is true.  Returns true if non-silent audio was
   accumulated into MIX_L / MIX_R. */
bool  egfx_doom_music_mix (float *mix_l, float *mix_r, uint32_t frames, bool audible);

#ifdef __cplusplus
}
#endif

#endif /* EGFX_DOOM_MUSIC_H */
