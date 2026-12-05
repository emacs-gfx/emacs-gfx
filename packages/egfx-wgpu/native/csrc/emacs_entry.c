/* emacs_entry.c --- Thin C emacs-module bridge to Rust libegfx_wgpu_core  -*- c-file-style: "linux" -*-

   Uses the real `<emacs-module.h>' and `egfx_abi.h' so the Rust wgpu core
   never duplicates Emacs runtime ABI offsets across Emacs 29/30/31/32.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include <emacs-module.h>
#include "egfx_abi.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

int plugin_is_GPL_compatible;

extern int32_t egfx_wgpu_native_version (void);
extern bool egfx_wgpu_native_available (void);
extern size_t egfx_wgpu_adapter_info_text (char *buf, size_t cap);
extern bool egfx_wgpu_register_egfx (const egfx_host_api_t *host);

static emacs_value
f_wgpu_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, (intmax_t) egfx_wgpu_native_version());
}

static emacs_value
f_wgpu_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->intern(env, egfx_wgpu_native_available() ? "t" : "nil");
}

static emacs_value
f_wgpu_adapter_info (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	char buf[1024];
	size_t n = egfx_wgpu_adapter_info_text(buf, sizeof buf);
	if (n == 0)
		return env->intern(env, "nil");
	return env->make_string(env, buf, (ptrdiff_t) n);
}

static emacs_value
f_wgpu_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return env->intern(env, "nil");
	const egfx_host_api_t *host = (const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!host || host->abi_version != EGFX_ABI_VERSION || !host->register_provider)
		return env->intern(env, "nil");
	return env->intern(env, egfx_wgpu_register_egfx(host) ? "t" : "nil");
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
	emacs_env *env = runtime->get_environment(runtime);
	emacs_value defalias = env->intern(env, "defalias");
	struct {
		const char *name;
		ptrdiff_t min_args;
		ptrdiff_t max_args;
		emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
	} funcs[] = {
		{ "egfx-wgpu--native-version",       0, 0, f_wgpu_version },
		{ "egfx-wgpu--native-available-p",   0, 0, f_wgpu_available_p },
		{ "egfx-wgpu--native-adapter-info",  0, 0, f_wgpu_adapter_info },
		{ "egfx-wgpu--native-register-egfx", 1, 1, f_wgpu_register_egfx },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { env->intern(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { env->intern(env, "egfx-wgpu-native") };
	env->funcall(env, env->intern(env, "provide"), 1, prov);
	return 0;
}
