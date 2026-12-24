package wire2

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Client_Frame,
		Outcome,
		Server_Frame,
		Session_Create,
		Session_Parent,
		Since,
	}
	recorded.replay(t, #load("testdata/documents.json"), types)
}
