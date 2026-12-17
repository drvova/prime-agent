package main

// Native host: owns process lifecycle, the Janet VM, transport and credential policy.
// Evaluates the given Janet files in one environment, then runs the event loop.
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import curl "vendor:curl"

main :: proc() {
	if len(os.args) < 2 {
		fmt.println("usage: prime-odin <Janet source> [more source files...]")
		return
	}
	if !load_credential_bindings() {
		fmt.eprintln("invalid PRIME_CREDENTIAL_BINDINGS")
		os.exit(2)
	}
	if curl.global_init(curl.GLOBAL_DEFAULT) != .E_OK {
		fmt.eprintln("libcurl initialization failed")
		os.exit(1)
	}
	defer curl.global_cleanup()
	libc.signal(libc.SIGINT, interrupt)

	if janet_init() != 0 {
		fmt.eprintln("Janet initialization failed")
		os.exit(1)
	}
	defer janet_deinit()
	env := janet_core_env(nil)
	janet_def(env, "native/http", janet_wrap_cfunction(native_http),
		"(native/http request on-chunk)\n\nStreams one HTTP request; secrets are injected natively.")
	janet_def(env, "native/credential-bound?", janet_wrap_cfunction(native_credential_bound),
		"(native/credential-bound? name url)\n\nWhether native policy sends credential name to url.")

	for path in os.args[1:] {
		bytes, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintln("cannot read:", path)
			os.exit(1)
		}
		source := strings.clone_to_cstring(string(bytes))
		name := strings.clone_to_cstring(path)
		// A null result pointer is supported by janet_dostring.
		status := janet_dostring(env, source, name, nil)
		delete(bytes)
		delete(source)
		delete(name)
		if status != 0 do os.exit(1)
	}
	janet_loop()
}
