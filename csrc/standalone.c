/*
 * The release binary's entry point: the `prime-agent` a user installs.
 *
 * It embeds the Janet VM (linked whole from libjanet.a, so the native shims
 * beside it resolve the Janet API from this executable) and runs the port's
 * sources shipped beside it, as `janet bin/prime-agent` does from a
 * checkout. Nothing of Janet needs to be installed on the user's machine.
 *
 * The payload is the directory this executable resolves into (Linux's
 * /proc/self/exe, macOS's _NSGetExecutablePath): its sources
 * under src/ and the shims (tls, slice, tty) under build/, where
 * src/kernel/worker.janet looks for them. The sources stay files, because
 * the kernel's threads load their modules by path when they start, and
 * several modules find their data files (prompt layers) beside their own
 * source; the modules the program itself loads come from the launch image
 * beside them when it was made for this tree (src/launch_image.janet: the
 * daemon makes it), else they compile from source.
 *
 * The dynamic binding :prime-agent-standalone tells the composition root
 * that this executable alone starts the program again (src/main.janet's
 * daemon launch), where a checkout needs `janet` and its script.
 */

#include <janet.h>
#include <limits.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char bootstrap[] =
    "(fn [root args]\n"
    "  (array/insert module/paths 0 [\":all:.janet\" :source |(string/has-prefix? \"/\" $)])\n"
    "  (def image (require (string root \"/src/launch_image\")))\n"
    "  ((get-in image ['load :value]) root)\n"
    "  (def main-env (require (string root \"/src/main\")))\n"
    "  (os/exit ((get-in main-env ['run :value]) args)))\n";

int main(int argc, char **argv) {
    char exe[PATH_MAX];
#if defined(__APPLE__)
    /* macOS has no /proc: dyld names the executable, realpath resolves it. */
    char named[PATH_MAX];
    uint32_t named_size = sizeof(named);
    if (_NSGetExecutablePath(named, &named_size) != 0 || realpath(named, exe) == NULL) {
        perror("prime-agent: cannot resolve its own executable");
        return 1;
    }
#else
    if (realpath("/proc/self/exe", exe) == NULL) {
        perror("prime-agent: cannot resolve its own executable");
        return 1;
    }
#endif
    char root[PATH_MAX];
    memcpy(root, exe, sizeof(root));
    char *slash = strrchr(root, '/');
    if (slash == NULL) {
        fprintf(stderr, "prime-agent: unexpected executable path %s\n", exe);
        return 1;
    }
    *slash = '\0';

#if defined(JANET_PRF)
    uint8_t hash_key[JANET_HASH_KEY_SIZE + 1];
    if (janet_cryptorand(hash_key, JANET_HASH_KEY_SIZE) != 0) {
        fputs("prime-agent: unable to seed the hash function\n", stderr);
        return 1;
    }
    janet_init_hash_key(hash_key);
#endif

    janet_init();
    JanetTable *env = janet_core_env(NULL);
    janet_table_put(env, janet_ckeywordv("executable"), janet_cstringv(exe));
    janet_table_put(env, janet_ckeywordv("prime-agent-standalone"), janet_wrap_true());

    Janet entry;
    if (janet_dostring(env, bootstrap, "prime-agent", &entry) != 0 || !janet_checktype(entry, JANET_FUNCTION)) {
        fputs("prime-agent: the bootstrap did not compile\n", stderr);
        janet_deinit();
        return 1;
    }
    JanetArray *args = janet_array(argc);
    for (int i = 1; i < argc; i++) {
        janet_array_push(args, janet_cstringv(argv[i]));
    }
    Janet call_args[2] = { janet_cstringv(root), janet_wrap_array(args) };
    JanetFiber *fiber = janet_fiber(janet_unwrap_function(entry), 64, 2, call_args);
    janet_gcroot(janet_wrap_fiber(fiber));
    fiber->env = env;
    int status = janet_loop_fiber(fiber);
    janet_deinit();
    return status == JANET_STATUS_DEAD ? 0 : 1;
}
