package platform

// The account a process with the machine's highest rights acts as.
ELEVATED_ACCOUNT :: "Administrator" when ODIN_OS == .Windows else "root"

// Whether a process has the machine's highest rights without asking for them, or
// only its user's own.
Elevation :: enum {
	Standard,
	Elevated,
}

// A moment on the local calendar and clock.
Local_Time :: struct {
	year:    int,
	// From 1.
	month:   int,
	day:     int,
	// 0 is Sunday.
	weekday: int,
	hour:    int,
	minute:  int,
}
