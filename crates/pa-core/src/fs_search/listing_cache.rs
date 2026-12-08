//! The daemon's directory-listing cache for `fs.find`, `fs.glob` and
//! `fs.grep`: one walk of a root (with a scope's ignore rules) is kept and
//! reused while nothing under it changed, so a repeated search skips the
//! directory reads and the ignore matching and only stats.
//!
//! A cached listing holds every entry the walk saw (its path, kind and depth)
//! and the change stamp (mtime and inode, or mtime and size off Unix) of each
//! directory it entered and of each ignore file that shaped it: the
//! `.gitignore` and `.ignore` of every entered directory and of the root's
//! ancestors, and a repository's `.git/info/exclude`. A directory's stamp
//! changes when an entry is created, removed or renamed in it, and an ignore
//! file's when it is edited. A lookup re-stats every stamp and walks again on
//! any difference. Not watched: a global git excludes file (`core.excludesFile`).
//!
//! Each directory is stamped as the walk visits it, before its entries are
//! read, so a change made while the walk runs still shows as a difference.
//! A file system keeps mtimes coarser than the time a change takes, so a
//! stamp whose mtime falls within [`RACY_NANOS`] of the walk's start proves
//! nothing (as git treats a racily clean index entry): such a listing is
//! walked again until what it stamped has settled.
//! The cache is process-wide (every session of the daemon shares it) and
//! bounded: a root with more than [`MAX_ROOT_ENTRIES`] entries is not cached
//! (and is remembered as too large), and past [`MAX_CACHED_ENTRIES`] entries
//! in all the least recently used roots are dropped.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::time::UNIX_EPOCH;

use ignore::WalkState;

use super::{entry_kind, walker, EntryKind, Scope, WalkFilter};

/// Entries one cached root may hold.
const MAX_ROOT_ENTRIES: usize = 100_000;
/// Entries the whole cache holds before it drops its least recently used roots.
const MAX_CACHED_ENTRIES: usize = 300_000;
/// How close to a walk's start an mtime may be before its stamp proves nothing.
const RACY_NANOS: u128 = 2_000_000_000;
/// The ignore files a directory's stamps cover.
const IGNORE_FILES: [&str; 3] = [".gitignore", ".ignore", ".git/info/exclude"];

/// How a search found its entries (the telemetry bucket).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ListingUse {
    /// A cached listing whose stamps all held.
    Hit,
    /// A fresh walk, now cached.
    Miss,
    /// A walk of its own: filters the cache cannot apply, a root that is not
    /// a directory, or one too large to cache.
    Walked,
}

/// One entry of a cached walk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CachedEntry {
    pub(crate) path: PathBuf,
    pub(crate) kind: EntryKind,
    /// Levels below the root (its children are 1).
    pub(crate) depth: usize,
}

/// A path's change stamp; `None` when it does not exist.
type Stamp = Option<(u128, u64)>;

/// The paths a cached walk depends on, each with its stamp.
type Stamps = Vec<(PathBuf, Stamp)>;

fn stamp(path: &Path) -> Stamp {
    let metadata = std::fs::symlink_metadata(path).ok()?;
    let mtime = metadata
        .modified()
        .ok()
        .and_then(|modified| modified.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |since| since.as_nanos());
    #[cfg(unix)]
    let identity = std::os::unix::fs::MetadataExt::ino(&metadata);
    #[cfg(not(unix))]
    let identity = metadata.len();
    Some((mtime, identity))
}

/// One cached root.
struct Cached {
    entries: Arc<Vec<CachedEntry>>,
    stamps: Arc<Stamps>,
    /// When the walk started, in nanoseconds since the epoch.
    walked_at: u128,
    used: u64,
}

fn now_nanos() -> u128 {
    std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos())
}

#[derive(Default)]
struct Cache {
    roots: HashMap<(PathBuf, bool, bool), Cached>,
    /// Roots whose walk outgrew [`MAX_ROOT_ENTRIES`].
    too_large: HashSet<(PathBuf, bool, bool)>,
    clock: u64,
}

static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Mutex::default);

fn lock() -> MutexGuard<'static, Cache> {
    CACHE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Every entry under `root` that `scope` lets a walk see, from the cache when
