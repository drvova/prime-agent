/* Time slices for kernel worker threads.
 *
 * A Janet VM only yields to its event loop when the running fiber waits on
 * an event, so a cell spinning in `(while true)` would starve its thread's
 * timers and messages forever. This shim runs one ticker thread that, for
 * every registered VM whose slicing is on, interrupts it every
 * `ms` milliseconds. The interrupted fiber is suspended and rescheduled by
 * the event loop, which first runs due timers and pending messages: that is
 * how a deadline, a cancel request or a step budget reaches a busy cell.
 *
 *   (slice/register)        -> id     ; in the worker thread, for its own VM
 *   (slice/unregister id)   -> nil    ; before the worker thread exits
 *   (slice/start id ms)     -> nil    ; begin interrupting every ms
 *   (slice/stop id)         -> ticks  ; stop; returns ticks since start
 *   (slice/ticks id)        -> ticks
 */
#include <janet.h>
#include <pthread.h>
#include <time.h>
#include <errno.h>

#define MAX_VMS 4096

typedef struct {
    JanetVM *vm;
    int active;
    int32_t period_ms;
    int64_t next_ms;
    int64_t ticks;
} Slot;

static Slot slots[MAX_VMS];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake = PTHREAD_COND_INITIALIZER;
static int ticker_started = 0;

/* Runs on the interrupted VM's own thread, from its event loop's poll phase:
 * the interrupted fiber has been suspended and rescheduled by then, so the
 * interrupt is marked handled and the loop resumes running fibers. */
static void handled(JanetEVGenericMessage msg) {
    (void) msg;
    janet_interpreter_interrupt_handled(NULL);
}

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t) ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void *ticker(void *arg) {
    (void) arg;
    pthread_mutex_lock(&lock);
    for (;;) {
        int any = 0;
        int64_t t = now_ms();
        int64_t soonest = t + 1000;
        for (int i = 0; i < MAX_VMS; i++) {
            Slot *s = &slots[i];
            if (!s->vm || !s->active) continue;
            any = 1;
            if (s->next_ms <= t) {
                /* Safe under the lock: unregister takes the lock, so the VM
                 * cannot be torn down while we interrupt it. */
                JanetEVGenericMessage msg = {0};
                janet_interpreter_interrupt(s->vm);
                janet_ev_post_event(s->vm, handled, msg);
                s->ticks++;
                s->next_ms = t + s->period_ms;
            }
            if (s->next_ms < soonest) soonest = s->next_ms;
        }
        if (!any) {
            pthread_cond_wait(&wake, &lock);
        } else {
            struct timespec until;
            int64_t delay = soonest - now_ms();
            if (delay < 1) delay = 1;
            clock_gettime(CLOCK_REALTIME, &until);
            until.tv_sec += delay / 1000;
            until.tv_nsec += (delay % 1000) * 1000000;
            if (until.tv_nsec >= 1000000000) { until.tv_sec++; until.tv_nsec -= 1000000000; }
            pthread_cond_timedwait(&wake, &lock, &until);
        }
    }
    return NULL;
}

/* Called with the lock held. A panic unwinds past the caller's unlock, so
 * the lock is released first: a lock left held stops the ticker and every
 * later register in the process. */
static Slot *slot_for(Janet *argv, int n) {
    int32_t id = janet_getinteger(argv, n);
    if (id < 0 || id >= MAX_VMS || !slots[id].vm) {
        pthread_mutex_unlock(&lock);
        janet_panicf("slice: no VM registered as %d", id);
    }
    return &slots[id];
}

static Janet cfun_register(int32_t argc, Janet *argv) {
    (void) argv;
    janet_fixarity(argc, 0);
    JanetVM *vm = janet_local_vm();
    pthread_mutex_lock(&lock);
    if (!ticker_started) {
        pthread_t th;
        if (pthread_create(&th, NULL, ticker, NULL) != 0) {
            pthread_mutex_unlock(&lock);
            janet_panic("slice: could not start the ticker thread");
        }
        pthread_detach(th);
        ticker_started = 1;
    }
    int found = -1;
    for (int i = 0; i < MAX_VMS; i++) {
        if (!slots[i].vm) { found = i; break; }
    }
    if (found >= 0) {
        slots[found].vm = vm;
        slots[found].active = 0;
        slots[found].ticks = 0;
    }
    pthread_mutex_unlock(&lock);
    if (found < 0) janet_panic("slice: too many registered VMs");
    return janet_wrap_integer(found);
}

static Janet cfun_unregister(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    pthread_mutex_lock(&lock);
    int32_t id = janet_getinteger(argv, 0);
    if (id >= 0 && id < MAX_VMS && slots[id].vm == janet_local_vm()) {
        slots[id].vm = NULL;
        slots[id].active = 0;
    }
    pthread_mutex_unlock(&lock);
    return janet_wrap_nil();
}

static Janet cfun_start(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int32_t ms = janet_getinteger(argv, 1);
    if (ms < 1) janet_panic("slice: period must be at least 1 ms");
    pthread_mutex_lock(&lock);
    Slot *s = slot_for(argv, 0);
    s->active = 1;
    s->period_ms = ms;
    s->next_ms = now_ms() + ms;
    s->ticks = 0;
    pthread_cond_signal(&wake);
    pthread_mutex_unlock(&lock);
    return janet_wrap_nil();
}

static Janet cfun_stop(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int32_t id = janet_getinteger(argv, 0);
    pthread_mutex_lock(&lock);
    /* A cell a closing kernel cut off ends after its VM was forgotten: its
     * stop has nothing left to stop. */
    if (id >= 0 && id < MAX_VMS && slots[id].vm != janet_local_vm()) {
        pthread_mutex_unlock(&lock);
        return janet_wrap_number(0);
    }
    Slot *s = slot_for(argv, 0);
    s->active = 0;
    int64_t t = s->ticks;
    pthread_mutex_unlock(&lock);
    return janet_wrap_number((double) t);
}

static Janet cfun_ticks(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    pthread_mutex_lock(&lock);
    int64_t t = slot_for(argv, 0)->ticks;
    pthread_mutex_unlock(&lock);
    return janet_wrap_number((double) t);
}

static const JanetReg cfuns[] = {
    {"register", cfun_register, "(slice/register)\n\nRegister this thread's VM for slicing; returns its id."},
    {"unregister", cfun_unregister, "(slice/unregister id)\n\nForget this thread's VM."},
    {"start", cfun_start, "(slice/start id ms)\n\nInterrupt the VM every ms milliseconds."},
    {"stop", cfun_stop, "(slice/stop id)\n\nStop interrupting; returns the ticks since start."},
    {"ticks", cfun_ticks, "(slice/ticks id)\n\nTicks since the last start."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "slice", cfuns);
}
