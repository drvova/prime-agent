package wire

import "core:testing"

import "pa:json"

@(private = "file")
Leaf :: struct {
	_:       struct {} `wire:"type,const=leaf"`,
	leaf_id: string,
	count:   u64 `wire:",optional"`,
}

@(private = "file")
Branch :: struct {
	_:        struct {} `wire:"type,const=branch"`,
	children: []Node,
	note:     Maybe(string),
	pinned:   bool `wire:",omit"`,
	extra:    json.Value `wire:",flatten"`,
}

@(private = "file")
Node :: union {
	Leaf,
	Branch,
}

@(test)
a_recursive_type_reads_and_writes_by_its_declaration :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	TREE :: `{"type":"branch","children":[{"type":"leaf","leafId":"a","count":3},{"type":"branch","children":[],"note":"n","pinned":true}],"other":[1]}`
	document, _ := json.parse(TREE)
	node: Node
	testing.expect(t, decode(document, &node))
	testing.expect_value(t, json.to_string(encode(node)), TREE)
	for refused in ([]string {
			`{"type":"twig"}`,
			`{"type":"leaf"}`,
			`{"type":"leaf","leafId":"a","count":-1}`,
			`{"type":"leaf","leafId":"a","count":1.5}`,
			`{"type":"branch","children":[{"type":"twig"}]}`,
		}) {
		wrong, _ := json.parse(refused)
		testing.expectf(t, !decode(wrong, &node), "%s was read", refused)
	}
}

// The test runner reports what `destroy` leaves behind or frees twice.
@(test)
a_clone_owns_everything_it_holds :: proc(t: ^testing.T) {
	allocator := context.allocator
	copy: Node
	{
		text := [1]byte{'a'}
		leaves := [1]Node{Leaf{leaf_id = string(text[:]), count = 1}}
		members := [1]json.Member{{"k", string(text[:])}}
		copy = clone(
			Node(Branch{children = leaves[:], note = string(text[:]), extra = json.Object(members[:])}),
		)
		text[0], leaves[0], members[0] = 'z', nil, {}
	}
	defer destroy(&copy, allocator)
	context.allocator = context.temp_allocator
	written := json.to_string(encode(copy))
	testing.expect_value(
		t,
		written,
		`{"type":"branch","children":[{"type":"leaf","leafId":"a","count":1}],"note":"a","k":"a"}`,
	)
}

@(private = "file")
Point :: struct {
	x: i8,
	y: int `wire:",optional"`,
}

@(private = "file")
Closed :: struct {
	_:        struct {} `wire:",kebab,closed"`,
	at_point: Point `wire:",lenient"`,
}

@(test)
a_struct_says_what_it_takes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := []struct {
		document: string,
		// "" when it is refused.
		written:  string,
	} {
		{`{"at-point":{"x":1,"y":2}}`, `{"at-point":{"x":1,"y":2}}`},
		// Nothing stays of what was read before the member that does not fit.
		{`{"at-point":{"x":1,"y":"2"}}`, `{}`},
		{`{"at-point":{"x":-128}}`, `{"at-point":{"x":-128,"y":0}}`},
		{`{"at-point":{"x":128}}`, `{}`},
		{`{"at-point":{"x":1},"more":1}`, ""},
		{`{"atPoint":{"x":1}}`, ""},
	}
	for c in cases {
		document, _ := json.parse(c.document)
		value: Closed
		is_read := decode(document, &value)
		testing.expectf(t, is_read == (c.written != ""), "%s", c.document)
		if is_read {
			testing.expect_value(t, json.to_string(encode(value)), c.written)
		}
	}
}
