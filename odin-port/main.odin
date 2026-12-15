package main

import "core:fmt"
import "core:os"
import "core:strings"

foreign import janet "system:janet"
foreign janet {
    janet_init :: proc "c" () -> c.int ---
    janet_deinit :: proc "c" () ---
    janet_core_env :: proc "c" (replacements: rawptr) -> rawptr ---
    janet_dostring :: proc "c" (env: rawptr, source, path: cstring, out: rawptr) -> c.int ---
}
import c "core:c"

main :: proc() {
    if janet_init() != 0 {
        fmt.eprintln("Janet initialization failed")
        os.exit(1)
    }
    defer janet_deinit()
    env := janet_core_env(nil)
    // A null result pointer is supported by janet_dostring.
    if len(os.args) < 2 {
        fmt.println("usage: prime-odin <Janet source> [more source files...]")
        return
    }
    for path in os.args[1:] {
        bytes, ok := os.read_entire_file(path)
        if !ok {
            fmt.eprintln("cannot read:", path)
            os.exit(1)
        }
        source := strings.clone_to_cstring(string(bytes))
        name := strings.clone_to_cstring(path)
        status := janet_dostring(env, source, name, nil)
        delete(bytes)
        delete(source)
        delete(name)
        if status != 0 {
            os.exit(1)
        }
    }
}
