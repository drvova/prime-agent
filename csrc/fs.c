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
 *   (fs/unix-listen path) -> a listening unix-socket stream at `path` for
 *                         net/accept and net/accept-loop. Janet 1.37's
 *                         net/listen sets SO_REUSEPORT, which a unix socket
 *                         refuses, so it cannot serve one; the tests' stand-in
 *                         for an earlier product's daemon serves there.
 *
 *   (fs/modified path) -> [seconds nanoseconds]: the file's modification time
 *                         at the resolution the file system keeps (os/stat
 *                         gives whole seconds), nil when there is no file.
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
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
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

static Janet cfun_modified(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    struct stat st;
    if (stat(path, &st) != 0) {
        if (errno == ENOENT || errno == ENOTDIR) return janet_wrap_nil();
        janet_panicf("fs/modified: %s: %s", path, strerror(errno));
    }
#if defined(__APPLE__)
    struct timespec at = st.st_mtimespec;
#else
    struct timespec at = st.st_mtim;
#endif
    Janet out[2] = {janet_wrap_number((double)at.tv_sec), janet_wrap_number((double)at.tv_nsec)};
    return janet_wrap_tuple(janet_tuple_n(out, 2));
}

static Janet listener_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetStream *stream = janet_getabstract(argv, 0, &janet_stream_type);
    janet_stream_close(stream);
    return janet_wrap_nil();
}

static const JanetMethod listener_methods[] = {
    {"close", listener_close},
    {NULL, NULL}
};

static Janet cfun_unix_listen(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof addr.sun_path) janet_panicf("fs/unix-listen: the path is too long: %s", path);
    memcpy(addr.sun_path, path, strlen(path));
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) janet_panicf("fs/unix-listen: %s", strerror(errno));
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) < 0
        || bind(fd, (struct sockaddr *)&addr, sizeof addr) < 0 || listen(fd, 64) < 0) {
        int err = errno;
        close(fd);
        janet_panicf("fs/unix-listen: %s: %s", path, strerror(err));
    }
    JanetStream *stream = janet_stream(fd, JANET_STREAM_ACCEPTABLE | JANET_STREAM_SOCKET, listener_methods);
    return janet_wrap_abstract(stream);
}

static const JanetReg cfuns[] = {
    {"unix-listen", cfun_unix_listen, "(fs/unix-listen path)\n\nA listening unix-socket stream at path, for net/accept-loop."},
    {"exchange", cfun_exchange, "(fs/exchange a b)\n\nSwap two existing paths in one step; false when the file system cannot."},
    {"modified", cfun_modified, "(fs/modified path)\n\nThe file's modification time as [seconds nanoseconds], nil when there is none."},
    {"read-stdin", cfun_read_stdin, "(fs/read-stdin idle-ms)\n\nStandard input's bytes until it closes or stays silent for idle-ms: [buffer closed?]."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "fs", cfuns);
}
