package control

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Adjust_Reason,
		Learned,
		Limit_Report,
		Limit_Window,
		Observation,
		Outcome,
		Priority,
		Target,
	}
	recorded.replay(t, #load("testdata/documents.json"), types)
}
