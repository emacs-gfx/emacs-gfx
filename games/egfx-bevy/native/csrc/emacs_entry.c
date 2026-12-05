/* emacs_entry.c --- Thin C emacs-module bridge for Rust libegfx_bevy_core -*- c-file-style: "linux" -*- */

#include <emacs-module.h>
#include "egfx_abi.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

int plugin_is_GPL_compatible;

extern int32_t egfx_bevy_native_version (void);
extern bool egfx_bevy_native_available (void);
extern bool egfx_bevy_register_egfx (const egfx_host_api_t *host);

static emacs_value
f_bevy_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, (intmax_t) egfx_bevy_native_version());
}

static emacs_value
f_bevy_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->intern(env, egfx_bevy_native_available() ? "t" : "nil");
}

static emacs_value
f_bevy_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return env->intern(env, "nil");
	const egfx_host_api_t *host = (const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!host || host->abi_version != EGFX_ABI_VERSION || !host->register_provider)
		return env->intern(env, "nil");
	return env->intern(env, egfx_bevy_register_egfx(host) ? "t" : "nil");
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
		{ "egfx-bevy--native-version",       0, 0, f_bevy_version },
		{ "egfx-bevy--native-available-p",   0, 0, f_bevy_available_p },
		{ "egfx-bevy--native-register-egfx", 1, 1, f_bevy_register_egfx },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { env->intern(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { env->intern(env, "egfx-bevy-native") };
	env->funcall(env, env->intern(env, "provide"), 1, prov);
	return 0;
}
