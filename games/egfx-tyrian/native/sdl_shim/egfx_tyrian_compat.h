/* egfx_tyrian_compat.h --- Process-safe exit/atexit interception for OpenTyrian  -*- c-file-style: "linux" -*-

   Force-included before OpenTyrian upstream C files so that `exit()' and
   `atexit()' route safely into the egfx-tyrian worker's `setjmp'/`longjmp'
   barrier and can never terminate the host Emacs process.

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef EGFX_TYRIAN_COMPAT_H
#define EGFX_TYRIAN_COMPAT_H

#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

void egfx_tyrian_exit (int code);
int  egfx_tyrian_atexit (void (*func)(void));

#ifdef __cplusplus
}
#endif

#define exit(code) egfx_tyrian_exit(code)
#define atexit(fn) egfx_tyrian_atexit(fn)

#endif /* EGFX_TYRIAN_COMPAT_H */
