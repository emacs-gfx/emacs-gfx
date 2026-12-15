/* egfx_gamepad_macos.m --- Native macOS GameController backend  -*- objc -*-

   Uses Apple's built-in GameController.framework (supports Xbox, DualSense,
   DualShock 4, Switch Pro, 8BitDo, and MFi controllers with zero external
   dependencies).  Polling timer runs on the main queue ONLY while active game
   surfaces exist (0% idle CPU otherwise).

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include "egfx_gamepad.h"
#include <string.h>

static dispatch_source_t g_mac_gp_timer = nil;

bool
egfx_gamepad_os_supported (void)
{
	return true;
}

void
egfx_gamepad_os_start (void)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		if (g_mac_gp_timer)
			return;
		dispatch_source_t t = dispatch_source_create(
			DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
		uint64_t ns = 8ULL * NSEC_PER_MSEC; /* ~125 Hz low-latency poll */
		dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), ns, ns / 4);
		dispatch_source_set_event_handler(t, ^{
			egfx_gamepad_tick();
		});
		g_mac_gp_timer = t;
		dispatch_resume(t);
	});
}

void
egfx_gamepad_os_stop (void)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		if (g_mac_gp_timer) {
			dispatch_source_cancel(g_mac_gp_timer);
			g_mac_gp_timer = nil;
		}
	});
}

static bool
mac_has_nintendo_diamond (GCController *c)
{
	NSString *cat = nil;
	if (@available(macOS 12.0, *))
		cat = c.productCategory;
	NSString *name = c.vendorName;
	NSArray<NSString *> *vals = @[ cat ?: @"", name ?: @"" ];
	for (NSString *s in vals) {
		if (s.length == 0)
			continue;
		if ([s hasSuffix:@"(L)"] || [s hasSuffix:@"(R)"])
			return false;
	}
	for (NSString *s in vals) {
		if (s.length == 0)
			continue;
		if ([s rangeOfString:@"Nintendo" options:NSCaseInsensitiveSearch].location != NSNotFound
		    || [s rangeOfString:@"Joy-Con" options:NSCaseInsensitiveSearch].location != NSNotFound
		    || [s rangeOfString:@"Switch" options:NSCaseInsensitiveSearch].location != NSNotFound
		    || [s rangeOfString:@"Pro Controller" options:NSCaseInsensitiveSearch].location != NSNotFound
		    || [s rangeOfString:@"SNES" options:NSCaseInsensitiveSearch].location != NSNotFound
		    || [s rangeOfString:@"Famicom" options:NSCaseInsensitiveSearch].location != NSNotFound)
			return true;
	}
	return false;
}

