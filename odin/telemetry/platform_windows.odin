#+private
package telemetry

c_library :: proc() -> (family, version: string) {
	return "none", UNKNOWN
}

system_release :: proc() -> string {
	return UNKNOWN
}
