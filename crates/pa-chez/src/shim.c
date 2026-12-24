/* C side of pa-chez: wrappers for scheme.h's macros (Rust cannot call a macro) and the
 * signal-handler save/restore around Sbuild_heap. Every function here is called only from
 * src/ffi.rs. */

#include <stddef.h>
#include "scheme.h"

/* --- scheme.h macros ------------------------------------------------------------------ */

ptr pa_chez_false(void) { return Sfalse; }

int pa_chez_is_fixnum(ptr x) { return Sfixnump(x); }

iptr pa_chez_fixnum_value(ptr x) { return Sfixnum_value(x); }

ptr pa_chez_fixnum(iptr x) { return Sfixnum(x); }

int pa_chez_is_vector(ptr x) { return Svectorp(x); }

iptr pa_chez_vector_length(ptr x) { return Svector_length(x); }

ptr pa_chez_vector_ref(ptr x, iptr i) { return Svector_ref(x, i); }

int pa_chez_is_bytevector(ptr x) { return Sbytevectorp(x); }

iptr pa_chez_bytevector_length(ptr x) { return Sbytevector_length(x); }

const octet *pa_chez_bytevector_data(ptr x) { return Sbytevector_data(x); }

/* --- signal handlers ------------------------------------------------------------------ */

#if defined(_WIN32)

/* Sbuild_heap installs no POSIX handlers on Windows (it registers a console control handler,
 * which the crate README discusses). */
void pa_chez_signals_save(void) {}
void pa_chez_signals_restore(void) {}

#else

#include <signal.h>

/* The signals Sbuild_heap takes over (c/schsig.c init_signal_handlers). */
static const int saved_signals[] = {SIGINT, SIGQUIT, SIGILL, SIGFPE, SIGBUS, SIGSEGV, SIGPIPE};
#define SAVED_COUNT (sizeof saved_signals / sizeof saved_signals[0])
static struct sigaction saved_actions[SAVED_COUNT];

void pa_chez_signals_save(void) {
  for (unsigned i = 0; i < SAVED_COUNT; i++) sigaction(saved_signals[i], NULL, &saved_actions[i]);
}

void pa_chez_signals_restore(void) {
  for (unsigned i = 0; i < SAVED_COUNT; i++) sigaction(saved_signals[i], &saved_actions[i], NULL);
}

#endif
