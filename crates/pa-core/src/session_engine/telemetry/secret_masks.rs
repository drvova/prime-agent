//! `agent secret masking` (v2): the cell results that had secret-like values masked before the
//! model read them, and the values masked by kind (counts only: never a value, a name, or
//! output). The `cells` capability's rule file names the event; session end emits it through the
//! generic capability counter.

use super::SessionCounters;
use crate::tools::kernel_cell::MaskCounts;

impl SessionCounters {
    /// One cell result that had values masked.
    pub(crate) fn note_secret_masks(&self, counts: &MaskCounts) {
        self.note_capability("secret_masked_result_count", 1);
        for (kind, count) in counts.by_kind() {
            self.note_capability(kind.telemetry_property(), count);
        }
    }
}
