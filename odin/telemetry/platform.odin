package telemetry

import "base:runtime"
import "core:os"
import "core:strings"
// Used on amd64 alone.
@(require) import "core:sys/info"
import "pa:wire"

// Set to `internal` or `test`, it says where the events come from.
@(private = "file")
ORIGIN_VARIABLE :: "PRIME_AGENT_TELEMETRY_ORIGIN"

@(private)
UNKNOWN :: "unknown"

// The properties every event carries, allocated in `allocator`; free them with
// `wire.destroy`. A fact the system does not give reads `unknown`.
base_properties :: proc(
	version, execution_mode: string,
	allocator := context.allocator,
) -> []Property {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	libc, libc_version := c_library()
	release := strings.trim_space(system_release())
	properties := [?]Property {
		{"version", version},
		{"schema_version", SCHEMA_VERSION},
		{"build_channel", build_channel(version)},
		{
			"workload_origin",
			workload_origin(execution_mode, os.get_env(ORIGIN_VARIABLE, context.temp_allocator)),
		},
		{"schema_revision", SCHEMA_REVISION},
		{"os_family", OS_FAMILY},
		{"architecture", ARCHITECTURE},
		{"install_method", "binary"},
		{"execution_mode", execution_mode},
		{"libc", libc},
		{"libc_version", libc_version},
		{"cpu_baseline", cpu_baseline()},
		{"os_release", release == "" ? UNKNOWN : release},
		// Only a macOS build of the past had a value.
		{"os_product_version", UNKNOWN},
	}
	return wire.clone(properties[:], allocator)
}

// Reads an on/off environment variable; `set` is false for any other text,
// which overrides nothing.
parse_switch :: proc(text: string) -> (on, set: bool) {
	word := strings.trim_space(text)
	for name in ([?]string{"1", "true", "yes", "on"}) {
		if strings.equal_fold(word, name) {
			return true, true
		}
	}
	for name in ([?]string{"0", "false", "no", "off"}) {
		if strings.equal_fold(word, name) {
			return false, true
		}
	}
	return false, false
}

// The names Node has for these, which earlier releases of the product sent.
@(private = "file")
OS_FAMILY ::
	"win32" when ODIN_OS == .Windows else
	"linux" when ODIN_OS == .Linux else
	"macos" when ODIN_OS == .Darwin else
	"freebsd" when ODIN_OS == .FreeBSD else
	"openbsd" when ODIN_OS == .OpenBSD else
	"netbsd" when ODIN_OS == .NetBSD else
	UNKNOWN

@(private = "file")
ARCHITECTURE ::
	"x64" when ODIN_ARCH == .amd64 else
	"arm64" when ODIN_ARCH == .arm64 else
	"ia32" when ODIN_ARCH == .i386 else
	"arm" when ODIN_ARCH == .arm32 else
	"riscv64" when ODIN_ARCH == .riscv64 else
	UNKNOWN

@(private = "file")
build_channel :: proc(version: string) -> string {
	when ODIN_DEBUG {
		return "development"
	} else {
		beta := strings.contains(version, "-") && strings.contains(version, "beta")
		return beta ? "prerelease" : "release"
	}
}

@(private)
workload_origin :: proc(execution_mode, origin: string) -> string {
	switch strings.trim_space(origin) {
	case "internal":
		return "internal"
	case "test":
		return "test"
	}
	return execution_mode == "interactive" ? "interactive" : "automated"
}

@(private = "file")
cpu_baseline :: proc() -> string {
	when ODIN_ARCH == .amd64 {
		return .avx2 in info.cpu_features() ? "avx2" : "no_avx2"
	} else {
		return "not_applicable"
	}
}
