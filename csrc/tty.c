/* Raw terminal mode and size for the Prime Agent TUI (POSIX termios).
 *
 *   (tty/isatty fd)   -> boolean
 *   (tty/raw fd)      -> nil     ; saves the current mode first
 *   (tty/restore fd)  -> nil     ; restores the saved mode
 *   (tty/size fd)     -> [cols rows] or nil
 */
#include <janet.h>
#include <termios.h>
#include <unistd.h>
#include <sys/ioctl.h>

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

static const JanetReg cfuns[] = {
    {"isatty", cfun_isatty, "(tty/isatty fd)\n\nWhether fd is a terminal."},
    {"raw", cfun_raw, "(tty/raw fd)\n\nPut the terminal in raw mode, saving its mode."},
    {"restore", cfun_restore, "(tty/restore fd)\n\nRestore the saved terminal mode."},
    {"size", cfun_size, "(tty/size fd)\n\nThe terminal's [cols rows], or nil."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "tty", cfuns);
}
