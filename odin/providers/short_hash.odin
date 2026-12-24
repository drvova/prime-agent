package providers

import "core:strings"

// A short name for `text` where its own is too long for a provider. Stored sessions have
// calls named by it, so it stays what it is.
short_hash :: proc(text: string) -> string {
	h1, h2: u32 = 0xdeadbeef, 0x41c6ce57
	mix :: proc(h1, h2: ^u32, unit: u32) {
		h1^ = (h1^ ~ unit) * 2654435761
		h2^ = (h2^ ~ unit) * 1597334677
	}
	// By UTF-16 units.
	for r in text {
		if r > 0xffff {
			mix(&h1, &h2, 0xd800 + u32(r - 0x10000) >> 10)
			mix(&h1, &h2, 0xdc00 + u32(r - 0x10000) & 0x3ff)
		} else {
			mix(&h1, &h2, u32(r))
		}
	}
	h1 = (h1 ~ h1 >> 16) * 2246822507 ~ (h2 ~ h2 >> 13) * 3266489909
	h2 = (h2 ~ h2 >> 16) * 2246822507 ~ (h1 ~ h1 >> 13) * 3266489909
	b := strings.builder_make()
	write_base36(&b, h2)
	write_base36(&b, h1)
	return strings.to_string(b)
}

@(private = "file")
write_base36 :: proc(b: ^strings.Builder, number: u32) {
	if number >= 36 {
		write_base36(b, number / 36)
	}
	digits := "0123456789abcdefghijklmnopqrstuvwxyz"
	strings.write_byte(b, digits[number % 36])
}
