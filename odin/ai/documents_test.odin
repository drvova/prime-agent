package ai

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Anthropic_Compat,
		Assistant_Block,
		Assistant_Message,
		Diagnostic,
		Stream_Event,
		Billing_Mode,
		Billing_Split,
		Cache_Control_Format,
		Cache_Retention,
		Request_Context,
		Cost_Source,
		Data_Collection,
		Number_Or_Text,
		Diagnostic_Error,
		Image_Content,
		Known_Api,
		Loop_Guard_Level,
		Max_Tokens_Field,
		Message,
		Mode_Spend,
		Model,
		Model_Cost,
		Model_Input,
		Model_Serving,
		Thinking_Level,
		Native_Compaction,
		Native_Compaction_Format,
		Completions_Compat,
		Responses_Compat,
		Open_Router_Max_Price,
		Open_Router_Routing,
		Open_Router_Sort,
		Open_Router_Threshold,
		Provider_Response,
		Service_Tier,
		Stop_Reason,
		Text_Content,
		Text_Phase,
		Text_Signature,
		Thinking_Budgets,
		Thinking_Content,
		Thinking_Format,
		Tool,
		Tool_Call,
		Tool_Result_Message,
		Transport,
		Usage,
		Usage_Cost,
		User_Content,
		User_Block,
		User_Message,
		Vercel_Gateway_Routing,
	}
	// The release wrote the tag of a user's block after the block's members.
	restated := []string {
		"Message",
		"Request_Context",
		"Tool_Result_Message",
		"User_Block",
		"User_Content",
		"User_Message",
	}
	recorded.replay(t, #load("testdata/documents.json"), types, restated = restated)
}
