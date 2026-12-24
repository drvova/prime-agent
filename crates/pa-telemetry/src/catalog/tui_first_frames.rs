//! The interactive client's standalone event for the frames a launch paints before its attach.
//! Standalone because `tui exit` sits at the backend's 128-key cap.

use super::{boolean, count, required, EventRule};

/// A launch's attach landed (v2): `frames` counts the frames painted before it (the first frame
/// no longer waits on the daemon), `prepainted` whether the first one drew the last attach's tray
/// values. Counts only: never a model, a level or a context reading.
pub(super) const TUI_FIRST_FRAMES: EventRule = EventRule {
    name: "tui first frames",
    since: 2,
    properties: &[
        ("frames", required(count())),
        ("prepainted", required(boolean())),
    ],
};
