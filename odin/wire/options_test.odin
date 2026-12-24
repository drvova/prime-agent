package wire

import "core:testing"

import "pa:json"

@(private = "file")
Options :: struct {
	path:   string,
	name:   Maybe(string),
	often:  bool `wire:",optional"`,
	size:   u64 `wire:"max_size,optional"`,
	offset: int `wire:",optional"`,
	color:  enum {
		Dark_Red,
		Blue,
	} `wire:",optional"`,
}

@(test)
options_are_read_over_their_defaults :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	options := Options {
		size  = 7,
		often = true,
	}
	document, _ := json.parse(`{"path":"p","name":null,"often":false,"color":"blue"}`)
	testing.expect_value(t, decode_options(document, &options), "")
	testing.expect_value(t, options, Options{path = "p", size = 7, color = .Blue})
}

@(test)
what_is_wrong_with_options_is_said_without_their_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([][2]string {
			{`[]`, "expected an object of options"},
			{`null`, "expected an object of options"},
			{`{}`, "missing field `path`"},
			{
				`{"maxSize":1}`,
				"unknown field `maxSize`, expected one of `path`, `name`, `often`, `max_size`, `offset`, `color`",
			},
			{`{"path":5}`, "`path`: expected a string"},
			{`{"path":null}`, "`path`: expected a string"},
			{`{"name":5}`, "`name`: expected a string"},
			{`{"often":null}`, "`often`: expected true or false"},
			{`{"max_size":-1}`, "`max_size`: expected a whole number, 0 or more"},
			{`{"max_size":1.5}`, "`max_size`: expected a whole number, 0 or more"},
			{`{"offset":"1"}`, "`offset`: expected a whole number"},
			{`{"color":"green"}`, "`color`: expected `darkRed` or `blue`"},
		}) {
		options: Options
		document, _ := json.parse(c[0])
		testing.expect_value(t, decode_options(document, &options), c[1])
	}
}
