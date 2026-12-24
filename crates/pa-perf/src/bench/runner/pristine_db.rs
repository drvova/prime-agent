//! The agent database each launch starts from ([`super::DbState`]): the
//! corpus's pristine snapshot, put back without copying it again when the
//! previous launch provably left the live copy untouched.
//!
//! A launch's daemon writes its transactions to the write-ahead log, which
//! [`super::restore`] deletes and copies back from the snapshot on every
//! restore. The main database file changes only when a checkpoint copies
//! log frames into it; the daemon exits with its connections open (so no
//! close checkpoint runs) and a bench launch rarely writes enough for an
//! automatic one. Copying the whole file back anyway costs a full-size
//! copy per launch (about 14 GB on the large profile), so the copy is kept
//! for a live file that something wrote to, and skipped for one that
//! provably was not.
//!
//! The proof is the kernel's, not the file's timestamps: an inotify watch
//! on the live file's inode, set as the pristine copy lands, reports every
//! write, truncation, rename and deletion of it by any process. A file is
//! kept only when its watch reported nothing, the path still names the
//! watched inode, its length is the snapshot's, and no process holds it
//! open (a daemon still exiting could otherwise write it later). Anything else, an
//! overflowed event queue included, is copied again. A cold-import launch
//! (no database) parks the proven copy beside the snapshot by rename and
//! takes it back the same way. Platforms without inotify always copy.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, PoisonError};

use std::time::{Duration, Instant};

use anyhow::Context;

use super::DbState;
use crate::corpus::AgentDb;

/// How long a restore waits for the last launch's processes to close the
/// live database before it copies a fresh one instead (the unit tests' mock
/// holder never closes it, so they wait less).
const CLOSE_WAIT: Duration = if cfg!(test) {
    Duration::from_millis(200)
} else {
    Duration::from_secs(10)
};

/// The live database the agent dir holds, and its pristine source.
pub(super) struct PristineDb {
    /// The database file in the agent dir (`agent.db`).
    live: PathBuf,
    /// Where a cold-import launch parks the proven copy: beside the
    /// snapshot, outside the agent dir the product writes.
    parked: PathBuf,
    /// The snapshot's database file.
    main: PathBuf,
    /// The snapshot's other files (its write-ahead log), copied in on
    /// every restore.
    rest: Vec<PathBuf>,
    /// The snapshot's database length and permission bits.
    len: u64,
    mode: u32,
    /// The watched copy, while one is proven pristine.
    tracked: Mutex<Option<Tracked>>,
    /// How many restores copied the database file in.
    copies: AtomicUsize,
}

/// A pristine copy and the watch that proves it stays so.
struct Tracked {
    watch: watch::Watch,
    /// Whether it is the live file or the parked one.
    parked: bool,
    /// Its (device, inode).
    id: (u64, u64),
}

impl PristineDb {
    /// The database the agent dir `agent_dir` restores from `agent_db`'s
    /// snapshot (its first file is the database, see
    /// [`crate::corpus::import`]).
    pub(super) fn new(agent_dir: &Path, agent_db: &AgentDb) -> anyhow::Result<Self> {
        use std::os::unix::fs::PermissionsExt;

        let (main, rest) = agent_db
            .snapshot
            .split_first()
            .context("the agent database snapshot lists no files")?;
        let name = main.file_name().context("a snapshot file name")?;
        let metadata =
            std::fs::metadata(main).with_context(|| format!("stat {}", main.display()))?;
        let mut parked = main.as_os_str().to_owned();
        parked.push(".parked");
        Ok(Self {
            live: agent_dir.join(name),
            parked: PathBuf::from(parked),
            main: main.clone(),
            rest: rest.to_vec(),
            len: metadata.len(),
            mode: metadata.permissions().mode(),
            tracked: Mutex::new(None),
            copies: AtomicUsize::new(0),
        })
    }

    /// How many restores so far copied the database file in.
    pub(super) fn copies(&self) -> usize {
        self.copies.load(Ordering::Relaxed)
    }

    /// The live database file, which the agent dir's sweep leaves to
    /// [`Self::restore`].
    pub(super) fn live(&self) -> &Path {
        &self.live
    }

    /// Put back the database `db` names, once the agent dir's sweep removed
    /// everything else the last launch wrote: for [`DbState::Imported`] the
    /// pristine database (the proven copy, or a fresh copy of the snapshot)
    /// and the snapshot's other files; for [`DbState::NotImported`] none.
    pub(super) fn restore(&self, db: DbState) -> anyhow::Result<()> {
        use std::os::unix::fs::PermissionsExt;

        let mut slot = self.tracked.lock().unwrap_or_else(PoisonError::into_inner);
        let mut proven = slot.take().filter(|tracked| self.untouched(tracked));
        let parked = match db {
            DbState::Imported => false,
            DbState::NotImported => true,
        };
        if let Some(tracked) = proven.as_mut() {
            if tracked.parked != parked {
                let (from, to) = (self.path(tracked.parked), self.path(parked));
                std::fs::rename(from, to)
                    .with_context(|| format!("move {} to {}", from.display(), to.display()))?;
                tracked.parked = parked;
                if !tracked.watch.only_moved() {
                    proven = None;
                }
            }
        }
        let proven = proven.filter(|tracked| self.untouched_now(tracked));
        match (db, proven) {
            (DbState::Imported, Some(tracked)) => *slot = Some(tracked),
            (DbState::Imported, None) => {
                remove(&self.parked)?;
                remove(&self.live)?;
                std::fs::copy(&self.main, &self.live)
                    .with_context(|| format!("restore {}", self.main.display()))?;
                self.copies.fetch_add(1, Ordering::Relaxed);
                let id = file_id(&self.live).context("the restored database is a file")?;
                *slot = watch::Watch::start(&self.live)?.map(|watch| Tracked {
                    watch,
                    parked: false,
                    id,
                });
            }
            (DbState::NotImported, proven) => {
                if proven.is_none() {
                    remove(&self.parked)?;
                }
                // The database the last cold-import launch built, if any.
                remove(&self.live)?;
                *slot = proven;
            }
        }
        if db == DbState::Imported {
            // The daemon makes its database private as it opens it; the
            // mode is the snapshot's either way, restored for the record.
            std::fs::set_permissions(&self.live, std::fs::Permissions::from_mode(self.mode))
                .with_context(|| format!("chmod {}", self.live.display()))?;
            for kept in &self.rest {
                let name = kept.file_name().context("a snapshot file name")?;
                let live = self.live.with_file_name(name);
                std::fs::copy(kept, &live)
                    .with_context(|| format!("restore {}", kept.display()))?;
            }
        }
        Ok(())
    }

