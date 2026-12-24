package daemon

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Roster_Entry,
		Agent_Status,
		Cycle_Direction,
		Closing_Reason,
		Command,
		Command_Envelope,
		Client_Frame,
		Death_Outcome,
		Death,
		Error_Info,
		Event_Cursor,
		Event_Envelope,
		Event_Meta,
		Outbound,
		Protocol,
		Replay,
		Response,
		Resume_Cursor,
		Runtime_Identity,
		Saved_Session,
		Closed_Reason,
		Lifecycle,
		Snapshot,
		Update_Resume,
		Fork_Position,
		Import_Phase,
		Crash,
		Fault,
		Snapshot_Purpose,
		Streaming_Behavior,
		Transcript_Page,
		Update_Intent,
		Prepared_Marker,
		Process_Identity,
		Roster,
		Roster_Binary,
		Roster_Heartbeat,
		Roster_In_Flight,
		Roster_Queue,
		Roster_Session,
		Roster_Session_Kind,
		Roster_Subagent,
		Roster_Worker,
		Update_State,
		Update_Status,
		Update_Counts,
		Update_Failure,
		Supervisor_Identity,
	}
	// The release forgot a code it did not know, with the members beside it. Here
	// the error keeps them.
	differences := []recorded.Difference {
		{"Error_Info", recorded.ANY, "code", "xxxxxx=x="},
		{"Error_Info", 9, "written", `{"code":"something_new"}`},
		{"Error_Info", 9, "anotherMember", "="},
		{"Error_Info", 11, "written", `{"code":"from_a_newer_release","detail":1}`},
		{"Error_Info", 11, "anotherMember", "="},
		{"Error_Info", 11, "detail", "========="},
		{
			"Response",
			10,
			"written",
			`{"id":"text","command":"text","success":true,"data":{"a":[1,null]},"error":"text","errorInfo":{"code":"something_new"}}`,
		},
	}
	// The release wrote the tag of a user's block after the block's members, and the
	// unlisted members of a snapshot's beginning twice.
	restated := []string{"Command", "Event_Envelope", "Outbound", "Snapshot"}
	recorded.replay(t, #load("testdata/documents.json"), types, differences, restated = restated)
}