void
egfx_gamepad_os_poll (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS])
{
	@autoreleasepool {
		NSArray<GCController *> *ctrls = [GCController controllers];
		if (!ctrls || ctrls.count == 0)
			return;

		int idx = 0;
		for (GCController *c in ctrls) {
			if (idx >= EGFX_MAX_GAMEPADS)
				break;
			if (!c.extendedGamepad && !c.microGamepad)
				continue;

			egfx_gamepad_pad_t *p = &out[idx++];
			p->connected = true;
			NSString *vname = c.vendorName ?: @"Gamepad";
			const char *u = [vname UTF8String];
			if (u)
				strncpy(p->name, u, sizeof(p->name) - 1);

			uint32_t mask = 0u;
			GCExtendedGamepad *eg = c.extendedGamepad;
			if (eg) {
				/* Apple GameController reports Switch Pro & paired Joy-Con (L/R)
				   face buttons by printed label (A=East, B=South, X=North, Y=West)
				   rather than Xbox diamond position; normalize to canonical
				   physical positions per `egfx_abi.h' (matching SDL_mfijoystick). */
				if (mac_has_nintendo_diamond(c)) {
					if (eg.buttonB.pressed) mask |= (1u << EGFX_GP_BTN_SOUTH);
					if (eg.buttonA.pressed) mask |= (1u << EGFX_GP_BTN_EAST);
					if (eg.buttonY.pressed) mask |= (1u << EGFX_GP_BTN_WEST);
					if (eg.buttonX.pressed) mask |= (1u << EGFX_GP_BTN_NORTH);
				} else {
					if (eg.buttonA.pressed) mask |= (1u << EGFX_GP_BTN_SOUTH);
					if (eg.buttonB.pressed) mask |= (1u << EGFX_GP_BTN_EAST);
					if (eg.buttonX.pressed) mask |= (1u << EGFX_GP_BTN_WEST);
					if (eg.buttonY.pressed) mask |= (1u << EGFX_GP_BTN_NORTH);
				}
				if (eg.leftShoulder.pressed)     mask |= (1u << EGFX_GP_BTN_L1);
				if (eg.rightShoulder.pressed)    mask |= (1u << EGFX_GP_BTN_R1);
				if (eg.leftTrigger.value > 0.35f)  mask |= (1u << EGFX_GP_BTN_L2);
				if (eg.rightTrigger.value > 0.35f) mask |= (1u << EGFX_GP_BTN_R2);
				if (eg.buttonOptions && eg.buttonOptions.pressed)
					mask |= (1u << EGFX_GP_BTN_SELECT);
				if (eg.buttonMenu.pressed)       mask |= (1u << EGFX_GP_BTN_START);
				if (eg.leftThumbstickButton && eg.leftThumbstickButton.pressed)
					mask |= (1u << EGFX_GP_BTN_L3);
				if (eg.rightThumbstickButton && eg.rightThumbstickButton.pressed)
					mask |= (1u << EGFX_GP_BTN_R3);
				if (eg.dpad.up.pressed)          mask |= (1u << EGFX_GP_BTN_DPAD_UP);
				if (eg.dpad.down.pressed)        mask |= (1u << EGFX_GP_BTN_DPAD_DOWN);
				if (eg.dpad.left.pressed)        mask |= (1u << EGFX_GP_BTN_DPAD_LEFT);
				if (eg.dpad.right.pressed)       mask |= (1u << EGFX_GP_BTN_DPAD_RIGHT);
				if (@available(macOS 11.0, *)) {
					if (eg.buttonHome && eg.buttonHome.pressed)
						mask |= (1u << EGFX_GP_BTN_HOME);
				}

				p->axes[EGFX_GP_AXIS_LEFT_X]  =  eg.leftThumbstick.xAxis.value;
				p->axes[EGFX_GP_AXIS_LEFT_Y]  = -eg.leftThumbstick.yAxis.value;
				p->axes[EGFX_GP_AXIS_RIGHT_X] =  eg.rightThumbstick.xAxis.value;
				p->axes[EGFX_GP_AXIS_RIGHT_Y] = -eg.rightThumbstick.yAxis.value;
				p->axes[EGFX_GP_AXIS_L2]      =  eg.leftTrigger.value;
				p->axes[EGFX_GP_AXIS_R2]      =  eg.rightTrigger.value;
			} else if (c.microGamepad) {
				GCMicroGamepad *mg = c.microGamepad;
				if (mg.buttonA.pressed)    mask |= (1u << EGFX_GP_BTN_SOUTH);
				if (mg.buttonX.pressed)    mask |= (1u << EGFX_GP_BTN_WEST);
				if (mg.buttonMenu.pressed) mask |= (1u << EGFX_GP_BTN_START);
				if (mg.dpad.up.pressed)    mask |= (1u << EGFX_GP_BTN_DPAD_UP);
				if (mg.dpad.down.pressed)  mask |= (1u << EGFX_GP_BTN_DPAD_DOWN);
				if (mg.dpad.left.pressed)  mask |= (1u << EGFX_GP_BTN_DPAD_LEFT);
				if (mg.dpad.right.pressed) mask |= (1u << EGFX_GP_BTN_DPAD_RIGHT);
				p->axes[EGFX_GP_AXIS_LEFT_X] =  mg.dpad.xAxis.value;
				p->axes[EGFX_GP_AXIS_LEFT_Y] = -mg.dpad.yAxis.value;
			}
			p->buttons = mask;
		}
	}
}
