/* egfx_retro_demo.h --- Built-in HD 960x600 60 FPS modern arcade demo core  -*- c-file-style: "linux" -*-

   Anti-aliased SDF arcade showcase with frosted-glass bricks, dynamic radial
   ball lighting, shockwave ripples, glowing particles, geometric vector HUD,
   synthesized sound effects, and full binary save/load state serialization.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_RETRO_DEMO_H
#define EGFX_RETRO_DEMO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define EGFX_DEMO_W 960
#define EGFX_DEMO_H 600
#define EGFX_DEMO_AUDIO_RATE 48000u
#define EGFX_DEMO_AUDIO_FRAMES 800u /* 48000 / 60 */

typedef struct egfx_retro_demo egfx_retro_demo_t;

egfx_retro_demo_t *egfx_retro_demo_create (void);
void egfx_retro_demo_destroy (egfx_retro_demo_t *d);
void egfx_retro_demo_reset (egfx_retro_demo_t *d);

/* Advance 1 frame at 60 Hz using Libretro joypad bitmask (`1 << RETRO_DEVICE_ID_JOYPAD_*`).
   Writes 960x600 RGBA8 pixels into `out_rgba' and 800 stereo s16 frames into `out_pcm'. */
void egfx_retro_demo_step (egfx_retro_demo_t *d, uint16_t joypad_mask,
                           uint8_t *out_rgba, int16_t *out_pcm);

size_t egfx_retro_demo_serialize_size (void);
bool egfx_retro_demo_serialize (const egfx_retro_demo_t *d, void *dst, size_t size);
bool egfx_retro_demo_unserialize (egfx_retro_demo_t *d, const void *src, size_t size);

#endif /* EGFX_RETRO_DEMO_H */
