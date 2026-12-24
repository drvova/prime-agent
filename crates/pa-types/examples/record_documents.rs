//! Records what this crate makes of its wire documents, for the Odin packages that take over
//! from it: `cargo run -p pa-types --example record_documents`.
//!
//! `odin/<package>/testdata/documents.json` holds, by type, documents derived from the type's
//! definition here. This fills in, for each, the text the type writes for it and one letter for
//! each change of one member (or of the whole document): `=` read and written back as it was,
//! `-` written back without the changed member, `x` refused, `~` written back as `changed` says.

use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Map, Value};

/// 2026-12-01, which is later than every moment in the documents.
const RUN_AFTER_MS: u64 = 1_796_083_200_000;

type Try = fn(&Value) -> Option<(Value, String)>;

/// What `T` writes for a document it reads.
fn try_type<T: DeserializeOwned + Serialize>(document: &Value) -> Option<(Value, String)> {
    let value: T = serde_json::from_value(document.clone()).ok()?;
    let written = serde_json::to_string(&value).ok()?;
    let read = serde_json::from_str(&written).expect("what a type writes is JSON");
    Some((read, written))
}

/// `value` with each moment of this run, which a type gives a row that has none, as `"now"`.
fn without_now(value: Value) -> Value {
    match value {
        Value::Number(number) if number.as_u64().is_some_and(|ms| ms > RUN_AFTER_MS) => {
            json!("now")
        }
        Value::Array(items) => items.into_iter().map(without_now).collect(),
        Value::Object(members) => members
            .into_iter()
            .map(|(key, value)| (key, without_now(value)))
            .collect(),
        other => other,
    }
}

/// The value of the same kind that is often left out.
fn zero_of(value: &Value) -> Value {
    match value {
        Value::Null | Value::Object(_) => json!({}),
        Value::Bool(_) => json!(false),
        Value::Number(_) => json!(0),
        Value::String(_) => json!(""),
        Value::Array(_) => json!([]),
    }
}

/// The members in which `after` differs from `before`: name and value, or the name alone when
/// it is gone.
fn difference(before: &Value, after: &Value) -> Value {
    let (Some(old), Some(new)) = (before.as_object(), after.as_object()) else {
        return json!([["", after]]);
    };
    let gone = old
        .keys()
        .filter(|&key| !new.contains_key(key))
        .map(|key| json!([key]));
    let changed = new
        .iter()
        .filter(|&(key, value)| old.get(key) != Some(value))
        .map(|(key, value)| json!([key, value]));
    gone.chain(changed).collect()
}

fn letter(try_document: Try, member: &str, changed: &Value, differences: &mut Vec<Value>) -> char {
    let Some((read, _)) = try_document(changed) else {
        return 'x';
    };
    if read == *changed {
        return '=';
    }
    let difference = difference(changed, &read);
    if !member.is_empty() && difference == json!([[member]]) {
        return '-';
    }
    differences.push(without_now(difference));
    '~'
}

/// `once` has the document as it is and no change of it: it is there for another value of an enum.
fn record(try_document: Try, document: &Value, once: bool) -> Value {
    let replacements = [
        json!(null),
        json!(true),
        json!(-1),
        json!(1.5),
        json!(4_294_967_296_u64),
        json!("x"),
        json!({}),
    ];
    let mut differences = Vec::new();
    let mut letters = Map::new();
    let mut whole = String::new();
    for replacement in &replacements {
        whole.push(letter(try_document, "", replacement, &mut differences));
    }
    letters.insert(String::new(), json!(whole));
    if let Some(object) = document.as_object() {
        let mut more = object.clone();
        more.insert("anotherMember".to_owned(), json!({"x": 1}));
        let kept = letter(
            try_document,
            "anotherMember",
            &Value::Object(more),
            &mut differences,
        );
        letters.insert("anotherMember".to_owned(), json!(kept.to_string()));
        for (member, value) in object {
            let mut without = object.clone();
            without.shift_remove(member);
            let mut answers = String::new();
            answers.push(letter(
                try_document,
                member,
                &Value::Object(without),
                &mut differences,
            ));
            for replacement in replacements.iter().chain([&zero_of(value)]) {
                let mut changed = object.clone();
                changed.insert(member.clone(), replacement.clone());
                answers.push(letter(
                    try_document,
                    member,
                    &Value::Object(changed),
                    &mut differences,
                ));
            }
            letters.insert(member.clone(), json!(answers));
        }
    }
    let mut recorded = Map::new();
    if once {
        recorded.insert("once".to_owned(), json!(true));
        letters.clear();
        differences.clear();
    }
    recorded.insert("document".to_owned(), document.clone());
    if let Some((read, mut written)) = try_document(document) {
        let timeless = without_now(read.clone());
        if timeless != read {
            written = timeless.to_string();
        }
        recorded.insert("written".to_owned(), json!(written));
    }
    recorded.insert("answers".to_owned(), Value::Object(letters));
    recorded.insert("changed".to_owned(), Value::Array(differences));
    Value::Object(recorded)
}

