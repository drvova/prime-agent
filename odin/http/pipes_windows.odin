package http

// Windows has no such signal.
@(private)
survive_broken_pipes :: proc() {}
