package events

import "core:testing"

import "pa:wire/recorded"

@(test)
documents_are_read_and_written_as_recorded :: proc(t: ^testing.T) {
	types := []typeid {
		Agent_Accepted,
		Agent_Done,
		Agent_Input,
		Agent_Target,
		Cause,
		Event,
		Bus_Request,
		Delivery_Mode,
		Event_Id,
		Source_Record,
		Subscription_Record,
		Worker,
		Worker_Reach,
		New_Event,
		Predicate,
		Priority,
		Route,
		Scope,
		Subscription,
		Task,
		Task_Failure,
		Task_State,
		Timer_Spec,
		Topic,
		Topic_Filter,
		Trust,
		Watch_Spec,
		Webhook_Record,
		Webhook_Spec,
	}
	recorded.replay(t, #load("testdata/documents.json"), types)
}
