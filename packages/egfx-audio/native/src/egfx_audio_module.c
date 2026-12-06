/* egfx_audio_module.c --- Emacs dynamic module for egfx-audio  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include <emacs-module.h>

#include "egfx_audio.h"

#include <stdlib.h>
#include <string.h>

int plugin_is_GPL_compatible;

#define EGFX_AUDIO_NATIVE_VERSION 1

static egfx_audio_mixer_t *g_mixer = NULL;

static emacs_value
e_sym (emacs_env *env, const char *name)
{
	return env->intern(env, name);
}

static emacs_value
e_cons (emacs_env *env, emacs_value a, emacs_value b)
{
	emacs_value args[2] = { a, b };
	return env->funcall(env, e_sym(env, "cons"), 2, args);
}

static double
e_num (emacs_env *env, emacs_value v, double fallback)
{
	if (!env->is_not_nil(env, v))
		return fallback;
	emacs_value ty = env->type_of(env, v);
	if (env->eq(env, ty, e_sym(env, "float")))
		return env->extract_float(env, v);
	if (env->eq(env, ty, e_sym(env, "integer")))
		return (double) env->extract_integer(env, v);
	return fallback;
}

static char *
e_copy_str (emacs_env *env, emacs_value v)
{
	if (!env->is_not_nil(env, v))
		return NULL;
	ptrdiff_t sz = 0;
	if (!env->copy_string_contents(env, v, NULL, &sz) || sz <= 0)
		return NULL;
	char *buf = malloc((size_t) sz);
	if (!buf)
		return NULL;
	if (!env->copy_string_contents(env, v, buf, &sz)) {
		free(buf);
		return NULL;
	}
	return buf;
}

static emacs_value
f_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, EGFX_AUDIO_NATIVE_VERSION);
}

static emacs_value
f_start (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	uint32_t rate = (nargs >= 1 && env->is_not_nil(env, args[0]))
		? (uint32_t) env->extract_integer(env, args[0]) : 48000u;
	if (!g_mixer)
		g_mixer = egfx_audio_mixer_create(rate);
	return e_sym(env, g_mixer ? "t" : "nil");
}

static emacs_value
f_stop (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	if (g_mixer) {
		egfx_audio_mixer_destroy(g_mixer);
		g_mixer = NULL;
	}
	return e_sym(env, "t");
}

static emacs_value
f_status (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	egfx_audio_mixer_stats_t st;
	egfx_audio_mixer_get_stats(g_mixer, &st);
	emacs_value acc = e_sym(env, "nil");
	acc = e_cons(env, env->make_float(env, (double) st.bgm_volume), acc);
	acc = e_cons(env, e_sym(env, ":bgm-volume"), acc);
	acc = e_cons(env, env->make_float(env, (double) st.master_volume), acc);
	acc = e_cons(env, e_sym(env, ":volume"), acc);
	acc = e_cons(env, e_sym(env, st.global_muted ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":global-muted"), acc);
	acc = e_cons(env, e_sym(env, st.muted ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":muted"), acc);
	acc = e_cons(env, e_sym(env, st.bgm_playing ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":bgm-playing"), acc);
	acc = e_cons(env, env->make_integer(env, st.active_voices), acc);
	acc = e_cons(env, e_sym(env, ":voices"), acc);
	acc = e_cons(env, env->make_integer(env, st.loaded_clips), acc);
	acc = e_cons(env, e_sym(env, ":clips"), acc);
	acc = e_cons(env, env->make_integer(env, (intmax_t) st.sample_rate), acc);
	acc = e_cons(env, e_sym(env, ":sample-rate"), acc);
	acc = e_cons(env, e_sym(env, st.dev_ready ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":device-ready"), acc);
	acc = e_cons(env, e_sym(env, g_mixer ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":live"), acc);
	return acc;
}

static emacs_value
load_clip_with (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                int (*loader)(egfx_audio_mixer_t *, const char *, char *, size_t),
                const char *fallback_err)
{
	if (nargs < 1)
		return e_cons(env, e_sym(env, "nil"), env->make_string(env, "Missing path", 12));
	if (!g_mixer)
		g_mixer = egfx_audio_mixer_create(48000u);
	char *path = e_copy_str(env, args[0]);
	if (!path)
		return e_cons(env, e_sym(env, "nil"), env->make_string(env, "Invalid path", 12));
	char err[256];
	err[0] = '\0';
	int cid = loader(g_mixer, path, err, sizeof err);
	free(path);
	if (cid > 0)
		return e_cons(env, e_sym(env, "t"), env->make_integer(env, cid));
	const char *msg = err[0] ? err : fallback_err;
	return e_cons(env, e_sym(env, "nil"), env->make_string(env, msg, (ptrdiff_t) strlen(msg)));
}

static emacs_value
f_load_wav (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	return load_clip_with(env, nargs, args, egfx_audio_mixer_load_wav, "Failed to load WAV");
}

static emacs_value
f_load_ogg (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	return load_clip_with(env, nargs, args, egfx_audio_mixer_load_ogg, "Failed to load OGG");
}

static emacs_value
f_load_file (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	return load_clip_with(env, nargs, args, egfx_audio_mixer_load_file, "Failed to load audio file");
}

static emacs_value
f_make_tone (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_mixer)
		g_mixer = egfx_audio_mixer_create(48000u);
	int wave = (nargs >= 1 && env->is_not_nil(env, args[0]))
		? (int) env->extract_integer(env, args[0]) : 0;
	float freq = (float) ((nargs >= 2) ? e_num(env, args[1], 440.0) : 440.0);
	float dur  = (float) ((nargs >= 3) ? e_num(env, args[2], 0.15) : 0.15);
	float vol  = (float) ((nargs >= 4) ? e_num(env, args[3], 0.5) : 0.5);
	int cid = egfx_audio_mixer_make_tone(g_mixer, (egfx_audio_wave_t) wave, freq, dur, vol);
	return cid > 0 ? env->make_integer(env, cid) : e_sym(env, "nil");
}

static emacs_value
f_unload (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_mixer || nargs < 1)
		return e_sym(env, "nil");
	int cid = (int) env->extract_integer(env, args[0]);
	return e_sym(env, egfx_audio_mixer_unload(g_mixer, cid) ? "t" : "nil");
}

static emacs_value
f_play (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_mixer || nargs < 1)
		return e_sym(env, "nil");
	int cid    = (int) env->extract_integer(env, args[0]);
	float vol  = (float) ((nargs >= 2) ? e_num(env, args[1], 1.0) : 1.0);
	float pan  = (float) ((nargs >= 3) ? e_num(env, args[2], 0.0) : 0.0);
	float rate = (float) ((nargs >= 4) ? e_num(env, args[3], 1.0) : 1.0);
	bool loop  = (nargs >= 5) && env->is_not_nil(env, args[4]);
	int vid = egfx_audio_mixer_play(g_mixer, cid, vol, pan, rate, loop);
	return vid > 0 ? env->make_integer(env, vid) : e_sym(env, "nil");
}

static emacs_value
f_play_bgm (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_mixer || nargs < 1)
		return e_sym(env, "nil");
	int cid   = (int) env->extract_integer(env, args[0]);
	float vol = (float) ((nargs >= 2) ? e_num(env, args[1], 1.0) : 1.0);
	bool loop = (nargs < 3) ? true : env->is_not_nil(env, args[2]);
	int vid = egfx_audio_mixer_play_bgm(g_mixer, cid, vol, loop);
	return vid > 0 ? env->make_integer(env, vid) : e_sym(env, "nil");
}

static emacs_value
f_stop_bgm (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	if (g_mixer)
		egfx_audio_mixer_stop_bgm(g_mixer);
	return e_sym(env, "t");
}

static emacs_value
f_stop_voice (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (g_mixer && nargs >= 1)
		egfx_audio_mixer_stop_voice(g_mixer, (int) env->extract_integer(env, args[0]));
	return e_sym(env, "t");
}

static emacs_value
f_stop_all (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	if (g_mixer)
		egfx_audio_mixer_stop_all(g_mixer);
	return e_sym(env, "t");
}

static emacs_value
f_set_volume (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (g_mixer && nargs >= 1)
		egfx_audio_mixer_set_master_volume(g_mixer, (float) e_num(env, args[0], 0.85));
	if (g_mixer && nargs >= 2 && env->is_not_nil(env, args[1]))
		egfx_audio_mixer_set_bgm_volume(g_mixer, (float) e_num(env, args[1], 0.70));
	return e_sym(env, "t");
}

static emacs_value
f_set_mute (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	bool mute = (nargs >= 1) && env->is_not_nil(env, args[0]);
	bool global = (nargs >= 2) && env->is_not_nil(env, args[1]);
	if (global)
		egfx_audio_set_global_mute(mute);
	if (g_mixer)
		egfx_audio_mixer_set_mute(g_mixer, mute);
	return e_sym(env, mute ? "t" : "nil");
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
	emacs_env *env = runtime->get_environment(runtime);
	emacs_value defalias = e_sym(env, "defalias");
	struct {
		const char *name;
		ptrdiff_t min_args;
		ptrdiff_t max_args;
		emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
	} funcs[] = {
		{ "egfx-audio--native-version",    0, 0, f_version },
		{ "egfx-audio--native-start",      0, 1, f_start },
		{ "egfx-audio--native-stop",       0, 0, f_stop },
		{ "egfx-audio--native-status",     0, 0, f_status },
		{ "egfx-audio--native-load-wav",   1, 1, f_load_wav },
		{ "egfx-audio--native-load-ogg",   1, 1, f_load_ogg },
		{ "egfx-audio--native-load-file",  1, 1, f_load_file },
		{ "egfx-audio--native-make-tone",  1, 4, f_make_tone },
		{ "egfx-audio--native-unload",     1, 1, f_unload },
		{ "egfx-audio--native-play",       1, 5, f_play },
		{ "egfx-audio--native-play-bgm",   1, 3, f_play_bgm },
		{ "egfx-audio--native-stop-bgm",   0, 0, f_stop_bgm },
		{ "egfx-audio--native-stop-voice", 1, 1, f_stop_voice },
		{ "egfx-audio--native-stop-all",   0, 0, f_stop_all },
		{ "egfx-audio--native-set-volume", 1, 2, f_set_volume },
		{ "egfx-audio--native-set-mute",   1, 2, f_set_mute },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { e_sym(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { e_sym(env, "egfx-audio-native") };
	env->funcall(env, e_sym(env, "provide"), 1, prov);
	return 0;
}
