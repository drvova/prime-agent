//! Per-OS daemon endpoint naming: Unix socket files under
//! `<tmpdir>/prime-agent-<uid>/`; Windows named pipes in the `\\.\\pipe\\`
//! namespace (the fixed daemon pipe) - the TS product's exact split, so the
//! runtime daemon and a supervisor an earlier release left running are found
//! where they listen. A distribution build names its own endpoints
//! (`prime-agent-<variant>-<uid>/`, `prime-agent-<variant>-daemon`,
//! [`pa_types::platform::StateLayout::endpoint_prefix`]), so it never reaches
//! the official products' daemon.
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

/// Default directory holding daemon socket files (Unix).
#[cfg(unix)]
pub fn socket_dir() -> PathBuf {
    let uid = crate::platform::process::current_user_id();
    let tmp = pa_types::session_scope::var_os("TMPDIR")
        .map_or_else(|| PathBuf::from("/tmp"), PathBuf::from);
    socket_dir_for(&tmp, uid)
}

/// Reserve the longest endpoint the directory has held (an earlier release's
/// worker socket) before selecting it, so the directory stays the one those
/// releases chose. Linux can re-anchor deep paths through /proc; other Unix
/// platforms need a short path.
#[cfg(unix)]
fn socket_dir_for(tmp: &Path, uid: u32) -> PathBuf {
    let name = format!(
        "{}-{uid}",
        pa_types::platform::StateLayout::BUILD.endpoint_prefix()
    );
    let dir = tmp.join(&name);
    #[cfg(not(target_os = "linux"))]
    if std::os::unix::net::SocketAddr::from_pathname(
        dir.join("worker-000000000000-000000000000.sock"),
    )
    .is_err()
    {
        return Path::new("/tmp").join(name);
    }
    dir
}

/// The socket-dir half of a discovery state root on Windows: TS computes
/// `<tmpdir>/prime-agent-user` so `DaemonStateRoot` keeps one shape.
#[cfg(not(unix))]
#[must_use]
pub fn socket_dir() -> PathBuf {
    std::env::temp_dir().join(format!(
        "{}-user",
        pa_types::platform::StateLayout::BUILD.endpoint_prefix()
    ))
}

/// Default supervisor endpoint: `daemon.sock` in the socket dir (Unix) or
/// the fixed daemon pipe name (Windows).
#[cfg(unix)]
#[must_use]
pub fn default_daemon_socket_path() -> PathBuf {
    socket_dir().join("daemon.sock")
}

#[cfg(not(unix))]
#[must_use]
pub fn default_daemon_socket_path() -> PathBuf {
    PathBuf::from(format!(
        r"\\.\pipe\{}-daemon",
        pa_types::platform::StateLayout::BUILD.endpoint_prefix()
    ))
}

/// sha256 hex, first `chars` characters: the key that names daemon logs,
/// per-socket state and update-restart state after a socket path.
#[must_use]
pub fn hash_key(input: &str, chars: usize) -> String {
    let digest = Sha256::digest(input.as_bytes());
    digest.iter().fold(String::new(), |mut key, b| {
        use std::fmt::Write;
        write!(key, "{b:02x}").expect("write to String");
        key
    })[..chars]
        .to_string()
}

/// Log path for a daemon socket: readable basename plus an 8-char hash of
/// the normalized socket path, under `<agent-dir>/logs` (TS `getDaemonLogPath`).
#[must_use]
pub fn daemon_log_path(socket_path: &Path, agent_dir: &Path) -> PathBuf {
    let normalized = socket_path.to_string_lossy().to_string();
    let base = socket_path.file_name().map_or_else(
        || "daemon.sock".to_string(),
        |n| n.to_string_lossy().to_string(),
    );
    agent_dir
        .join("logs")
        .join(format!("{base}.{}.log", hash_key(&normalized, 8)))
}

