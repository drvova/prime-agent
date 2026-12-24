// How work is told to stop.
package abort

import "core:sync"
import "core:time"

// A flag that is raised once and wakes those that wait for it. Everything a run
// does is given one, and stops by observing it: nothing is ever cut off from
// outside. Its zero value is ready to use, and a nil signal never aborts.
Signal :: struct {
	aborted:   bool,
	mutex:     sync.Mutex,
	cond:      sync.Cond,
	listeners: ^Listener,
}

// A procedure told of an abort. It is embedded in what it wakes, and stays
// where it is from `listen` to `unlisten`.
Listener :: struct {
	notify:         proc(listener: ^Listener),
	next, previous: ^Listener,
}

is_raised :: proc(signal: ^Signal) -> bool {
	return signal != nil && sync.atomic_load(&signal.aborted)
}

// Abort `signal` and everything that listens to it. Only the first call acts.
raise :: proc(signal: ^Signal) {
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
listen :: proc(signal: ^Signal, listener: ^Listener) {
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
unlisten :: proc(signal: ^Signal, listener: ^Listener) {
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
sleep :: proc(signal: ^Signal, duration: time.Duration) -> bool {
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
