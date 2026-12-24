package wire2

import "core:fmt"
import "core:strings"
import "core:testing"

import "pa:json"
import "pa:wire"

@(test)
what_a_session_is_created_with_prints_without_its_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, _ := json.parse(
		`{"path":"/s/a.jsonl","launchEnv":{"KEY":"in-the-environment"},"options":{"apiKey":"in-the-options"}}`,
	)
	create: Session_Create
	testing.expect(t, wire.decode(document, &create))
	testing.expect(t, json.equal(wire.encode(create), document))
	printed := fmt.tprintf("%v %#v", create, create)
	testing.expect(t, strings.contains(printed, "/s/a.jsonl"))
	testing.expect(t, !strings.contains(printed, "in-the"))
}
