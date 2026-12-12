/* The one file-system call Janet's os/ module lacks, for Prime Agent.
 *
 *   (fs/exchange a b)  -> true when the paths were swapped in one step,
 *                         false when the file system cannot (the caller
 *                         renames instead); raises on any other error
 *
 * renameat2(RENAME_EXCHANGE) (macOS: renamex_np(RENAME_SWAP)) swaps two
 * existing paths atomically, so the self-update replaces the installed
 * payload directory with no moment at which the launcher's path is missing
 * or half written. Elsewhere the call answers false.
 */
#define _GNU_SOURCE
#include <janet.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/syscall.h>
#ifndef RENAME_EXCHANGE
#define RENAME_EXCHANGE (1 << 1)
#endif
#endif

static Janet cfun_exchange(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    const char *a = janet_getcstring(argv, 0);
    const char *b = janet_getcstring(argv, 1);
#if defined(__linux__)
    if (syscall(SYS_renameat2, AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE) == 0) {
        return janet_wrap_true();
    }
    if (errno == EINVAL || errno == ENOSYS) {
        return janet_wrap_false();
    }
#elif defined(__APPLE__)
    if (renamex_np(a, b, RENAME_SWAP) == 0) {
        return janet_wrap_true();
    }
    if (errno == ENOTSUP || errno == EINVAL) {
        return janet_wrap_false();
    }
#else
    (void)a;
    (void)b;
    return janet_wrap_false();
#endif
    janet_panicf("fs/exchange: %s and %s: %s", a, b, strerror(errno));
}

static const JanetReg cfuns[] = {
    {"exchange", cfun_exchange, "(fs/exchange a b)\n\nSwap two existing paths in one step; false when the file system cannot."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "fs", cfuns);
}