    fn path(&self, parked: bool) -> &Path {
        if parked {
            &self.parked
        } else {
            &self.live
        }
    }

    /// Nothing wrote, moved or removed the tracked copy since its watch
    /// started, its path still names it at the snapshot's length, and no
    /// process holds it open (so nothing can write it before the next
    /// launch opens it).
    fn untouched(&self, tracked: &Tracked) -> bool {
        // A daemon whose lock is released can still be closing its files:
        // wait for that, then read what it did.
        let closing = Instant::now() + CLOSE_WAIT;
        while watch::held_open(tracked.id) {
            if Instant::now() >= closing {
                return false;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        tracked.watch.quiet() && self.untouched_now(tracked)
    }

    fn untouched_now(&self, tracked: &Tracked) -> bool {
        let path = self.path(tracked.parked);
        file_id(path) == Some(tracked.id)
            && std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.len() == self.len)
    }
}

/// The regular file's (device, inode); `None` for a missing file or a link.
fn file_id(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;

    let metadata = std::fs::symlink_metadata(path).ok()?;
    metadata
        .file_type()
        .is_file()
        .then(|| (metadata.dev(), metadata.ino()))
}

fn remove(path: &Path) -> anyhow::Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(anyhow::Error::new(error).context(format!("remove {}", path.display()))),
    }
}

/// The inotify watch on one file's inode.
#[cfg(target_os = "linux")]
mod watch {
    use std::path::Path;

    use anyhow::Context;
    use nix::sys::inotify::{AddWatchFlags, InitFlags, Inotify};

    pub(super) struct Watch {
        inotify: Inotify,
    }

    impl Watch {
        /// Watch `path`'s inode for writes, truncations, renames and
        /// removal.
        pub(super) fn start(path: &Path) -> anyhow::Result<Option<Self>> {
            let inotify = Inotify::init(InitFlags::IN_NONBLOCK | InitFlags::IN_CLOEXEC)
                .context("start an inotify instance")?;
            inotify
                .add_watch(
                    path,
                    AddWatchFlags::IN_MODIFY
                        | AddWatchFlags::IN_MOVE_SELF
                        | AddWatchFlags::IN_DELETE_SELF,
                )
                .with_context(|| format!("watch {}", path.display()))?;
            Ok(Some(Self { inotify }))
        }

        /// No event since the last drain.
        pub(super) fn quiet(&self) -> bool {
            self.drain().is_some_and(|events| events.is_empty())
        }

        /// The events since the last drain are this process's one rename.
        pub(super) fn only_moved(&self) -> bool {
            self.drain().is_some_and(|events| {
                events.len() == 1
                    && events
                        .iter()
                        .all(|mask| *mask == AddWatchFlags::IN_MOVE_SELF)
            })
        }

        /// Every queued event's mask; `None` when the queue cannot be read
        /// (an overflow arrives as an `IN_Q_OVERFLOW` event).
        fn drain(&self) -> Option<Vec<AddWatchFlags>> {
            let mut masks = Vec::new();
            loop {
                match self.inotify.read_events() {
                    Ok(events) => masks.extend(events.into_iter().map(|event| event.mask)),
                    Err(nix::errno::Errno::EAGAIN) => return Some(masks),
                    Err(_) => return None,
                }
            }
        }
    }

    /// Whether any process this one can inspect has the file `id` names
    /// open (`/proc/<pid>/fd`); an unreadable `/proc` counts as held.
    pub(super) fn held_open(id: (u64, u64)) -> bool {
        use std::os::unix::fs::MetadataExt;

        let Ok(processes) = std::fs::read_dir("/proc") else {
            return true;
        };
        processes.flatten().any(|process| {
            std::fs::read_dir(process.path().join("fd")).is_ok_and(|fds| {
                fds.flatten().any(|fd| {
                    std::fs::metadata(fd.path())
                        .is_ok_and(|metadata| (metadata.dev(), metadata.ino()) == id)
                })
            })
        })
    }
}

/// No change notification to prove a copy untouched: every restore copies.
#[cfg(not(target_os = "linux"))]
mod watch {
    use std::path::Path;

    pub(super) enum Watch {}

    impl Watch {
        pub(super) fn start(_path: &Path) -> anyhow::Result<Option<Self>> {
            Ok(None)
        }

        pub(super) fn quiet(&self) -> bool {
            match *self {}
        }

        pub(super) fn only_moved(&self) -> bool {
            match *self {}
        }
    }

    /// Unknown here, so held.
    pub(super) fn held_open(_id: (u64, u64)) -> bool {
        true
    }
}
