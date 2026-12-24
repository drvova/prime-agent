package platform

import "core:fmt"
import "core:hash"
import "core:io"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"

import "pa:scope"

// One instance listens at a time. With two, a client could reach the one no `accept`
// waits on.
Listener :: struct {
	name:    win.wstring,
	// The instance that listens; nil when it could not be made.
	next:    ^win.HANDLE,
	stopped: win.HANDLE,
}

Stream :: struct {
	pipe:         win.HANDLE,
	// Each direction's own, as both may wait at once.
	read:         win.HANDLE,
	written:      win.HANDLE,
	hung_up:      win.HANDLE,
	read_timeout: time.Duration,
}

// A pipe's name stands for itself. Any other path is given a pipe by its absolute
// spelling, in lower case, so that both sides come to the same one.
@(private)
pipe_name :: proc(path: string) -> (name: string, err: os.Error) {
	if is_pipe_name(strings.to_lower(path, context.temp_allocator)) {
		return path, nil
	}
	absolute := path
	if !os.is_absolute_path(path) {
		directory := scope.directory(context.temp_allocator) or_return
		absolute = os.join_path({directory, path}, context.temp_allocator) or_return
	}
	spelling := strings.to_lower(absolute, context.temp_allocator)
	return fmt.tprintf(
		`\\.\pipe\prime-agent-explicit-%016x`,
		hash.fnv64a(transmute([]byte)spelling),
	), nil
}

