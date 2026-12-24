#+build linux, darwin, freebsd, openbsd, netbsd
package platform

import "core:os"
import "core:sys/posix"

// The systems name these; core does not. Only Linux has the first.
@(private = "file")
OLCUC :: 0x2 when ODIN_OS == .Linux else 0
@(private)
ECHOCTL :: 0x200 when ODIN_OS == .Linux else 0x40
@(private = "file")
VREPRINT :: 12 when ODIN_OS == .Linux else 6
@(private = "file")
VWERASE :: 14 when ODIN_OS == .Linux else 4
@(private = "file")
VLNEXT :: 15 when ODIN_OS == .Linux else 14

// The process's terminal, or its standard input where that is one.
@(private = "file")
open_terminal :: proc() -> (file: ^os.File, fd: posix.FD, state: posix.termios, ok: bool) {
	INPUT :: "/proc/self/fd/0" when ODIN_OS == .Linux else "/dev/fd/0"
	err: os.Error
	file, err = os.open("/dev/tty")
	if err != nil {
		file, err = os.open(INPUT)
	}
	if err != nil {
		return
	}
	fd = posix.FD(os.fd(file))
	if posix.tcgetattr(fd, &state) != .OK {
		os.close(file)
		return
	}
	return file, fd, state, true
}

// Lets output through again that a Ctrl+S stopped. The system does so only as flow
// control goes off: setting the terminal up anew leaves it stopped.
restart_output :: proc() {
	file, fd, state, is_open := open_terminal()
	if !is_open {
		return
	}
	defer os.close(file)
	without := state
	without.c_iflag -= {.IXON}
	if posix.tcsetattr(fd, .TCSANOW, &without) == .OK {
		posix.tcsetattr(fd, .TCSANOW, &state)
	}
}

// Leaves the terminal as a shell expects it, whatever a program made of it.
repair_terminal :: proc() -> Terminal_Repair {
	file, fd, state, is_open := open_terminal()
	if !is_open {
		return .Unavailable
	}
	defer os.close(file)
	if is_sound(state) {
		return .Sound
	}
	make_sound(&state)
	return .Repaired if posix.tcsetattr(fd, .TCSANOW, &state) == .OK else .Unavailable
}

@(private)
is_sound :: proc(state: posix.termios) -> bool {
	return state.c_lflag >= {.ICANON, .ECHO}
}

// `stty sane` without what is each system's own taste.
@(private)
make_sound :: proc(state: ^posix.termios) {
	state.c_iflag -= {.IGNBRK, .BRKINT, .PARMRK, .ISTRIP, .INLCR, .IGNCR}
	state.c_iflag += {.ICRNL, .IXON}
	state.c_oflag -= {.OCRNL, .OFILL}
	state.c_oflag &= transmute(posix.COutput_Flags)posix.tcflag_t(~u32(OLCUC))
	state.c_oflag += {.OPOST, .ONLCR}
	state.c_lflag -= {.ECHONL}
	state.c_lflag &= transmute(posix.CLocal_Flags)posix.tcflag_t(~u32(ECHOCTL))
	state.c_lflag += {.ISIG, .ICANON, .ECHO, .ECHOE, .ECHOK, .IEXTEN}
	keys := ([^]posix.cc_t)(&state.c_cc)
	for key in ([?][2]int {
			{int(posix.VINTR), 3},
			{int(posix.VQUIT), 28},
			{int(posix.VERASE), 127},
			{int(posix.VKILL), 21},
			{int(posix.VEOF), 4},
			{int(posix.VSTART), 17},
			{int(posix.VSTOP), 19},
			{int(posix.VSUSP), 26},
			{VREPRINT, 18},
			{VWERASE, 23},
			{VLNEXT, 22},
			{int(posix.VMIN), 1},
		}) {
		keys[key[0]] = posix.cc_t(key[1])
	}
}

// The next four matter on Windows alone.

prepare_console :: proc() {}

restore_console :: proc() {}

is_input_unreadable :: proc() -> bool {
	return false
}

// The other systems' clipboards are read through their own programs.
clipboard_image :: proc(
	allocator := context.allocator,
) -> (
	image: Clipboard_Image,
	err: os.Error,
) {
	return {}, nil
}

clipboard_text :: proc(
	allocator := context.allocator,
) -> (
	text: string,
	has_text: bool,
	err: os.Error,
) {
	return "", false, nil
}
