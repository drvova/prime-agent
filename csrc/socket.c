/* Connecting a stream socket, for Prime Agent.
 *
 *   (socket/connect host port)  -> a connected TCP stream (port a string
 *                                  or a number), as net/connect's
 *   (socket/connect :unix path) -> a connected unix-socket stream
 *
 * Janet 1.37's net/connect (and Janet's master as of this writing) waits for
 * a pending connect with a callback that does not ignore the collector's
 * mark event: a collection while a connect is pending runs the connect's
 * completion inside the mark phase. A refused connect then cancels the
 * connecting fiber with an error string allocated mid-collection, which
 * the sweep frees while the scheduler's queue still holds it, and the next
 * collection or the fiber's error handler reads freed memory (the daemon's
 * "corrupted double-linked list" aborts); a connect still in progress is
 * resumed as connected. This connect is the same non-blocking connect,
 * finished only on a readiness event of the socket.
 */
#include <janet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>

/* `err`'s text in `buf` (strerror's buffer is shared between threads; the
 * daemon connects from several). glibc's GNU strerror_r returns its text,
 * the POSIX one fills the buffer. */
static const char *error_text(int err, char *buf, size_t len) {
#if defined(__GLIBC__) && defined(_GNU_SOURCE)
    return strerror_r(err, buf, len);
#else
    if (strerror_r(err, buf, len) != 0) snprintf(buf, len, "error %d", err);
    return buf;
#endif
}

/* Completes a pending connect on its socket's write readiness (or error). */
static void connect_callback(JanetFiber *fiber, JanetAsyncEvent event) {
    JanetStream *stream = fiber->ev_stream;
    switch (event) {
        case JANET_ASYNC_EVENT_INIT:
        case JANET_ASYNC_EVENT_MARK:
        case JANET_ASYNC_EVENT_DEINIT:
        case JANET_ASYNC_EVENT_READ:
        case JANET_ASYNC_EVENT_COMPLETE:
        case JANET_ASYNC_EVENT_FAILED:
            return;
        case JANET_ASYNC_EVENT_CLOSE:
            janet_cancel(fiber, janet_cstringv("stream closed"));
            janet_async_end(fiber);
            return;
        case JANET_ASYNC_EVENT_ERR:
        case JANET_ASYNC_EVENT_HUP:
        case JANET_ASYNC_EVENT_WRITE:
            break;
    }
    int err = 0;
    socklen_t size = sizeof err;
    if (getsockopt((int) stream->handle, SOL_SOCKET, SO_ERROR, &err, &size) != 0) err = errno;
    if (err == EINPROGRESS || err == EALREADY) return;
    if (err == 0) {
        janet_schedule(fiber, janet_wrap_abstract(stream));
        janet_async_end(fiber);
        return;
    }
    char text[256];
    janet_cancel(fiber, janet_cstringv(error_text(err, text, sizeof text)));
    janet_async_end(fiber);
    janet_stream_close(stream);
}

/* A non-blocking socket of `family` connected (or connecting) to `addr`;
 * suspends the calling fiber until the connect is done. */
static Janet connect_to(int family, const struct sockaddr *addr, socklen_t len) {
    int fd = socket(family, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    char text[256];
    if (fd < 0) janet_panicf("could not create socket: %s", error_text(errno, text, sizeof text));
    int status;
    do {
        status = connect(fd, addr, len);
    } while (status != 0 && errno == EINTR);
    if (status != 0 && errno != EINPROGRESS) {
        int err = errno;
        close(fd);
        janet_panicf("could not connect socket: %s", error_text(err, text, sizeof text));
    }
    JanetStream *stream = janet_stream(fd, JANET_STREAM_SOCKET | JANET_STREAM_READABLE | JANET_STREAM_WRITABLE, NULL);
    if (status == 0) return janet_wrap_abstract(stream);
    janet_async_start(stream, JANET_ASYNC_LISTEN_WRITE, connect_callback, NULL);
}

static Janet cfun_connect(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    if (janet_keyeq(argv[0], "unix")) {
        const char *path = janet_getcstring(argv, 1);
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof addr);
        addr.sun_family = AF_UNIX;
        if (strlen(path) >= sizeof addr.sun_path) janet_panicf("socket/connect: the path is too long: %s", path);
        memcpy(addr.sun_path, path, strlen(path));
        return connect_to(AF_UNIX, (struct sockaddr *) &addr, sizeof addr);
    }
    const char *host = janet_getcstring(argv, 0);
    const char *port = janet_checktype(argv[1], JANET_NUMBER)
                       ? (const char *) janet_to_string(argv[1])
                       : janet_getcstring(argv, 1);
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *ai = NULL;
    int status = getaddrinfo(host, port, &hints, &ai);
    if (status != 0) janet_panicf("could not get address info: %s", gai_strerror(status));
    /* Copied out, so nothing is left to free when the connect suspends. */
    struct sockaddr_storage addr;
    socklen_t len = (socklen_t) ai->ai_addrlen;
    int family = ai->ai_family;
    memcpy(&addr, ai->ai_addr, len);
    freeaddrinfo(ai);
    return connect_to(family, (struct sockaddr *) &addr, len);
}

static const JanetReg cfuns[] = {
    {"connect", cfun_connect, "(socket/connect host port)\n\nA stream connected to host:port (or, with :unix, to a unix socket's path), as net/connect's."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "socket", cfuns);
}
