/* SDL_endian.h --- Minimal zero-SDL endian helpers for OpenTyrian  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef EGFX_TYRIAN_SDL_ENDIAN_H
#define EGFX_TYRIAN_SDL_ENDIAN_H

#include "SDL_types.h"

#define SDL_LIL_ENDIAN 1234
#define SDL_BIG_ENDIAN 4321

#if defined(__BYTE_ORDER__) && defined(__ORDER_BIG_ENDIAN__) && (__BYTE_ORDER__ == __ORDER_BIG_ENDIAN__)
#  define SDL_BYTEORDER SDL_BIG_ENDIAN
#else
#  define SDL_BYTEORDER SDL_LIL_ENDIAN
#endif

static inline Uint16 egfx_sdl_swap16 (Uint16 x)
{
	return (Uint16) ((x << 8) | (x >> 8));
}

static inline Uint32 egfx_sdl_swap32 (Uint32 x)
{
	return ((x << 24)
	        | ((x << 8) & 0x00FF0000u)
	        | ((x >> 8) & 0x0000FF00u)
	        | (x >> 24));
}

#if SDL_BYTEORDER == SDL_LIL_ENDIAN
#  define SDL_SwapLE16(X) ((Uint16)(X))
#  define SDL_SwapLE32(X) ((Uint32)(X))
#  define SDL_SwapBE16(X) egfx_sdl_swap16((Uint16)(X))
#  define SDL_SwapBE32(X) egfx_sdl_swap32((Uint32)(X))
#else
#  define SDL_SwapLE16(X) egfx_sdl_swap16((Uint16)(X))
#  define SDL_SwapLE32(X) egfx_sdl_swap32((Uint32)(X))
#  define SDL_SwapBE16(X) ((Uint16)(X))
#  define SDL_SwapBE32(X) ((Uint32)(X))
#endif

#endif /* EGFX_TYRIAN_SDL_ENDIAN_H */