#[allow(clippy::too_many_lines, reason = "one line per type")]
fn type_named(name: &str) -> Try {
    match name {
        "ai.Anthropic_Compat" => try_type::<pa_types::ai::AnthropicMessagesCompat>,
        "ai.Assistant_Block" => try_type::<pa_types::ai::AssistantContentBlock>,
        "ai.Assistant_Message" => try_type::<pa_types::ai::AssistantMessage>,
        "ai.Billing_Mode" => try_type::<pa_types::billing::BillingMode>,
        "ai.Billing_Split" => try_type::<pa_types::billing::BillingSplit>,
        "ai.Cache_Control_Format" => try_type::<pa_types::ai::CacheControlFormat>,
        "ai.Cache_Retention" => try_type::<pa_types::ai::CacheRetention>,
        "ai.Completions_Compat" => try_type::<pa_types::ai::OpenAiCompletionsCompat>,
        "ai.Cost_Source" => try_type::<pa_types::billing::CostSource>,
        "ai.Data_Collection" => try_type::<pa_types::ai::DataCollection>,
        "ai.Diagnostic" => try_type::<pa_types::ai::AssistantMessageDiagnostic>,
        "ai.Diagnostic_Error" => try_type::<pa_types::ai::DiagnosticErrorInfo>,
        "ai.Image_Content" => try_type::<pa_types::ai::ImageContent>,
        "ai.Known_Api" => try_type::<pa_types::ai::KnownApi>,
        "ai.Loop_Guard_Level" => try_type::<pa_types::ai::LoopGuardLevel>,
        "ai.Max_Tokens_Field" => try_type::<pa_types::ai::MaxTokensField>,
        "ai.Message" => try_type::<pa_types::ai::Message>,
        "ai.Mode_Spend" => try_type::<pa_types::billing::ModeSpend>,
        "ai.Model" => try_type::<pa_types::ai::Model>,
        "ai.Model_Cost" => try_type::<pa_types::ai::ModelCost>,
        "ai.Model_Input" => try_type::<pa_types::ai::ModelInput>,
        "ai.Model_Serving" => try_type::<pa_types::ai::ModelServing>,
        "ai.Native_Compaction" => try_type::<pa_types::ai::NativeCompaction>,
        "ai.Native_Compaction_Format" => try_type::<pa_types::ai::NativeCompactionFormat>,
        "ai.Number_Or_Text" => try_type::<pa_types::ai::DiagnosticCode>,
        "ai.Number_Or_Text#NumOrString" => try_type::<pa_types::ai::NumOrString>,
        "ai.Open_Router_Max_Price" => try_type::<pa_types::ai::OpenRouterMaxPrice>,
        "ai.Open_Router_Routing" => try_type::<pa_types::ai::OpenRouterRouting>,
        "ai.Open_Router_Sort" => try_type::<pa_types::ai::OpenRouterSort>,
        "ai.Open_Router_Threshold" => try_type::<pa_types::ai::OpenRouterThreshold>,
        "ai.Provider_Response" => try_type::<pa_types::ai::ProviderResponse>,
        "ai.Request_Context" => try_type::<pa_types::ai::Context>,
        "ai.Responses_Compat" => try_type::<pa_types::ai::OpenAiResponsesCompat>,
        "ai.Service_Tier" => try_type::<pa_types::ai::ServiceTier>,
        "ai.Stop_Reason" => try_type::<pa_types::ai::StopReason>,
        "ai.Stream_Event" => try_type::<pa_types::ai::AssistantMessageEvent>,
        "ai.Text_Content" => try_type::<pa_types::ai::TextContent>,
        "ai.Text_Phase" => try_type::<pa_types::ai::TextSignaturePhase>,
        "ai.Text_Signature" => try_type::<pa_types::ai::TextSignatureV1>,
        "ai.Thinking_Budgets" => try_type::<pa_types::ai::ThinkingBudgets>,
        "ai.Thinking_Content" => try_type::<pa_types::ai::ThinkingContent>,
        "ai.Thinking_Format" => try_type::<pa_types::ai::ThinkingFormat>,
        "ai.Thinking_Level" => try_type::<pa_types::ai::ModelThinkingLevel>,
        "ai.Tool" => try_type::<pa_types::ai::Tool>,
        "ai.Tool_Call" => try_type::<pa_types::ai::ToolCall>,
        "ai.Tool_Result_Message" => try_type::<pa_types::ai::ToolResultMessage>,
        "ai.Transport" => try_type::<pa_types::ai::Transport>,
        "ai.Usage" => try_type::<pa_types::ai::Usage>,
        "ai.Usage_Cost" => try_type::<pa_types::ai::UsageCost>,
        "ai.User_Block" => try_type::<pa_types::ai::UserContentBlock>,
        "ai.User_Content" => try_type::<pa_types::ai::UserContent>,
        "ai.User_Message" => try_type::<pa_types::ai::UserMessage>,
        "ai.Vercel_Gateway_Routing" => try_type::<pa_types::ai::VercelGatewayRouting>,
        "control.Adjust_Reason" => try_type::<pa_types::control::AdjustReason>,
        "control.Learned" => try_type::<pa_types::control::LearnedState>,
        "control.Limit_Report" => try_type::<pa_types::control::LimitReport>,
        "control.Limit_Window" => try_type::<pa_types::control::LimitWindow>,
        "control.Observation" => try_type::<pa_types::control::Observation>,
        "control.Outcome" => try_type::<pa_types::control::Outcome>,
        "control.Priority" => try_type::<pa_types::control::Priority>,
        "control.Target" => try_type::<pa_types::control::Target>,
        "daemon.Agent_Status" => try_type::<pa_types::daemon::agent_roster::AgentRosterStatus>,
        "daemon.Client_Frame" => try_type::<pa_types::daemon::DaemonCommandWire>,
        "daemon.Closed_Reason" => try_type::<pa_types::daemon::DaemonSessionClosedReason>,
        "daemon.Closing_Reason" => try_type::<pa_types::daemon::DaemonClosingReason>,
        "daemon.Command" => try_type::<pa_types::daemon::DaemonCommand>,
        "daemon.Command_Envelope" => try_type::<pa_types::daemon::DaemonCommandEnvelope>,
        "daemon.Crash" => try_type::<pa_types::daemon::SessionCrashInfo>,
        "daemon.Cycle_Direction" => try_type::<pa_types::daemon::CycleDirection>,
        "daemon.Death" => try_type::<pa_types::daemon::DaemonDeathRecord>,
        "daemon.Death_Outcome" => try_type::<pa_types::daemon::DaemonDeathOutcome>,
        "daemon.Error_Info" => try_type::<pa_types::daemon::DaemonErrorInfo>,
        "daemon.Event_Cursor" => try_type::<pa_types::daemon::DaemonEventCursor>,
        "daemon.Event_Envelope" => try_type::<pa_types::daemon::DaemonEventEnvelope>,
        "daemon.Event_Meta" => try_type::<pa_types::daemon::DaemonEventMeta>,
        "daemon.Fault" => try_type::<pa_types::daemon::SessionFaultEvent>,
        "daemon.Fork_Position" => try_type::<pa_types::daemon::ForkPosition>,
        "daemon.Import_Phase" => try_type::<pa_types::daemon::HistoryImportPhase>,
        "daemon.Lifecycle" => try_type::<pa_types::daemon::DaemonSessionLifecycle>,
        "daemon.Outbound" => try_type::<pa_types::daemon::DaemonOutbound>,
        "daemon.Prepared_Marker" => try_type::<pa_types::daemon::update_flow::UpdatePreparedMarker>,
        "daemon.Process_Identity" => {
            try_type::<pa_types::daemon::update_flow::UpdateProcessIdentity>
        }
        "daemon.Protocol" => try_type::<pa_types::daemon::DaemonProtocolInfo>,
        "daemon.Replay" => try_type::<pa_types::daemon::DaemonReplayInfo>,
        "daemon.Response" => try_type::<pa_types::daemon::DaemonResponse>,
        "daemon.Resume_Cursor" => try_type::<pa_types::daemon::DaemonResumeCursor>,
        "daemon.Roster" => try_type::<pa_types::daemon::update_flow::UpdateRoster>,
        "daemon.Roster_Binary" => try_type::<pa_types::daemon::update_flow::UpdateRosterBinary>,
        "daemon.Roster_Entry" => try_type::<pa_types::daemon::agent_roster::AgentRosterEntry>,
        "daemon.Roster_Heartbeat" => {
            try_type::<pa_types::daemon::update_flow::UpdateRosterHeartbeat>
        }
        "daemon.Roster_In_Flight" => {
            try_type::<pa_types::daemon::update_flow::UpdateRosterInFlight>
        }
        "daemon.Roster_Queue" => try_type::<pa_types::daemon::update_flow::UpdateRosterQueue>,
        "daemon.Roster_Session" => try_type::<pa_types::daemon::update_flow::UpdateRosterSession>,
        "daemon.Roster_Session_Kind" => {
            try_type::<pa_types::daemon::update_flow::UpdateRosterSessionKind>
        }
        "daemon.Roster_Subagent" => try_type::<pa_types::daemon::update_flow::UpdateRosterSubagent>,
        "daemon.Roster_Worker" => try_type::<pa_types::daemon::update_flow::UpdateRosterWorker>,
        "daemon.Runtime_Identity" => try_type::<pa_types::daemon::DaemonRuntimeIdentity>,
        "daemon.Saved_Session" => try_type::<pa_types::daemon::DaemonSavedSessionInfo>,
        "daemon.Snapshot" => try_type::<pa_types::daemon::DaemonSessionSnapshot>,
        "daemon.Snapshot_Purpose" => try_type::<pa_types::daemon::SnapshotPurpose>,
        "daemon.Streaming_Behavior" => try_type::<pa_types::daemon::StreamingBehavior>,
        "daemon.Supervisor_Identity" => {
            try_type::<pa_types::daemon::update_flow::UpdateSupervisorIdentity>
        }
        "daemon.Transcript_Page" => try_type::<pa_types::daemon::TranscriptPage>,
        "daemon.Update_Counts" => try_type::<pa_types::daemon::update_flow::UpdateStatusCounts>,
        "daemon.Update_Failure" => try_type::<pa_types::daemon::update_flow::UpdateStatusFailure>,
        "daemon.Update_Intent" => try_type::<pa_types::daemon::update_flow::UpdateIntent>,
        "daemon.Update_Resume" => try_type::<pa_types::daemon::update_flow::DaemonUpdateResume>,
        "daemon.Update_State" => try_type::<pa_types::daemon::update_flow::UpdateState>,
        "daemon.Update_Status" => try_type::<pa_types::daemon::update_flow::UpdateStatus>,
        "events.Agent_Accepted" => try_type::<pa_types::event_log::agent::AgentAccepted>,
        "events.Agent_Done" => try_type::<pa_types::event_log::agent::AgentDone>,
        "events.Agent_Input" => try_type::<pa_types::event_log::agent::AgentInput>,
        "events.Agent_Target" => try_type::<pa_types::event_log::subscription::AgentTarget>,
        "events.Bus_Request" => try_type::<pa_types::events::EventBusRequest>,
        "events.Cause" => try_type::<pa_types::event_log::Cause>,
        "events.Delivery_Mode" => try_type::<pa_types::events::EventDeliveryMode>,
        "events.Delivery_Mode#UpdateHeartbeatDeliveryMode" => {
            try_type::<pa_types::daemon::update_flow::UpdateHeartbeatDeliveryMode>
        }
        "events.Event" => try_type::<pa_types::event_log::Event>,
        "events.Event_Id" => try_type::<pa_types::event_log::EventId>,
        "events.New_Event" => try_type::<pa_types::event_log::NewEvent>,
        "events.Predicate" => try_type::<pa_types::event_log::subscription::Predicate>,
        "events.Priority" => try_type::<pa_types::event_log::subscription::Priority>,
        "events.Route" => try_type::<pa_types::event_log::subscription::Route>,
        "events.Scope" => try_type::<pa_types::event_log::subscription::Scope>,
        "events.Source_Record" => try_type::<pa_types::events::EventSourceRecord>,
        "events.Subscription" => try_type::<pa_types::event_log::subscription::Subscription>,
        "events.Subscription_Record" => try_type::<pa_types::events::EventSubscriptionRecord>,
        "events.Task" => try_type::<pa_types::event_log::subscription::Task>,
        "events.Task_Failure" => try_type::<pa_types::event_log::agent::TaskFailure>,
        "events.Task_State" => try_type::<pa_types::event_log::subscription::TaskState>,
        "events.Timer_Spec" => try_type::<pa_types::events::TimerSpec>,
        "events.Topic" => try_type::<pa_types::event_log::topic::Topic>,
        "events.Topic_Filter" => try_type::<pa_types::event_log::topic::TopicFilter>,
        "events.Trust" => try_type::<pa_types::event_log::Trust>,
        "events.Watch_Spec" => try_type::<pa_types::events::WatchSpec>,
        "events.Webhook_Record" => try_type::<pa_types::events::WebhookRecord>,
        "events.Webhook_Spec" => try_type::<pa_types::events::WebhookSpec>,
        "events.Worker" => try_type::<pa_types::events::EventWorker>,
        "events.Worker_Reach" => try_type::<pa_types::events::EventWorkerReach>,
        "session.Agent_Context" => try_type::<pa_types::context_breakdown::AgentContextRow>,
        "session.Agent_Message" => try_type::<pa_types::session::AgentMessage>,
        "session.Bash_Execution_Message" => try_type::<pa_types::session::BashExecutionMessage>,
        "session.Branch_Summary_Message" => try_type::<pa_types::session::BranchSummaryMessage>,
        "session.Cache_Totals" => try_type::<pa_types::context_breakdown::CacheTotals>,
        "session.Category_Usage" => try_type::<pa_types::context_breakdown::CategoryUsage>,
        "session.Child_Usage_Origin" => try_type::<pa_types::session::ChildUsageOrigin>,
        "session.Choice" => try_type::<pa_types::question::Choice>,
        "session.Choice_Note" => try_type::<pa_types::question::ChoiceNote>,
        "session.Compaction_History" => try_type::<pa_types::context_breakdown::CompactionHistory>,
        "session.Compaction_Summary_Message" => {
            try_type::<pa_types::session::CompactionSummaryMessage>
        }
        "session.Composer_Outcome" => try_type::<pa_types::better::ComposerOutcome>,
        "session.Context_Breakdown" => try_type::<pa_types::context_breakdown::ContextBreakdown>,
        "session.Context_Categories" => try_type::<pa_types::context_breakdown::ContextCategories>,
        "session.Context_Usage" => try_type::<pa_types::usage::ContextUsage>,
        "session.Credential_Pin" => try_type::<pa_types::session::CredentialPin>,
        "session.Custom_Message" => try_type::<pa_types::session::CustomMessage>,
        "session.Daily_Spend" => try_type::<pa_types::provider_usage::DailySpend>,
        "session.Form_Values" => try_type::<pa_types::question::FormValues>,
        "session.Git_Context" => try_type::<pa_types::session::GitContext>,
        "session.Goal" => try_type::<pa_types::goal::GoalState>,
        "session.Goal_Status" => try_type::<pa_types::goal::GoalStatus>,
        "session.Goal_Verifier" => try_type::<pa_types::goal::GoalVerifier>,
        "session.Header" => try_type::<pa_types::session::SessionHeader>,
        "session.Last_Compaction" => try_type::<pa_types::context_breakdown::LastCompaction>,
        "session.Model_Spend" => try_type::<pa_types::provider_usage::ModelSpend>,
        "session.Note_Image" => try_type::<pa_types::question::NoteImage>,
        "session.Notification" => try_type::<pa_types::notification::KernelNotification>,
        "session.Observed_Rate_Limit" => try_type::<pa_types::provider_usage::ObservedRateLimit>,
        "session.Provider_Pacing" => try_type::<pa_types::provider_usage::ProviderPacing>,
        "session.Provider_Quota" => try_type::<pa_types::provider_usage::ProviderQuota>,
        "session.Question" => try_type::<pa_types::question::Question>,
        "session.Question_Item" => try_type::<pa_types::question::QuestionItem>,
        "session.Question_Kind" => try_type::<pa_types::question::QuestionKind>,
        "session.Question_Reply" => try_type::<pa_types::question::QuestionReply>,
        "session.Question_Status" => try_type::<pa_types::question::QuestionStatus>,
        "session.Quota_Report" => try_type::<pa_types::provider_usage::QuotaReport>,
        "session.Quota_State" => try_type::<pa_types::provider_usage::QuotaState>,
        "session.Quota_Window" => try_type::<pa_types::provider_usage::QuotaWindow>,
        "session.Request_Cache" => try_type::<pa_types::context_breakdown::RequestCache>,
        "session.Row" => try_type::<pa_types::session::FileEntry>,
        "session.Row_Base" => try_type::<pa_types::session::EntryBase>,
        "session.Session_Cost" => try_type::<pa_types::context_breakdown::SessionCost>,
        "session.Side_Run_Kind" => try_type::<pa_types::better::SideRunKind>,
        "session.Spend" => try_type::<pa_types::provider_usage::SpendTotals>,
        "session.Spend_History" => try_type::<pa_types::provider_usage::SpendHistory>,
        "session.Thinning_Savings" => try_type::<pa_types::context_breakdown::ThinningSavings>,
        "session.Todo_Item" => try_type::<pa_types::todo::TodoItem>,
        "session.Todo_List" => try_type::<pa_types::todo::TodoList>,
        "session.Todo_Status" => try_type::<pa_types::todo::TodoStatus>,
        "session.Traffic_Entry" => try_type::<pa_types::agent_traffic::AgentTrafficEntry>,
        "session.Usage_Section" => try_type::<pa_types::provider_usage::UsageSection>,
        "wire2.Client_Frame" => try_type::<pa_types::wire2::ClientFrame>,
        "wire2.Outcome" => try_type::<pa_types::wire2::Outcome>,
        "wire2.Server_Frame" => try_type::<pa_types::wire2::ServerFrame>,
        "wire2.Session_Create" => try_type::<pa_types::wire2::SessionCreate>,
        "wire2.Session_Parent" => try_type::<pa_types::wire2::SessionParent>,
        "wire2.Since" => try_type::<pa_types::wire2::Since>,
        _ => panic!("no type {name}"),
    }
}

fn main() {
    let packages = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../odin");
    for package in ["ai", "control", "daemon", "events", "session", "wire2"] {
        let path = packages.join(package).join("testdata/documents.json");
        let text = std::fs::read_to_string(&path).expect("the package's documents");
        let types: Map<String, Value> = serde_json::from_str(&text).expect("documents by type");
        let mut lines = Vec::new();
        for (name, cases) in &types {
            let try_document = type_named(&format!("{package}.{name}"));
            let cases: Vec<String> = cases
                .as_array()
                .expect("a type's cases")
                .iter()
                .map(|case| {
                    format!(
                        "  {}",
                        record(try_document, &case["document"], case.get("once").is_some())
                    )
                })
                .collect();
            lines.push(format!("{}: [\n{}\n]", json!(name), cases.join(",\n")));
        }
        std::fs::write(&path, format!("{{\n{}\n}}\n", lines.join(",\n")))
            .expect("the recording is written");
    }
}
