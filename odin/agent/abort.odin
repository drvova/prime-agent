package agent

import "core:sync"
import "core:time"

Aborted :: struct {}

Failure :: struct {
	message: string,
}

Continue_Refusal :: enum {
	Busy,
	Nothing_To_Continue,
}

Continue_Error :: struct {
	code:    Continue_Refusal,
	message: string,
}

Error :: union {
	Aborted,
	Failure,
	Continue_Error,
}

error_text :: proc(error: Error) -> string {
	switch e in error {
	case nil:
		return ""
	case Aborted:
		return "Request was aborted"
	case Failure:
		return e.message
	case Continue_Error:
		return e.message
	}
	return ""
}

// A flag that is raised once and wakes those that wait for it. Everything a run
// does is given one, and stops by observing it: nothing is ever cut off from
// outside. Its zero value is ready to use, and a nil signal never aborts.
Abort_Signal :: struct {
	aborted:   bool,
	mutex:     sync.Mutex,
	cond:      sync.Cond,
	listeners: ^Abort_Listener,
}

// A procedure told of an abort. It is embedded in what it wakes, and stays
// where it is from `on_abort` to `off_abort`.
Abort_Listener :: struct {
	notify:         proc(listener: ^Abort_Listener),
	next, previous: ^Abort_Listener,
}

is_aborted :: proc(signal: ^Abort_Signal) -> bool {
	return signal != nil && sync.atomic_load(&signal.aborted)
}

// Abort `signal` and everything that listens to it. Only the first call acts.
abort :: proc(signal: ^Abort_Signal) {
	sync.guard(&signal.mutex)
	if signal.aborted {
		return
	}
	sync.atomic_store(&signal.aborted, true)
	sync.cond_broadcast(&signal.cond)
	for listener := signal.listeners; listener != nil; listener = listener.next {
		listener->notify()
	}
}

// Call `listener.notify` when `signal` aborts, at once when it has. The signal
// is locked during the call, which must not use that signal; it may abort
// another, which is how one signal derives from another.
on_abort :: proc(signal: ^Abort_Signal, listener: ^Abort_Listener) {
	if signal == nil {
		return
	}
	sync.guard(&signal.mutex)
	listener.previous = nil
	listener.next = signal.listeners
	if listener.next != nil {
		listener.next.previous = listener
	}
	signal.listeners = listener
	if signal.aborted {
		listener->notify()
	}
}

// After this returns, `listener.notify` neither runs nor will.
off_abort :: proc(signal: ^Abort_Signal, listener: ^Abort_Listener) {
	if signal == nil {
		return
	}
	sync.guard(&signal.mutex)
	if listener.previous != nil {
		listener.previous.next = listener.next
	} else {
		signal.listeners = listener.next
	}
	if listener.next != nil {
		listener.next.previous = listener.previous
	}
}

// Sleep for `duration`, or until `signal` aborts: whether it did.
sleep_unless_aborted :: proc(signal: ^Abort_Signal, duration: time.Duration) -> bool {
	if signal == nil {
		time.sleep(duration)
		return false
	}
	started := time.tick_now()
	sync.guard(&signal.mutex)
	for !signal.aborted {
		left := duration - time.tick_since(started)
		if left <= 0 {
			return false
		}
		sync.cond_wait_with_timeout(&signal.cond, &signal.mutex, left)
	}
	return true
}

@(private)
refuse_if_aborted :: proc(signal: ^Abort_Signal) -> Error {
	return is_aborted(signal) ? Aborted{} : nil
}

// What an operation that failed with `err` failed of: once `signal` aborted, of
// that, whatever it says. An answer it still gave stands.
@(private)
settle :: proc {
	settle_error,
	settle_answer,
}

@(private = "file")
settle_error :: proc(signal: ^Abort_Signal, err: Error) -> Error {
	return err != nil && is_aborted(signal) ? Aborted{} : err
}

@(private = "file")
settle_answer :: proc(signal: ^Abort_Signal, answer: $T, err: Error) -> (T, Error) {
	return answer, settle_error(signal, err)
}
