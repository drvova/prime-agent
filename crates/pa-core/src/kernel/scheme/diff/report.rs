//! The harness's aggregate: how many cells matched, and which builtins the
//! others call.

use std::collections::BTreeMap;
use std::fmt::Write as _;

use serde::Serialize;

use super::{CellDiff, Outcome};

/// What a harness run found, cell by cell and in aggregate. Its JSON form
/// (`serde`) carries every cell with its code and both engines' results;
/// [`Report::summary`] is the human digest.
#[derive(Debug, Clone, Serialize)]
pub struct Report {
    pub(crate) cells: usize,
    pub(crate) matched: usize,
    /// Accepted divergences that gave their pinned Chez result.
    pub(crate) accepted: usize,
    pub(crate) differed: usize,
    pub(crate) unsupported: usize,
    /// `(matched + accepted) / cells`; 0 for no cells.
    pub(crate) match_rate: f64,
    /// The builtins the cells that did not match call, by how many of those
    /// cells call each, most first.
    pub(crate) top_differing: Vec<BuiltinCount>,
    /// Every builtin called, by how many cells call it, most first.
    pub(crate) usage: Vec<BuiltinCount>,
    pub(crate) per_cell: Vec<CellDiff>,
}

/// A builtin and how many cells call it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct BuiltinCount {
    pub(crate) builtin: String,
    pub(crate) cells: usize,
}

impl Report {
    pub(super) fn of(per_cell: Vec<CellDiff>) -> Self {
        let mut usage: BTreeMap<&str, usize> = BTreeMap::new();
        let mut differing: BTreeMap<&str, usize> = BTreeMap::new();
        let (mut matched, mut accepted, mut differed, mut unsupported) = (0, 0, 0, 0);
        for cell in &per_cell {
            let same = match &cell.outcome {
                Outcome::Match => {
                    matched += 1;
                    true
                }
                Outcome::Accepted => {
                    accepted += 1;
                    true
                }
                Outcome::Differ(_) => {
                    differed += 1;
                    false
                }
                Outcome::ChezUnsupported(_) => {
                    unsupported += 1;
                    false
                }
            };
            for builtin in &cell.builtins {
                *usage.entry(builtin).or_default() += 1;
                if !same {
                    *differing.entry(builtin).or_default() += 1;
                }
            }
        }
        let ranked = |counts: BTreeMap<&str, usize>| {
            let mut ranked: Vec<BuiltinCount> = counts
                .into_iter()
                .map(|(builtin, cells)| BuiltinCount {
                    builtin: builtin.to_string(),
                    cells,
                })
                .collect();
            // Stable: ties keep the map's alphabetical order.
            ranked.sort_by_key(|count| std::cmp::Reverse(count.cells));
            ranked
        };
        let cells = per_cell.len();
        Self {
            cells,
            matched,
            accepted,
            differed,
            unsupported,
            match_rate: if cells == 0 {
                0.0
            } else {
                (matched + accepted) as f64 / cells as f64
            },
            top_differing: ranked(differing),
            usage: ranked(usage),
            per_cell,
        }
    }

    /// The share of cells whose result, output and error matched (an
    /// accepted divergence's, its pinned Chez result).
    #[must_use]
    pub fn match_rate(&self) -> f64 {
        self.match_rate
    }

    /// The human digest: the counts, then the `limit` builtins most called
    /// by cells that did not match, and the `limit` most called overall.
    #[must_use]
    pub fn summary(&self, limit: usize) -> String {
        let mut text = format!(
            "cells: {} matched: {} accepted: {} ({:.1}%) differed: {} chez-unsupported: {}\n",
            self.cells,
            self.matched,
            self.accepted,
            self.match_rate * 100.0,
            self.differed,
            self.unsupported,
        );
        for (title, counts) in [
            ("builtins in cells that differ", &self.top_differing),
            ("builtin usage", &self.usage),
        ] {
            let _ = writeln!(text, "{title}:");
            for count in counts.iter().take(limit) {
                let _ = writeln!(text, "  {:>6}  {}", count.cells, count.builtin);
            }
        }
        text
    }
}
