//! The `fs.read`, `fs.edit`, and `fs.write` host requests the kernel's file
//! functions send. Each runs on a blocking thread: reading, hashing, and the atomic
//! replace touch the disk, and the async runtime never waits on them.
//!
//! Payloads carry the absolute `path` and the REPL's `cwd` (the client
//! resolves both). A stale-anchor rejection is a normal reply
//! (`applied: false`); every other failure is an error, and none writes.
//! A reply that changed a text file also carries [`REWRITE_KEY`]: the file's
//! text before and after, LF-terminated, for the cell's card.

use std::sync::Arc;

use anyhow::{anyhow, Context};
use serde_json::{json, Value};

use super::seen::SeenFiles;
use super::write::{parse_write, write};
use super::{
    edit, outline_read, parse_edit, parse_read, read, EditFact, FsEditOperation, ReadView, Rewrite,
    REWRITE_KEY,
};
use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// Observes each finished call (adoption telemetry); never sees a path or
/// file content.
pub(crate) type EditObserver = Arc<dyn Fn(EditFact) + Send + Sync>;

/// One session's `fs.read`/`fs.edit`/`fs.write` handler wiring.
pub(crate) struct FsEditHost {
    pub(crate) observer: Option<EditObserver>,
    /// The session's seen files: whole-file re-reads shrink to "unchanged" or a diff. `None`
    /// shows every read whole.
    pub(crate) seen: Option<Arc<SeenFiles>>,
    /// Pages a read file's likely next reads out to the spill store and names their handles
    /// in the read's reply (persistent sessions). `None` names none.
    pub(crate) prefetch: Option<crate::prefetch::Prefetcher>,
}

impl FsEditHost {
    /// Register the `fs.read`, `fs.edit`, and `fs.write` handlers.
    pub(crate) fn register(self, handlers: &mut HostRequestHandlers) {
        let host = Arc::new(self);
        let handler = |operation: FsEditOperation| {
            let host = Arc::clone(&host);
            host_handler(move |payload| {
                let host = Arc::clone(&host);
                async move { host.handle(operation, payload.data).await }
            })
        };
        handlers.register("fs.read", handler(FsEditOperation::Read));
        handlers.register("fs.edit", handler(FsEditOperation::Edit));
        handlers.register("fs.write", handler(FsEditOperation::Write));
    }

    #[tracing::instrument(skip_all, fields(operation = ?operation))]
    async fn handle(&self, operation: FsEditOperation, data: Value) -> anyhow::Result<Value> {
        // An outline shows no lines: nothing of it is seen, and it names no neighbours.
        let path = data
            .get("path")
            .and_then(Value::as_str)
            .filter(|_| data.get("outline") != Some(&Value::Bool(true)))
            .map(std::path::PathBuf::from);
        let mut outcome = tokio::task::spawn_blocking(move || run(operation, &data))
            .await
            .context("fs edit thread")?;
        // The change, for the kernel's file tools to show on the cell's card
        // (they take it off the reply before the cell sees it).
        if let Ok((reply, _, Some(Rewrite { before, after }))) = outcome.as_mut() {
            let text = |lines: &[String]| {
                let mut text = lines.join("\n");
                if !lines.is_empty() {
                    text.push('\n');
                }
                text
            };
            reply[REWRITE_KEY] = json!({ "before": text(before), "after": text(after) });
        }
        if let (Some(seen), Some(path), Ok((reply, _, rewrite))) =
            (&self.seen, path.as_ref(), outcome.as_mut())
        {
            match (operation, rewrite.take()) {
                (FsEditOperation::Read, _) => seen.shape_read(path, reply).await,
                (
                    FsEditOperation::Edit | FsEditOperation::Write,
                    Some(Rewrite { before, after }),
                ) => {
                    seen.note_edit(path, &before, after).await;
                }
                (FsEditOperation::Edit | FsEditOperation::Write, None) => {}
            }
        }
        // A read names its neighbours' handles after whatever it shows of the file itself
        // (bounded wait; none of their text enters the context).
        if let (Some(prefetch), FsEditOperation::Read, Some(path), Ok((reply, _, _))) =
            (&self.prefetch, operation, path, outcome.as_mut())
        {
            if let Some((related, line)) = prefetch.prefetch(path).await {
                let text = reply
                    .get("text")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                reply["text"] = Value::from(format!("{text}\n{line}"));
                reply["related"] = related;
            }
        }
        let fact = match &outcome {
            Ok((_, fact, _)) => *fact,
            Err(_) => EditFact::Failed { operation },
        };
        if let Some(observer) = &self.observer {
            observer(fact);
        }
        let label = match operation {
            FsEditOperation::Read => "fs.read",
            FsEditOperation::Edit => "fs.edit",
            FsEditOperation::Write => "fs.write",
        };
        outcome
            .map(|(reply, _, _)| reply)
            .map_err(|error| anyhow!("{label}: {error:#}"))
    }
}

/// Parse and run one call: the reply, its telemetry fact, and an applied edit's rewrite.
fn run(
    operation: FsEditOperation,
    data: &Value,
) -> anyhow::Result<(Value, EditFact, Option<Rewrite>)> {
    match operation {
        FsEditOperation::Read => {
            let request = parse_read(data)?;
            match request.view {
                ReadView::Lines => {
                    let (reply, lines) = read(&request)?;
                    Ok((reply, EditFact::Read { lines }, None))
                }
                ReadView::Outline => {
                    let (reply, definitions) = outline_read(&request)?;
                    Ok((reply, EditFact::Outlined { definitions }, None))
                }
            }
        }
        FsEditOperation::Edit => edit(&parse_edit(data)?),
        FsEditOperation::Write => write(&parse_write(data)?),
    }
}