@(private = "file")
is_pipe_name :: proc(path: string) -> bool {
	if strings.has_prefix(path, `\\.\pipe\`) || strings.has_prefix(path, `\\?\pipe\`) {
		return true
	}
	if !strings.has_prefix(path, `\\`) {
		return false
	}
	rest := path[2:]
	server := strings.index_any(rest, `\/`)
	if server <= 0 {
		return false
	}
	share := rest[server + 1:]
	end := strings.index_any(share, `\/`)
	return (share[:end] if end >= 0 else share) == "pipe"
}

@(private = "file")
new_instance :: proc(name: win.wstring, first: win.DWORD = 0) -> win.HANDLE {
	BUFFER :: 65536
	ANY_NUMBER :: 255
	return win.CreateNamedPipeW(
		name,
		win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_OVERLAPPED | first,
		win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS,
		ANY_NUMBER,
		BUFFER,
		BUFFER,
		0,
		nil,
	)
}

// Fails when another process has a pipe of this name. None is ever left behind: a
// pipe goes with its process.
listen :: proc(path: string) -> (listener: Listener, problem: Endpoint_Problem) {
	name, err := pipe_name(path)
	if err != nil {
		return {}, err
	}
	listener.name = win.utf8_to_wstring(name, context.allocator)
	first := new_instance(listener.name, win.FILE_FLAG_FIRST_PIPE_INSTANCE)
	if first == win.INVALID_HANDLE_VALUE {
		problem = last_error()
		free(rawptr(listener.name))
		return {}, problem
	}
	listener.next = new_clone(first)
	listener.stopped = win.CreateEventW(nil, true, false, nil)
	return listener, nil
}

// Waits for the next client; false once the listener was stopped.
accept :: proc(listener: Listener) -> (stream: Stream, err: os.Error, is_listening: bool) {
	if listener.next^ == nil {
		listener.next^ = new_instance(listener.name)
		if listener.next^ == win.INVALID_HANDLE_VALUE {
			listener.next^ = nil
			return {}, last_error(), true
		}
	}
	pipe := listener.next^
	connected := win.CreateEventW(nil, true, false, nil)
	defer win.CloseHandle(connected)
	operation := win.OVERLAPPED {
		hEvent = connected,
	}
	is_done := win.ConnectNamedPipe(pipe, &operation)
	code := win.GetLastError()
	if !is_done && code != win.ERROR_PIPE_CONNECTED {
		if code == win.ERROR_IO_PENDING {
			_, code = finish(pipe, &operation, listener.stopped, 0)
		}
		switch code {
		case win.ERROR_SUCCESS:
		case win.ERROR_OPERATION_ABORTED:
			return {}, nil, false
		case:
			// A client that came and went leaves the instance of no use.
			err = os.Platform_Error(code)
			win.CloseHandle(pipe)
			listener.next^ = nil
			return {}, err, true
		}
	}
	replacement := new_instance(listener.name)
	listener.next^ = nil if replacement == win.INVALID_HANDLE_VALUE else replacement
	return stream_of(pipe), nil, true
}

// Waits until the operation is over, `stopped` is set or `timeout` has passed (0 is
// never), and in the last two cases takes it back. Nothing of it is left running, so
// its buffer may go.
@(private = "file")
finish :: proc(
	pipe: win.HANDLE,
	operation: ^win.OVERLAPPED,
	stopped: win.HANDLE,
	timeout: time.Duration,
) -> (
	count: int,
	code: win.DWORD,
) {
	events := [2]win.HANDLE{operation.hEvent, stopped}
	limit := win.INFINITE if timeout == 0 else win.DWORD(max(timeout / time.Millisecond, 1))
	waited := win.WaitForMultipleObjects(len(events), raw_data(events[:]), false, limit)
	if waited != win.WAIT_OBJECT_0 {
		win.CancelIoEx(pipe, operation)
	}
	moved: win.DWORD
	if win.GetOverlappedResult(pipe, operation, &moved, true) {
		return int(moved), win.ERROR_SUCCESS
	}
	code = win.GetLastError()
	if waited == win.WAIT_TIMEOUT && code == win.ERROR_OPERATION_ABORTED {
		code = win.WAIT_TIMEOUT
	}
	return 0, code
}

@(private = "file")
stream_of :: proc(pipe: win.HANDLE) -> Stream {
	return {
		pipe = pipe,
		read = win.CreateEventW(nil, true, false, nil),
		written = win.CreateEventW(nil, true, false, nil),
		hung_up = win.CreateEventW(nil, true, false, nil),
	}
}

stop_listening :: proc(listener: Listener) {
	win.SetEvent(listener.stopped)
}

close_listener :: proc(listener: Listener) {
	if listener.next^ != nil {
		win.CloseHandle(listener.next^)
	}
	win.CloseHandle(listener.stopped)
	free(listener.next)
	free(rawptr(listener.name))
}

// Waits for a listener between two clients, for a while.
connect :: proc(path: string) -> (stream: Stream, problem: Endpoint_Problem) {
	PAUSE :: 50 * time.Millisecond
	LONGEST :: 10 * time.Second
	name, err := pipe_name(path)
	if err != nil {
		return {}, err
	}
	since := time.tick_now()
	for {
		pipe := win.CreateFileW(
			win.utf8_to_wstring(name, context.temp_allocator),
			win.GENERIC_READ | win.GENERIC_WRITE,
			0,
			nil,
			win.OPEN_EXISTING,
			// The server learns who the client is and cannot act as it.
			win.FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT,
			nil,
		)
		if pipe != win.INVALID_HANDLE_VALUE {
			return stream_of(pipe), nil
		}
		if win.GetLastError() != win.ERROR_PIPE_BUSY {
			return {}, last_error()
		}
		if time.tick_since(since) + PAUSE > LONGEST {
			return {}, fmt.tprintf("named pipe %s stayed busy for more than %v", name, LONGEST)
		}
		time.sleep(PAUSE)
	}
}

@(private = "file")
SECURITY_SQOS_PRESENT :: 0x0010_0000

// From now on a read that has waited this long for its first byte gives up with
// `.Timeout`; 0 has it wait for ever.
set_read_timeout :: proc(stream: ^Stream, timeout: time.Duration) -> os.Error {
	stream.read_timeout = timeout
	return nil
}

@(private = "file")
stream_error :: proc(code: win.DWORD) -> os.Error {
	switch code {
	case win.ERROR_SUCCESS:
		return nil
	case win.WAIT_TIMEOUT:
		return .Timeout
	case win.ERROR_BROKEN_PIPE, win.ERROR_OPERATION_ABORTED:
		return io.Error.EOF
	case:
		return os.Platform_Error(code)
	}
}

// Reads what has come, at least a byte. `.EOF` once the other side is done.
read_stream :: proc(stream: ^Stream, buffer: []byte) -> (count: int, err: os.Error) {
	operation := win.OVERLAPPED {
		hEvent = stream.read,
	}
	if !win.ReadFile(stream.pipe, raw_data(buffer), win.DWORD(len(buffer)), nil, &operation) {
		if code := win.GetLastError(); code != win.ERROR_IO_PENDING {
			return 0, stream_error(code)
		}
	}
	code: win.DWORD
	count, code = finish(stream.pipe, &operation, stream.hung_up, stream.read_timeout)
	return count, stream_error(code)
}

write_stream :: proc(stream: ^Stream, bytes: []byte) -> os.Error {
	LARGEST :: 1 << 30
	left := bytes
	for len(left) > 0 {
		operation := win.OVERLAPPED {
			hEvent = stream.written,
		}
		size := win.DWORD(min(len(left), LARGEST))
		if !win.WriteFile(stream.pipe, raw_data(left), size, nil, &operation) {
			if code := win.GetLastError(); code != win.ERROR_IO_PENDING {
				return stream_error(code)
			}
		}
		count, code := finish(stream.pipe, &operation, stream.hung_up, 0)
		if code != win.ERROR_SUCCESS {
			return stream_error(code)
		}
		left = left[count:]
	}
	return nil
}

// Ends the calls that wait. The other side learns of it at the close.
hang_up :: proc(stream: ^Stream) {
	win.SetEvent(stream.hung_up)
}

close_stream :: proc(stream: ^Stream) {
	win.CloseHandle(stream.pipe)
	win.CloseHandle(stream.read)
	win.CloseHandle(stream.written)
	win.CloseHandle(stream.hung_up)
}

// A pipe leaves nothing behind to be removed.
is_listener_gone :: proc(path: string) -> bool {
	return false
}
