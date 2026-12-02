//! The lines of each file this kernel has seen in the file's current state:
//! the ranges its `fs-read`s returned and the text its own `fs-edit`s and
//! `fs-write`s put there, kept against the file's length and modification time
//! as they were then. A file whose stamp moved since was changed by something
//! else, and nothing of it counts as seen.
//!
//! An `'old`/`'new` edit of lines outside those ranges still applies; its
//! result gains one line saying so ([`SeenLines::edited`]), so the model reads
//! them before going on. Anchored edits are not warned: their anchors already
//! prove the model read the lines, and a stale one is rejected.
//!
//! The store is bounded: [`MAX_FILES`] files (the least recently touched goes
//! first) and [`MAX_RANGES`] disjoint ranges a file (the earliest go first),
//! each loss only making a later warning more likely.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::SystemTime;

/// Files remembered at most.
const MAX_FILES: usize = 256;
/// Disjoint seen ranges remembered per file at most.
const MAX_RANGES: usize = 64;

/// A file's state on disk as seen: its length and modification time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Stamp {
    len: u64,
    modified: Option<SystemTime>,
}

impl Stamp {
    /// The stamp of `path` now; `None` when it cannot be read.
    pub(super) fn of(path: &Path) -> Option<Self> {
        let metadata = std::fs::metadata(path).ok()?;
        Some(Self {
            len: metadata.len(),
            modified: metadata.modified().ok(),
        })
    }
}

#[derive(Debug)]
struct Seen {
    stamp: Stamp,
    /// Sorted, disjoint, 1-based inclusive line ranges.
    ranges: Vec<(usize, usize)>,
    /// When it was last touched, for eviction.
    tick: u64,
}

impl Seen {
    fn add(&mut self, first: usize, last: usize) {
        if last < first {
            return;
        }
        let (mut first, mut last) = (first, last);
        let mut kept = Vec::with_capacity(self.ranges.len() + 1);
        for &(start, end) in &self.ranges {
            // Overlapping or adjacent ranges merge.
            if end + 1 < first || last + 1 < start {
                kept.push((start, end));
            } else {
                first = first.min(start);
                last = last.max(end);
            }
        }
        let at = kept.partition_point(|&(start, _)| start < first);
        kept.insert(at, (first, last));
        if kept.len() > MAX_RANGES {
            kept.remove(0);
        }
        self.ranges = kept;
    }

    fn covers(&self, first: usize, last: usize) -> bool {
        self.ranges
            .iter()
            .any(|&(start, end)| start <= first && last <= end)
    }
}

/// Why an edit's lines did not count as seen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Unread {
    /// The session never read the file (or forgot it).
    File,
    /// The file changed on disk since the session last read any of it.
    ChangedOnDisk,
    /// The file is as read, but the edited lines were not among those read.
    Lines,
}

impl Unread {
    /// The one line an edit's result gains.
    pub(super) fn warning(self, shown: &str, first: usize, last: usize) -> String {
        let (lines, them) = if first == last {
            (format!("line {first}"), "it")
        } else {
            (format!("lines {first}-{last}"), "them")
        };
        match self {
            Unread::File | Unread::Lines => format!(
                "note: edited {lines} of {shown}, which this session has not read in its current state: read {them} to check the edit"
            ),
            Unread::ChangedOnDisk => format!(
                "note: {shown} changed on disk since this session last read it; edited {lines}, which may not be what was read: read {them} to check the edit"
            ),
        }
    }
}

/// One kernel's seen lines.
#[derive(Debug, Default)]
pub(super) struct SeenLines {
    files: Mutex<(HashMap<PathBuf, Seen>, u64)>,
}

impl SeenLines {
    /// Run `apply` on the files with the next tick, room made for `path`.
    fn with<T>(&self, path: &Path, apply: impl FnOnce(&mut HashMap<PathBuf, Seen>, u64) -> T) -> T {
        let mut guard = self.files.lock().unwrap_or_else(PoisonError::into_inner);
        let (files, tick) = &mut *guard;
        *tick += 1;
        let now = *tick;
        if files.len() >= MAX_FILES && !files.contains_key(path) {
            if let Some(oldest) = files
                .iter()
                .min_by_key(|(_, seen)| seen.tick)
                .map(|(path, _)| path.clone())
            {
                files.remove(&oldest);
            }
        }
        apply(files, now)
    }

    /// `fs-read` showed lines `first..=last` of `path`, which is now `stamp`.
    pub(super) fn read(&self, path: &Path, stamp: Stamp, first: usize, last: usize) {
        self.with(path, |files, tick| {
            let seen = files.entry(path.to_path_buf()).or_insert(Seen {
                stamp,
                ranges: Vec::new(),
                tick,
            });
            if seen.stamp != stamp {
                seen.ranges.clear();
                seen.stamp = stamp;
            }
            seen.tick = tick;
            seen.add(first, last);
        });
    }

    /// This kernel changed `path` from `before` (its stamp just before) to
    /// `after` by `change`: what it wrote counts as seen, and the seen lines
    /// after the change move with it. Returns why lines `first..=checked_last`
    /// did not count as seen before the change, if they did not.
    pub(super) fn edited(
        &self,
        path: &Path,
        before: Option<Stamp>,
        after: Stamp,
        change: Change,
    ) -> Option<Unread> {
        let Change {
            first,
            removed,
            added,
            checked_last,
        } = change;
        self.with(path, |files, tick| {
            let unread = match files.get(path) {
                None => Some(Unread::File),
                Some(seen) if Some(seen.stamp) != before => Some(Unread::ChangedOnDisk),
                Some(seen) if seen.covers(first, checked_last.max(first)) => None,
                Some(_) => Some(Unread::Lines),
            };
            let ranges = match (files.remove(path), unread) {
                (Some(seen), None | Some(Unread::Lines)) => seen
                    .ranges
                    .into_iter()
                    .flat_map(|(start, end)| {
                        let below = (start < first).then(|| (start, end.min(first - 1)));
                        let past = first + removed;
                        // `past >= removed`, so neither side underflows.
                        let moved = (end >= past)
                            .then(|| (start.max(past) - removed + added, end - removed + added));
                        below.into_iter().chain(moved)
                    })
                    .collect(),
                (Some(_), Some(Unread::File | Unread::ChangedOnDisk)) | (None, _) => Vec::new(),
            };
            let mut seen = Seen {
                stamp: after,
                ranges,
                tick,
            };
            if added > 0 {
                seen.add(first, first + added - 1);
            }
            files.insert(path.to_path_buf(), seen);
            unread
        })
    }

    /// This kernel wrote all of `path` (`lines` lines), which is now `stamp`.
    pub(super) fn written(&self, path: &Path, stamp: Stamp, lines: usize) {
        self.with(path, |files, tick| {
            let mut seen = Seen {
                stamp,
                ranges: Vec::new(),
                tick,
            };
            seen.add(1, lines);
            files.insert(path.to_path_buf(), seen);
        });
    }
}

/// One change a kernel's edit made to a file, by line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Change {
    /// The first changed line (1-based).
    pub(super) first: usize,
    /// Lines from `first` the change replaced.
    pub(super) removed: usize,
    /// Lines from `first` it put in their place.
    pub(super) added: usize,
    /// The last line (of the file before) whose having been read is checked.
    pub(super) checked_last: usize,
}
