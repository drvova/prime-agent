package main

// Durable-storage and approval primitives for versioned behaviour (generations).
//   (native/sha256 bytes)          -> lowercase hex digest
//   (native/write-atomic path s)   -> true; temp file, fsync, rename, fsync directory
//   (native/confirm summary)       -> true only if a human types "yes" on the controlling
//                                    terminal. Stdin and model output cannot answer, and
//                                    isolated workers do not have this native.
import "base:runtime"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

native_sha256 :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	data, ok := jbytes(argv[0])
	if !ok do janet_panic("native/sha256: expected bytes")
	digest := hash.hash_string(.SHA256, data, context.temp_allocator)
	return jstring(string(hex.encode(digest, context.temp_allocator)))
}

@(private = "file")
write_atomic :: proc(path, data: string) -> bool {
	dir := filepath.dir(path)
	temp, err := os.create_temp_file(dir, ".prime-write-*")
	if err != nil do return false
	temp_name := strings.clone(os.name(temp), context.temp_allocator)
	written, write_err := os.write_string(temp, data)
	synced := write_err == nil && written == len(data) && os.sync(temp) == nil
	os.close(temp)
	if !synced || os.rename(temp_name, path) != nil {
		os.remove(temp_name)
		return false
	}
	if d, dir_err := os.open(dir); dir_err == nil {
		os.sync(d)
		os.close(d)
	}
	return true
}

native_write_atomic :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	failed: cstring
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 2)
		path, path_ok := jbytes(argv[0])
		data, data_ok := jbytes(argv[1])
		if !path_ok || !data_ok do failed = "native/write-atomic: expected (path bytes)"
		else if !write_atomic(path, data) do failed = "native/write-atomic: write failed"
	}
	if failed != nil do janet_panic(failed)
	return janet_wrap_boolean(1)
}

native_confirm :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	summary, _ := jbytes(argv[0])
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return janet_wrap_boolean(0)
	defer os.close(tty)
	fmt.fprintf(tty, "%s\nType yes to approve: ", summary)
	answer: [16]u8
	n, _ := os.read(tty, answer[:])
	return janet_wrap_boolean(strings.trim_space(string(answer[:n])) == "yes" ? 1 : 0)
}
