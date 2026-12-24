package themes

import "core:testing"

import "pa:json"

@(test)
a_built_in_theme_is_found_by_the_name_its_file_has :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for theme in BUILTIN {
		document, is_found := find(theme.name)
		testing.expect(t, is_found)
		value, err := json.parse(document)
		testing.expect_value(t, err, nil)
		testing.expect(t, json.equal(json.get(value, "name"), theme.name))
	}
	_, is_found := find("none")
	testing.expect(t, !is_found)
}
