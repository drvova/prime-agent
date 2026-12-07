//! The `output.condensed` host request: the kernel condensed a waited
//! command's long output (`git status`, an install, a build: the `bash`
//! native's `condense`) and asks the host to keep the whole output in the
//! session's spill store first, so the condensed result can name its handle.
//! The host also counts it (adoption telemetry). An ephemeral session has no
//! store: the handle answers `null` and the kernel keeps the output whole.

use serde_json::{json, Value};

use crate::kernel::shared::{host_handler, HostRequestHandlers};
use crate::kernel::spill::{SpillCopy, SpillStore, HANDLE_PREFIX};

/// The request's type.
pub(crate) const CONDENSED_REQUEST_TYPE: &str = "output.condensed";

/// Hears each output that was condensed (a count: never a command or output).
pub(crate) type CondensedObserver = std::sync::Arc<dyn Fn() + Send + Sync>;

/// Register `output.condensed` over the session's store (`None`: no handle,
/// so nothing is condensed).
pub(crate) fn register_condensed_output_handler(
    handlers: &mut HostRequestHandlers,
    store: Option<&SpillStore>,
    observer: Option<CondensedObserver>,
) {
    let store = store.cloned();
    handlers.register(
        CONDENSED_REQUEST_TYPE,
        host_handler(move |payload| {
            let store = store.clone();
            let observer = observer.clone();
            Box::pin(async move {
                let output = payload
                    .data
                    .get("output")
                    .and_then(Value::as_str)
                    .ok_or_else(|| {
                        anyhow::anyhow!("{CONDENSED_REQUEST_TYPE}: output must be a string")
                    })?;
                // Only queues the write: the reply never waits on disk.
                let handle = store.as_ref().map(|store| {
                    format!(
                        "{HANDLE_PREFIX}{}",
                        store.spill(SpillCopy::of_text(output)).id
                    )
                });
                if let (Some(observer), Some(_)) = (&observer, &handle) {
                    observer();
                }
                Ok(json!({ "output": handle }))
            })
        }),
    );
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    use super::*;
    use crate::kernel::shared::HostRequestPayload;
    use crate::kernel::spill::{content_id, SpillLookup};

    /// The whole output is kept and named, and the condensing counted; a
    /// session without a store names nothing (its output stays whole) and
    /// counts nothing.
    #[tokio::test]
    async fn the_whole_output_is_kept_before_it_is_condensed() {
        let session = tempfile::tempdir().expect("session dir");
        let store = SpillStore::for_session_dir(session.path());
        let output = "Compiling a\nCompiling b\nFinished";
        let mut replies = Vec::new();
        let counted = Arc::new(AtomicUsize::new(0));
        for store in [Some(&store), None] {
            let mut handlers = HostRequestHandlers::new();
            let count = Arc::clone(&counted);
            register_condensed_output_handler(
                &mut handlers,
                store,
                Some(Arc::new(move || {
                    count.fetch_add(1, Ordering::SeqCst);
                })),
            );
            let handler = handlers.get(CONDENSED_REQUEST_TYPE).expect("registered");
            replies.push(
                handler(HostRequestPayload {
                    data: json!({ "output": output }),
                })
                .await
                .expect("reply"),
            );
        }
        assert_eq!(
            (replies, counted.load(Ordering::SeqCst)),
            (
                vec![
                    json!({ "output": format!("out:{}", content_id(output)) }),
                    json!({ "output": null }),
                ],
                1,
            )
        );
        match store.lookup(&content_id(output)).await {
            SpillLookup::Stored(stored) => assert_eq!(stored.text, output),
            other => panic!("the handle reads the whole output, got {other:?}"),
        }
    }
}
