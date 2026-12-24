//! A full-duplex (`connect-bidi`) call kept open between turns. A turn that ends in tool calls
//! leaves its call open, keyed by the session; the next turn of that session, when its new
//! messages are exactly the assistant turn the call produced and then tool results, sends each
//! result as a later message on the same call and reads on. Anything else (another model, an
//! edited conversation, no session) closes the kept call and opens a new one.

use std::sync::{Mutex, PoisonError};

use futures::channel::mpsc::UnboundedSender;

use super::frame::FrameDecoder;
use crate::types::Message;
use crate::utils_inner::http::HttpResponse;

/// What a kept call belongs to: one session's turns on one model at one endpoint.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CallKey {
    pub session_id: String,
    pub provider: String,
    pub model_id: String,
    pub url: String,
}

/// A call left open after a turn ended in tool calls.
pub(crate) struct OpenCall {
    pub key: CallKey,
    /// The request body's sender: each later message is one frame on it.
    pub sender: UnboundedSender<Result<Vec<u8>, std::io::Error>>,
    pub response: HttpResponse,
    pub decoder: FrameDecoder,
    /// How many of the conversation's messages the call has carried.
    pub sent: usize,
}

static OPEN: Mutex<Vec<OpenCall>> = Mutex::new(Vec::new());

/// Take the call kept for `key`, if any (it is closed when the caller drops it).
pub(crate) fn take(key: &CallKey) -> Option<OpenCall> {
    let mut open = OPEN.lock().unwrap_or_else(PoisonError::into_inner);
    let index = open.iter().position(|call| call.key == *key)?;
    Some(open.swap_remove(index))
}

/// Keep a call open for its session's next turn, replacing any other kept for the same key.
pub(crate) fn keep(call: OpenCall) {
    let mut open = OPEN.lock().unwrap_or_else(PoisonError::into_inner);
    open.retain(|kept| kept.key != call.key);
    open.push(call);
}

/// The messages a kept call that carried `sent` of `messages` sends next: the tool results after
/// the assistant turn it produced. `None` when the conversation did not just continue that way.
pub(crate) fn follow_ups(messages: &[Message], sent: usize) -> Option<&[Message]> {
    let (Message::Assistant(_), results) = messages.get(sent..)?.split_first()? else {
        return None;
    };
    (!results.is_empty()
        && results
            .iter()
            .all(|message| matches!(message, Message::ToolResult(_))))
    .then_some(results)
}