/// nothing under it changed, and whether it was; `None` for a root this cache
/// does not hold (not a directory, or too large): the caller walks itself.
pub(crate) fn listing(root: &Path, scope: Scope) -> Option<(Arc<Vec<CachedEntry>>, ListingUse)> {
    if !root.is_dir() {
        return None;
    }
    let key = (root.to_path_buf(), scope.hidden, scope.gitignore);
    let held = {
        let mut cache = lock();
        if cache.too_large.contains(&key) {
            return None;
        }
        cache.clock += 1;
        let clock = cache.clock;
        cache.roots.get_mut(&key).map(|cached| {
            cached.used = clock;
            (
                Arc::clone(&cached.entries),
                Arc::clone(&cached.stamps),
                cached.walked_at,
            )
        })
    };
    // The stamps are checked off the lock: a slow disk never holds up
    // another session's lookup.
    if let Some((entries, stamps, walked_at)) = held {
        let settled = |held: &Stamp| {
            held.is_none_or(|(mtime, _)| mtime.saturating_add(RACY_NANOS) < walked_at)
        };
        if stamps
            .iter()
            .all(|(path, held)| settled(held) && stamp(path) == *held)
        {
            return Some((entries, ListingUse::Hit));
        }
    }
    let walked_at = now_nanos();
    let Some((entries, stamps)) = walk(root, scope) else {
        let mut cache = lock();
        cache.roots.remove(&key);
        cache.too_large.insert(key);
        return None;
    };
    let entries = Arc::new(entries);
    let mut cache = lock();
    cache.clock += 1;
    let used = cache.clock;
    cache.roots.insert(
        key,
        Cached {
            entries: Arc::clone(&entries),
            stamps: Arc::new(stamps),
            walked_at,
            used,
        },
    );
    while cache
        .roots
        .values()
        .map(|cached| cached.entries.len())
        .sum::<usize>()
        > MAX_CACHED_ENTRIES
    {
        let Some(oldest) = cache
            .roots
            .iter()
            .min_by_key(|(_, cached)| cached.used)
            .map(|(key, _)| key.clone())
        else {
            break;
        };
        cache.roots.remove(&oldest);
    }
    Some((entries, ListingUse::Miss))
}

/// One full walk of `root`: its entries and the stamps that keep them valid,
/// or `None` past [`MAX_ROOT_ENTRIES`].
fn walk(root: &Path, scope: Scope) -> Option<(Vec<CachedEntry>, Stamps)> {
    let builder = walker(
        root,
        &WalkFilter {
            scope,
            globs: &[],
            types: &[],
            max_depth: None,
        },
    )
    .ok()?;
    let found: Mutex<(Vec<CachedEntry>, Stamps)> = Mutex::default();
    let overflow = AtomicBool::new(false);
    builder.build_parallel().run(|| {
        let found = &found;
        let overflow = &overflow;
        Box::new(move |entry| {
            let Ok(entry) = entry else {
                return WalkState::Continue;
            };
            let Some(kind) = entry_kind(entry.file_type()) else {
                return WalkState::Continue;
            };
            // Stamped before its entries are read.
            let stamps: Stamps = match kind {
                EntryKind::Dir => std::iter::once(entry.path().to_path_buf())
                    .chain(IGNORE_FILES.iter().map(|name| entry.path().join(name)))
                    .map(|path| {
                        let held = stamp(&path);
                        (path, held)
                    })
                    .collect(),
                EntryKind::File | EntryKind::Symlink => Vec::new(),
            };
            let mut found = found
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            found.1.extend(stamps);
            if entry.depth() == 0 {
                return WalkState::Continue;
            }
            if found.0.len() >= MAX_ROOT_ENTRIES {
                overflow.store(true, Ordering::SeqCst);
                return WalkState::Quit;
            }
            found.0.push(CachedEntry {
                path: entry.path().to_path_buf(),
                kind,
                depth: entry.depth(),
            });
            WalkState::Continue
        })
    });
    if overflow.into_inner() {
        return None;
    }
    let (entries, mut stamps) = found
        .into_inner()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    // The ignore files of the root's ancestors shape the walk too.
    stamps.extend(
        root.ancestors()
            .skip(1)
            .flat_map(|ancestor| IGNORE_FILES.iter().map(move |name| ancestor.join(name)))
            .map(|path| {
                let held = stamp(&path);
                (path, held)
            }),
    );
    Some((entries, stamps))
}
