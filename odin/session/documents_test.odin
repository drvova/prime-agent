package session

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Agent_Context,
		Agent_Message,
		Traffic_Entry,
		Bash_Execution_Message,
		Branch_Summary_Message,
		Cache_Totals,
		Category_Usage,
		Child_Usage_Origin,
		Choice,
		Choice_Note,
		Compaction_History,
		Compaction_Summary_Message,
		Composer_Outcome,
		Context_Breakdown,
		Context_Categories,
		Context_Usage,
		Credential_Pin,
		Custom_Message,
		Daily_Spend,
		Row_Base,
		Row,
		Form_Values,
		Git_Context,
		Goal,
		Goal_Status,
		Goal_Verifier,
		Notification,
		Last_Compaction,
		Model_Spend,
		Note_Image,
		Observed_Rate_Limit,
		Provider_Pacing,
		Provider_Quota,
		Question,
		Question_Item,
		Question_Kind,
		Question_Reply,
		Question_Status,
		Quota_Report,
		Quota_State,
		Quota_Window,
		Request_Cache,
		Session_Cost,
		Header,
		Side_Run_Kind,
		Spend_History,
		Spend,
		Thinning_Savings,
		Todo_Item,
		Todo_List,
		Todo_Status,
		Usage_Section,
	}
	differences := []recorded.Difference {
		// A choice stays a string or an object, as it was read.
		{"Choice", 2, "description", "=-xxxx=x="},
		{"Choice", 3, "written", `{"value":"yes"}`},
		{"Choice", 3, "anotherMember", "-"},
		{"Choice", 3, "value", "xxxxxx=x="},
		{
			"Question_Item",
			4,
			"written",
			`{"key":"text","text":"text","kind":"yes_no","choices":[{"value":"yes"}],"default":["text"],"allowOther":true,"cards":["text"]}`,
		},
		{
			"Question_Item",
			8,
			"written",
			`{"key":"text","text":"text","kind":"multi","choices":[{"value":"yes"}],"default":["text"],"allowOther":true,"cards":["text"]}`,
		},
		{
			"Question_Item",
			12,
			"written",
			`{"key":"text","text":"text","kind":"single","choices":[{"value":"yes"}],"default":["text"],"allowOther":true,"cards":["text"]}`,
		},
		{
			"Question_Item",
			16,
			"written",
			`{"key":"text","text":"text","kind":"text","choices":[{"value":"yes"}],"default":["text"],"allowOther":true,"cards":["text"]}`,
		},
		// The release added `"type":"unknown"` to a row of a type it did not know.
		// Here such a row stays as it is.
		{"Row", recorded.ANY, "", "xxxxxx="},
		{"Row", recorded.ANY, "type", "========="},
		{"Row", 34, "written", `{"id":"text"}`},
		{"Row", 34, "id", "========="},
		{"Row", 34, "anotherMember", "="},
		// A row without data and one whose data is null are one.
		{"Row", recorded.ANY, "data", "=-======="},
		{"Row", recorded.ANY, "details", "=-======="},
	}
	// The release wrote the tag of a user's block after the block's members, and the
	// members of a custom row and the type of an unknown one twice.
	restated := []string{"Agent_Message", "Custom_Message", "Row"}
	recorded.replay(t, #load("testdata/documents.json"), types, differences, restated = restated)
}
