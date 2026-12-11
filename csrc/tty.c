/* Raw terminal mode and size for the Prime Agent TUI (POSIX termios).
 *
 *   (tty/isatty fd)   -> boolean
 *   (tty/raw fd)      -> nil     ; saves the current mode first
 *   (tty/restore fd)  -> nil     ; restores the saved mode
 *   (tty/size fd)     -> [cols rows] or nil
 *   (tty/cell-pixels fd) -> [width height] of one cell in pixels, or nil
 *   (tty/on-resize w) -> nil     ; SIGWINCH writes one byte to stream w
 */
#include <janet.h>
#include <termios.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <signal.h>
#include <fcntl.h>
#include <string.h>

static struct termios saved;
static int have_saved = 0;

static Janet cfun_isatty(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    return janet_wrap_boolean(isatty(janet_getinteger(argv, 0)));
}

static Janet cfun_raw(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    struct termios t;
    if (tcgetattr(fd, &t) != 0) janet_panic("tty: not a terminal");
    if (!have_saved) { saved = t; have_saved = 1; }
    t.c_iflag &= ~(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    t.c_oflag &= ~(OPOST);
    t.c_cflag |= CS8;
    t.c_lflag &= ~(ECHO | ICANON | IEXTEN | ISIG);
    t.c_cc[VMIN] = 1;
    t.c_cc[VTIME] = 0;
    if (tcsetattr(fd, TCSAFLUSH, &t) != 0) janet_panic("tty: could not enter raw mode");
    return janet_wrap_nil();
}

static Janet cfun_restore(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    if (have_saved) tcsetattr(fd, TCSAFLUSH, &saved);
    return janet_wrap_nil();
}

static Janet cfun_size(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    struct winsize w;
    if (ioctl(janet_getinteger(argv, 0), TIOCGWINSZ, &w) != 0 || w.ws_col == 0) return janet_wrap_nil();
    Janet pair[2] = {janet_wrap_integer(w.ws_col), janet_wrap_integer(w.ws_row)};
    return janet_wrap_tuple(janet_tuple_n(pair, 2));
}

/* The pty's pixel size over its cell count (many ptys leave it 0: nil). */
static Janet cfun_cell_pixels(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    struct winsize w;
    if (ioctl(janet_getinteger(argv, 0), TIOCGWINSZ, &w) != 0 || w.ws_col == 0 || w.ws_row == 0
        || w.ws_xpixel < w.ws_col || w.ws_ypixel < w.ws_row) return janet_wrap_nil();
    Janet pair[2] = {janet_wrap_integer(w.ws_xpixel / w.ws_col), janet_wrap_integer(w.ws_ypixel / w.ws_row)};
    return janet_wrap_tuple(janet_tuple_n(pair, 2));
}

/* The write end of the pipe the resize handler signals; -1 until set. The
 * stream is a GC root while it is registered: collected, it would close the
 * fd under the handler, which would then write into whatever reused it. */
static volatile sig_atomic_t winch_fd = -1;
static Janet winch_stream;
static int have_winch_stream = 0;

static void on_winch(int sig) {
    (void)sig;
    if (winch_fd >= 0) {
        char b = 1;
        /* A full pipe already holds a pending resize: the byte can go. */
        ssize_t r = write(winch_fd, &b, 1);
        (void)r;
    }
}

static Janet cfun_on_resize(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetStream *stream = janet_getabstract(argv, 0, &janet_stream_type);
    int fd = (int)stream->handle;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) janet_panic("tty: could not make the resize pipe non-blocking");
    if (have_winch_stream) janet_gcunroot(winch_stream);
    winch_stream = argv[0];
    janet_gcroot(winch_stream);
    have_winch_stream = 1;
    winch_fd = fd;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_winch;
    sa.sa_flags = SA_RESTART;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGWINCH, &sa, NULL) != 0) janet_panic("tty: could not watch for resizes");
    return janet_wrap_nil();
}

static const JanetReg cfuns[] = {
    {"isatty", cfun_isatty, "(tty/isatty fd)\n\nWhether fd is a terminal."},
    {"raw", cfun_raw, "(tty/raw fd)\n\nPut the terminal in raw mode, saving its mode."},
    {"restore", cfun_restore, "(tty/restore fd)\n\nRestore the saved terminal mode."},
    {"size", cfun_size, "(tty/size fd)\n\nThe terminal's [cols rows], or nil."},
    {"cell-pixels", cfun_cell_pixels, "(tty/cell-pixels fd)\n\nOne cell's [width height] in pixels from the pty's size, or nil when it reports none."},
    {"on-resize", cfun_on_resize, "(tty/on-resize stream)\n\nWrite one byte to stream (a pipe's write end) on every SIGWINCH."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "tty", cfuns);
}