/// The per-socket state directory, `<agent-dir>/daemon-workers/<socket key>`:
/// the restart owner's records (owner, stop intent, death log) for either
/// daemon's socket, and the worker descriptors an earlier release's
/// supervisor left there.
#[must_use]
pub fn daemon_state_dir(agent_dir: &Path, socket_path: &Path) -> PathBuf {
    agent_dir
        .join("daemon-workers")
        .join(hash_key(&socket_path.to_string_lossy(), 12))
}

/// The daemon log's appender (a daemon's own log is at [`daemon_log_path`]):
/// keeps the file bounded with one generation of rotation (TS `appendRotatingLog`).
pub struct RotatingLog {
    path: PathBuf,
    max_bytes: u64,
}

impl RotatingLog {
    #[must_use]
    pub fn new(path: PathBuf) -> Self {
        RotatingLog {
            path,
            max_bytes: 5 * 1024 * 1024,
        }
    }

    pub fn append(&self, line: &str) {
        // The log lives in `<agent-dir>/logs`; create it if this is the first
        // write (a fresh agent dir has no logs directory yet).
        if let Some(parent) = self.path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut options = std::fs::OpenOptions::new();
        options.create(true).append(true);
        crate::platform::perms::set_private_mode(&mut options);
        let Ok(mut file) = options.open(&self.path) else {
            return;
        };
        let payload = format!("{line}\n");
        if let Ok(metadata) = file.metadata() {
            if metadata.len() + payload.len() as u64 > self.max_bytes {
                drop(file);
                let rotated = self.path.with_extension("log.1");
                let _ = std::fs::rename(&self.path, &rotated);
                match options.open(&self.path) {
                    Ok(reopened) => file = reopened,
                    Err(_) => return,
                }
            }
        }
        let _ = std::io::Write::write_all(&mut file, payload.as_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn default_socket_uses_the_same_real_uid_as_the_typescript_daemon() {
        let output = pa_types::session_scope::std_command("id")
            .arg("-ru")
            .output()
            .unwrap();
        assert!(output.status.success());
        let uid = String::from_utf8(output.stdout).unwrap();
        let tmp = pa_types::session_scope::var_os("TMPDIR")
            .map_or_else(|| PathBuf::from("/tmp"), PathBuf::from);
        assert_eq!(
            socket_dir(),
            socket_dir_for(&tmp, uid.trim().parse().unwrap())
        );
    }

    #[cfg(all(unix, not(target_os = "linux")))]
    #[test]
    fn generated_endpoints_fit_even_when_tmpdir_is_deep() {
        use std::os::unix::net::SocketAddr;

        for length in [20, 65, 120] {
            let tmp = PathBuf::from(format!("/{}", "d".repeat(length - 1)));
            let dir = socket_dir_for(&tmp, 501);
            let worker = dir.join("worker-000000000000-000000000000.sock");
            assert!(SocketAddr::from_pathname(&worker).is_ok());
            if length >= 65 {
                assert_eq!(dir, Path::new("/tmp/prime-agent-501"));
            } else {
                assert_eq!(dir, tmp.join("prime-agent-501"));
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn short_tmpdir_keeps_the_original_socket_directory() {
        assert_eq!(
            socket_dir_for(Path::new("/tmp"), 501),
            Path::new("/tmp/prime-agent-501")
        );
    }

    /// The Windows endpoint names (TS win32 arms): the fixed daemon pipe
    /// name in the `\\.\\pipe\\` namespace.
    #[test]
    #[cfg(windows)]
    fn windows_endpoints_are_the_ts_pipe_names() {
        assert_eq!(
            default_daemon_socket_path(),
            PathBuf::from(r"\\.\pipe\prime-agent-daemon")
        );
    }

    #[test]
    fn log_path_hashes_socket() {
        let path = daemon_log_path(
            Path::new("/tmp/prime-agent-1/daemon.sock"),
            Path::new("/ad"),
        );
        assert!(path.starts_with("/ad/logs"));
        assert!(path
            .file_name()
            .unwrap()
            .to_string_lossy()
            .contains("daemon.sock."));
        let other = daemon_log_path(
            Path::new("/tmp/prime-agent-2/daemon.sock"),
            Path::new("/ad"),
        );
        assert_ne!(path, other);
    }
}
