/* egfx_retro_audio.h --- Lock-free SPSC PCM audio sink (OS native)  -*- c-file-style: "linux" -*-

   Generic stereo int16 PCM playback sink with lock-free ring buffer, mute,
   and volume control.  Zero dependency on Libretro or Emacs so it can be
   extracted directly into a shared game helper library when needed.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_RETRO_AUDIO_H
#define EGFX_RETRO_AUDIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct egfx_retro_audio egfx_retro_audio_t;

egfx_retro_audio_t *egfx_retro_audio_create (uint32_t sample_rate);
void egfx_retro_audio_destroy (egfx_retro_audio_t *a);
void egfx_retro_audio_push (egfx_retro_audio_t *a, const int16_t *stereo_frames,
                            size_t frame_count);
void egfx_retro_audio_clear (egfx_retro_audio_t *a);
void egfx_retro_audio_set_mute (egfx_retro_audio_t *a, bool mute);
bool egfx_retro_audio_get_mute (const egfx_retro_audio_t *a);
void egfx_retro_audio_set_volume (egfx_retro_audio_t *a, float volume);
float egfx_retro_audio_get_volume (const egfx_retro_audio_t *a);
uint32_t egfx_retro_audio_sample_rate (const egfx_retro_audio_t *a);

#endif /* EGFX_RETRO_AUDIO_H */
