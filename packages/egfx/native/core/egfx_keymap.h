/* egfx_keymap.h --- Cross-platform physical key normalization to USB HID  -*- c-file-style: "linux" -*-

   Maps macOS Carbon keycodes, Windows Set-1 scancodes (+ extended bit),
   and Linux X11/evdev keycodes into canonical `egfx_key_t' (USB HID Usage
   Page 0x07) so all native providers and Elisp handlers receive identical
   physical key codes on every OS.

   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_KEYMAP_H
#define EGFX_KEYMAP_H

#include "egfx_abi.h"

static inline uint32_t
egfx_key_from_macos (uint16_t vk)
{
	switch (vk) {
	case 0:   return EGFX_KEY_A;
	case 1:   return EGFX_KEY_S;
	case 2:   return EGFX_KEY_D;
	case 3:   return EGFX_KEY_F;
	case 4:   return EGFX_KEY_H;
	case 5:   return EGFX_KEY_G;
	case 6:   return EGFX_KEY_Z;
	case 7:   return EGFX_KEY_X;
	case 8:   return EGFX_KEY_C;
	case 9:   return EGFX_KEY_V;
	case 11:  return EGFX_KEY_B;
	case 12:  return EGFX_KEY_Q;
	case 13:  return EGFX_KEY_W;
	case 14:  return EGFX_KEY_E;
	case 15:  return EGFX_KEY_R;
	case 16:  return EGFX_KEY_Y;
	case 17:  return EGFX_KEY_T;
	case 18:  return EGFX_KEY_1;
	case 19:  return EGFX_KEY_2;
	case 20:  return EGFX_KEY_3;
	case 21:  return EGFX_KEY_4;
	case 22:  return EGFX_KEY_6;
	case 23:  return EGFX_KEY_5;
	case 24:  return EGFX_KEY_EQUAL;
	case 25:  return EGFX_KEY_9;
	case 26:  return EGFX_KEY_7;
	case 27:  return EGFX_KEY_MINUS;
	case 28:  return EGFX_KEY_8;
	case 29:  return EGFX_KEY_0;
	case 30:  return EGFX_KEY_RBRACKET;
	case 31:  return EGFX_KEY_O;
	case 32:  return EGFX_KEY_U;
	case 33:  return EGFX_KEY_LBRACKET;
	case 34:  return EGFX_KEY_I;
	case 35:  return EGFX_KEY_P;
	case 36:  return EGFX_KEY_ENTER;
	case 37:  return EGFX_KEY_L;
	case 38:  return EGFX_KEY_J;
	case 39:  return EGFX_KEY_APOSTROPHE;
	case 40:  return EGFX_KEY_K;
	case 41:  return EGFX_KEY_SEMICOLON;
	case 42:  return EGFX_KEY_BACKSLASH;
	case 43:  return EGFX_KEY_COMMA;
	case 44:  return EGFX_KEY_SLASH;
	case 45:  return EGFX_KEY_N;
	case 46:  return EGFX_KEY_M;
	case 47:  return EGFX_KEY_PERIOD;
	case 48:  return EGFX_KEY_TAB;
	case 49:  return EGFX_KEY_SPACE;
	case 50:  return EGFX_KEY_GRAVE;
	case 51:  return EGFX_KEY_BACKSPACE;
	case 53:  return EGFX_KEY_ESCAPE;
	case 54:  return EGFX_KEY_RSUPER;
	case 55:  return EGFX_KEY_LSUPER;
	case 56:  return EGFX_KEY_LSHIFT;
	case 58:  return EGFX_KEY_LALT;
	case 59:  return EGFX_KEY_LCTRL;
	case 60:  return EGFX_KEY_RSHIFT;
	case 61:  return EGFX_KEY_RALT;
	case 62:  return EGFX_KEY_RCTRL;
	case 76:  return EGFX_KEY_ENTER;
	case 96:  return EGFX_KEY_F5;
	case 97:  return EGFX_KEY_F6;
	case 98:  return EGFX_KEY_F7;
	case 99:  return EGFX_KEY_F3;
	case 100: return EGFX_KEY_F8;
	case 101: return EGFX_KEY_F9;
	case 103: return EGFX_KEY_F11;
	case 109: return EGFX_KEY_F10;
	case 111: return EGFX_KEY_F12;
	case 115: return EGFX_KEY_HOME;
	case 116: return EGFX_KEY_PAGEUP;
	case 117: return EGFX_KEY_DELETE;
	case 118: return EGFX_KEY_F4;
	case 119: return EGFX_KEY_END;
	case 120: return EGFX_KEY_F2;
	case 121: return EGFX_KEY_PAGEDOWN;
	case 122: return EGFX_KEY_F1;
	case 123: return EGFX_KEY_LEFT;
	case 124: return EGFX_KEY_RIGHT;
	case 125: return EGFX_KEY_DOWN;
	case 126: return EGFX_KEY_UP;
	default:  return EGFX_KEY_UNKNOWN;
	}
}

static inline uint32_t
egfx_key_from_win32 (uint32_t sc, bool extended)
{
	if (extended) {
		switch (sc) {
		case 0x1C: return EGFX_KEY_ENTER;
		case 0x1D: return EGFX_KEY_RCTRL;
		case 0x35: return EGFX_KEY_SLASH;
		case 0x38: return EGFX_KEY_RALT;
		case 0x47: return EGFX_KEY_HOME;
		case 0x48: return EGFX_KEY_UP;
		case 0x49: return EGFX_KEY_PAGEUP;
		case 0x4B: return EGFX_KEY_LEFT;
		case 0x4D: return EGFX_KEY_RIGHT;
		case 0x4F: return EGFX_KEY_END;
		case 0x50: return EGFX_KEY_DOWN;
		case 0x51: return EGFX_KEY_PAGEDOWN;
		case 0x52: return EGFX_KEY_INSERT;
		case 0x53: return EGFX_KEY_DELETE;
		case 0x5B: return EGFX_KEY_LSUPER;
		case 0x5C: return EGFX_KEY_RSUPER;
		default:   return EGFX_KEY_UNKNOWN;
		}
	}
	switch (sc) {
	case 0x01: return EGFX_KEY_ESCAPE;
	case 0x02: return EGFX_KEY_1;
	case 0x03: return EGFX_KEY_2;
	case 0x04: return EGFX_KEY_3;
	case 0x05: return EGFX_KEY_4;
	case 0x06: return EGFX_KEY_5;
	case 0x07: return EGFX_KEY_6;
	case 0x08: return EGFX_KEY_7;
	case 0x09: return EGFX_KEY_8;
	case 0x0A: return EGFX_KEY_9;
	case 0x0B: return EGFX_KEY_0;
	case 0x0C: return EGFX_KEY_MINUS;
	case 0x0D: return EGFX_KEY_EQUAL;
	case 0x0E: return EGFX_KEY_BACKSPACE;
	case 0x0F: return EGFX_KEY_TAB;
	case 0x10: return EGFX_KEY_Q;
	case 0x11: return EGFX_KEY_W;
	case 0x12: return EGFX_KEY_E;
	case 0x13: return EGFX_KEY_R;
	case 0x14: return EGFX_KEY_T;
	case 0x15: return EGFX_KEY_Y;
	case 0x16: return EGFX_KEY_U;
	case 0x17: return EGFX_KEY_I;
	case 0x18: return EGFX_KEY_O;
	case 0x19: return EGFX_KEY_P;
	case 0x1A: return EGFX_KEY_LBRACKET;
	case 0x1B: return EGFX_KEY_RBRACKET;
	case 0x1C: return EGFX_KEY_ENTER;
	case 0x1D: return EGFX_KEY_LCTRL;
	case 0x1E: return EGFX_KEY_A;
	case 0x1F: return EGFX_KEY_S;
	case 0x20: return EGFX_KEY_D;
	case 0x21: return EGFX_KEY_F;
	case 0x22: return EGFX_KEY_G;
	case 0x23: return EGFX_KEY_H;
	case 0x24: return EGFX_KEY_J;
	case 0x25: return EGFX_KEY_K;
	case 0x26: return EGFX_KEY_L;
	case 0x27: return EGFX_KEY_SEMICOLON;
	case 0x28: return EGFX_KEY_APOSTROPHE;
	case 0x29: return EGFX_KEY_GRAVE;
	case 0x2A: return EGFX_KEY_LSHIFT;
	case 0x2B: return EGFX_KEY_BACKSLASH;
	case 0x2C: return EGFX_KEY_Z;
	case 0x2D: return EGFX_KEY_X;
	case 0x2E: return EGFX_KEY_C;
	case 0x2F: return EGFX_KEY_V;
	case 0x30: return EGFX_KEY_B;
	case 0x31: return EGFX_KEY_N;
	case 0x32: return EGFX_KEY_M;
	case 0x33: return EGFX_KEY_COMMA;
	case 0x34: return EGFX_KEY_PERIOD;
	case 0x35: return EGFX_KEY_SLASH;
	case 0x36: return EGFX_KEY_RSHIFT;
	case 0x38: return EGFX_KEY_LALT;
	case 0x39: return EGFX_KEY_SPACE;
	case 0x3B: return EGFX_KEY_F1;
	case 0x3C: return EGFX_KEY_F2;
	case 0x3D: return EGFX_KEY_F3;
	case 0x3E: return EGFX_KEY_F4;
	case 0x3F: return EGFX_KEY_F5;
	case 0x40: return EGFX_KEY_F6;
	case 0x41: return EGFX_KEY_F7;
	case 0x42: return EGFX_KEY_F8;
	case 0x43: return EGFX_KEY_F9;
	case 0x44: return EGFX_KEY_F10;
	case 0x57: return EGFX_KEY_F11;
	case 0x58: return EGFX_KEY_F12;
	default:   return EGFX_KEY_UNKNOWN;
	}
}

static inline uint32_t
egfx_key_from_x11 (uint32_t x11_keycode)
{
	if (x11_keycode < 8u)
		return EGFX_KEY_UNKNOWN;
	uint32_t ev = x11_keycode - 8u; /* Linux evdev KEY_* */
	switch (ev) {
	case 1:   return EGFX_KEY_ESCAPE;
	case 2:   return EGFX_KEY_1;
	case 3:   return EGFX_KEY_2;
	case 4:   return EGFX_KEY_3;
	case 5:   return EGFX_KEY_4;
	case 6:   return EGFX_KEY_5;
	case 7:   return EGFX_KEY_6;
	case 8:   return EGFX_KEY_7;
	case 9:   return EGFX_KEY_8;
	case 10:  return EGFX_KEY_9;
	case 11:  return EGFX_KEY_0;
	case 12:  return EGFX_KEY_MINUS;
	case 13:  return EGFX_KEY_EQUAL;
	case 14:  return EGFX_KEY_BACKSPACE;
	case 15:  return EGFX_KEY_TAB;
	case 16:  return EGFX_KEY_Q;
	case 17:  return EGFX_KEY_W;
	case 18:  return EGFX_KEY_E;
	case 19:  return EGFX_KEY_R;
	case 20:  return EGFX_KEY_T;
	case 21:  return EGFX_KEY_Y;
	case 22:  return EGFX_KEY_U;
	case 23:  return EGFX_KEY_I;
	case 24:  return EGFX_KEY_O;
	case 25:  return EGFX_KEY_P;
	case 26:  return EGFX_KEY_LBRACKET;
	case 27:  return EGFX_KEY_RBRACKET;
	case 28:  return EGFX_KEY_ENTER;
	case 29:  return EGFX_KEY_LCTRL;
	case 30:  return EGFX_KEY_A;
	case 31:  return EGFX_KEY_S;
	case 32:  return EGFX_KEY_D;
	case 33:  return EGFX_KEY_F;
	case 34:  return EGFX_KEY_G;
	case 35:  return EGFX_KEY_H;
	case 36:  return EGFX_KEY_J;
	case 37:  return EGFX_KEY_K;
	case 38:  return EGFX_KEY_L;
	case 39:  return EGFX_KEY_SEMICOLON;
	case 40:  return EGFX_KEY_APOSTROPHE;
	case 41:  return EGFX_KEY_GRAVE;
	case 42:  return EGFX_KEY_LSHIFT;
	case 43:  return EGFX_KEY_BACKSLASH;
	case 44:  return EGFX_KEY_Z;
	case 45:  return EGFX_KEY_X;
	case 46:  return EGFX_KEY_C;
	case 47:  return EGFX_KEY_V;
	case 48:  return EGFX_KEY_B;
	case 49:  return EGFX_KEY_N;
	case 50:  return EGFX_KEY_M;
	case 51:  return EGFX_KEY_COMMA;
	case 52:  return EGFX_KEY_PERIOD;
	case 53:  return EGFX_KEY_SLASH;
	case 54:  return EGFX_KEY_RSHIFT;
	case 56:  return EGFX_KEY_LALT;
	case 57:  return EGFX_KEY_SPACE;
	case 59:  return EGFX_KEY_F1;
	case 60:  return EGFX_KEY_F2;
	case 61:  return EGFX_KEY_F3;
	case 62:  return EGFX_KEY_F4;
	case 63:  return EGFX_KEY_F5;
	case 64:  return EGFX_KEY_F6;
	case 65:  return EGFX_KEY_F7;
	case 66:  return EGFX_KEY_F8;
	case 67:  return EGFX_KEY_F9;
	case 68:  return EGFX_KEY_F10;
	case 87:  return EGFX_KEY_F11;
	case 88:  return EGFX_KEY_F12;
	case 96:  return EGFX_KEY_ENTER;
	case 97:  return EGFX_KEY_RCTRL;
	case 100: return EGFX_KEY_RALT;
	case 102: return EGFX_KEY_HOME;
	case 103: return EGFX_KEY_UP;
	case 104: return EGFX_KEY_PAGEUP;
	case 105: return EGFX_KEY_LEFT;
	case 106: return EGFX_KEY_RIGHT;
	case 107: return EGFX_KEY_END;
	case 108: return EGFX_KEY_DOWN;
	case 109: return EGFX_KEY_PAGEDOWN;
	case 110: return EGFX_KEY_INSERT;
	case 111: return EGFX_KEY_DELETE;
	case 125: return EGFX_KEY_LSUPER;
	case 126: return EGFX_KEY_RSUPER;
	default:  return EGFX_KEY_UNKNOWN;
	}
}

#endif /* EGFX_KEYMAP_H */
