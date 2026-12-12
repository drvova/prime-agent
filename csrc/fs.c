/* The file-system calls Janet's os/ module lacks, for Prime Agent.
 *
 *   (fs/exchange a b)  -> true when the paths were swapped in one step,
 *                         false when the file system cannot (the caller
 *                         renames instead); raises on any other error
 *   (fs/read-stdin ms) -> [bytes closed?]: standard input read until it
 *                         closes (closed? true) or stays silent for `ms`
 *                         milliseconds (false), blocking the caller; for a
 *                         standard input os/open cannot reopen by path (a
 *                         socket: /dev/stdin answers ENXIO). Descriptor 0's
 *                         flags are left as they are: its open description
 *                         is the launching process's too.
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
#include <poll.h>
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

static Janet cfun_read_stdin(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int idle = janet_getinteger(argv, 0);
    JanetBuffer *buf = janet_buffer(0);
    char chunk[65536];
    for (;;) {
        struct pollfd p = {0, POLLIN, 0};
        int ready = poll(&p, 1, idle);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) janet_panicf("fs/read-stdin: %s", strerror(errno));
        if (ready == 0) {
            Janet out[2] = {janet_wrap_buffer(buf), janet_wrap_false()};
            return janet_wrap_tuple(janet_tuple_n(out, 2));
        }
        ssize_t n = read(0, chunk, sizeof chunk);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) janet_panicf("fs/read-stdin: %s", strerror(errno));
        if (n == 0) {
            Janet out[2] = {janet_wrap_buffer(buf), janet_wrap_true()};
            return janet_wrap_tuple(janet_tuple_n(out, 2));
        }
        janet_buffer_push_bytes(buf, (const uint8_t *)chunk, (int32_t)n);
    }
}

static const JanetReg cfuns[] = {
    {"exchange", cfun_exchange, "(fs/exchange a b)\n\nSwap two existing paths in one step; false when the file system cannot."},
    {"read-stdin", cfun_read_stdin, "(fs/read-stdin idle-ms)\n\nStandard input's bytes until it closes or stays silent for idle-ms: [buffer closed?]."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "fs", cfuns);
}
