// The colours the product ships with, as the files a user's own theme is written
// after. The terminal and the exported page read the same ones.
package themes

Theme :: struct {
	name:     string,
	document: string,
}

// In the order they are offered; the first is the default.
@(rodata)
BUILTIN := [?]Theme {
	{"prime", #load("files/prime.json", string)},
	{"dark", #load("files/dark.json", string)},
	{"light", #load("files/light.json", string)},
}

// The document of the built-in theme `name`.
find :: proc(name: string) -> (document: string, ok: bool) {
	for theme in BUILTIN {
		if theme.name == name {
			return theme.document, true
		}
	}
	return "", false
}
