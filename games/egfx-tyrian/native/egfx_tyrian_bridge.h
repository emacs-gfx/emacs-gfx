/* egfx_tyrian_bridge.h --- Internal bridge between SDL shim and egfx ABI provider  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef EGFX_TYRIAN_BRIDGE_H
#define EGFX_TYRIAN_BRIDGE_H

#include "sdl_shim/SDL.h"
#include "egfx_abi.h"

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Video presentation hook called by SDL_RenderPresent. */
void egfx_tyrian_present_rgb0 (const uint32_t *rgb0_pixels, int width, int height);

/* Timing / pause / shutdown helpers implemented in egfx_tyrian_module.c. */
double egfx_tyrian_now_sec (void);
bool   egfx_tyrian_is_paused (void);
bool   egfx_tyrian_should_stop (void);
void   egfx_tyrian_wait_while_paused (void);
void   egfx_tyrian_sleep_ms (uint32_t ms);

/* Base path for portable save/config directory (`save_dir/`). */
void egfx_tyrian_get_save_dir (char *buf, size_t cap);

/* Record fatal error message from OpenTyrian `logFatal'. */
void egfx_tyrian_record_fatal (const char *msg);

/* Input event queue & text input state. */
void egfx_tyrian_enqueue_event (const SDL_Event *ev);
bool egfx_tyrian_dequeue_event (SDL_Event *out_ev);
void egfx_tyrian_set_text_input (bool active);
bool egfx_tyrian_text_input_active (void);
SDL_Keycode egfx_tyrian_scancode_to_keycode (SDL_Scancode sc);

/* Audio controls from provider -> shim. */
void egfx_tyrian_audio_set_mute (bool muted);
void egfx_tyrian_audio_set_volume (float vol);
void egfx_tyrian_audio_set_host_paused (bool paused);
void egfx_tyrian_audio_clear (void);
bool egfx_tyrian_audio_ready (void);
void egfx_tyrian_audio_suspend (void);
void egfx_tyrian_audio_resume_if_open (void);

/* Surface window size helper for mouse coordinate mapping. */
void egfx_tyrian_get_window_size (int *out_w, int *out_h);

/* Process-safe exit hook (calls longjmp back to worker barrier). */
void egfx_tyrian_exit (int code);
int  egfx_tyrian_atexit (void (*func)(void));

#ifdef __cplusplus
}
#endif

#endif /* EGFX_TYRIAN_BRIDGE_H */
