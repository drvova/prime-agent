package main

// Native host: owns process lifecycle, the Janet VM, transport and credential policy.
// Evaluates the given Janet files in one environment, then runs the event loop.
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import curl "vendor:curl"

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "--worker" do os.exit(worker_main(os.args[2:]))
	if len(os.args) < 2 {
		fmt.println("usage: prime-odin <Janet source> [more source files...]")
		return
	}
	load_approval_settings()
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
	janet_def(env, "native/isolate", janet_wrap_cfunction(native_isolate),
		"(native/isolate files source limits)\n\nEvaluates untrusted source in a sandboxed worker process.")
	janet_def(env, "native/sha256", janet_wrap_cfunction(native_sha256), "(native/sha256 bytes)")
	janet_def(env, "native/write-atomic", janet_wrap_cfunction(native_write_atomic),
		"(native/write-atomic path bytes)\n\nDurably replaces path.")
	janet_def(env, "native/confirm", janet_wrap_cfunction(native_confirm),
		"(native/confirm summary hash)\n\nAsks the human on the terminal; returns an approval token or nil.")
	janet_def(env, "native/approved?", janet_wrap_cfunction(native_approved),
		"(native/approved? hash token)\n\nWhether token approves hash.")

	for path in os.args[1:] {
		if !evaluate_file(env, path) {
			libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
			os.exit(1)
		}
	}
	janet_loop()
}

evaluate_file :: proc(env: ^Janet_Table, path: string) -> bool {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read:", path)
		return false
	}
	defer delete(bytes)
	source := strings.clone_to_cstring(string(bytes))
	defer delete(source)
	name := strings.clone_to_cstring(path)
	defer delete(name)
	// A null result pointer is supported by janet_dostring.
	return janet_dostring(env, source, name, nil) == 0
}
