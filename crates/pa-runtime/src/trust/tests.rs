use std::collections::{BTreeMap, BTreeSet};

use super::classes::HOST_REQUESTS;

#[path = "../../../pa-core/tests/common/host_requests.rs"]
mod host_requests;

/// Every host request pa-core registers has exactly one class in the table,
/// and the table lists nothing pa-core no longer registers: a new request is
/// refused to an untrusted turn until it is classified here. (The natives
/// are classified by an exhaustive match on their family.)
#[test]
fn every_registered_host_request_has_exactly_one_class() {
    let mut listed: BTreeMap<&str, usize> = BTreeMap::new();
    for (kind, _) in HOST_REQUESTS {
        *listed.entry(kind).or_default() += 1;
    }
    let registered = host_requests::registered_host_requests();
    let unclassified: Vec<&String> = registered
        .iter()
        .filter(|kind| !listed.contains_key(kind.as_str()))
        .collect();
    let twice: Vec<&str> = listed
        .iter()
        .filter(|(_, count)| **count > 1)
        .map(|(kind, _)| *kind)
        .collect();
    let stale: BTreeSet<&str> = listed
        .keys()
        .copied()
        .filter(|kind| !registered.contains(*kind))
        .collect();
    assert_eq!(
        (unclassified, twice, stale),
        (Vec::new(), Vec::new(), BTreeSet::new())
    );
}

/// An untrusted gate admits a read under the session's directory and
/// refuses one outside it even while no task runs, where a task's gate
/// admits both (no running task is the owner).
#[test]
fn an_untrusted_gate_admits_only_an_untrusted_tasks_reads() {
    use pa_core::kernel::{CallKind, CallPolicy as _};
    use serde_json::json;

    let dir = tempfile::tempdir().expect("temp dir");
    let inside = json!({ "path": dir.path().join("notes.txt") });
    let outside = json!({ "path": "/etc/hosts" });
    let admits = |gate: &super::TrustGate| {
        [&inside, &outside].map(|payload| {
            gate.admit(CallKind::HostRequest {
                kind: "fs.read",
                payload,
            })
            .is_ok()
        })
    };
    assert_eq!(
        [
            admits(&super::TrustGate::untrusted(dir.path())),
            admits(&super::TrustGate::new(
                super::TaskTrust::default(),
                dir.path()
            )),
        ],
        [[true, false], [true, true]]
    );
}

/// A host request the trust table does not list (none a cell can send, one
/// a native sends itself) is refused to an untrusted task and admitted to
/// an owner's.
#[test]
fn an_unlisted_host_request_is_refused_to_an_untrusted_task() {
    use pa_core::kernel::{CallKind, CallPolicy as _};

    let dir = tempfile::tempdir().expect("temp dir");
    let payload = serde_json::json!({});
    let admits = |gate: &super::TrustGate| {
        gate.admit(CallKind::HostRequest {
            kind: "bed.unlisted",
            payload: &payload,
        })
        .is_ok()
    };
    assert_eq!(
        [
            admits(&super::TrustGate::untrusted(dir.path())),
            admits(&super::TrustGate::new(
                super::TaskTrust::default(),
                dir.path()
            )),
        ],
        [false, true]
    );
}
