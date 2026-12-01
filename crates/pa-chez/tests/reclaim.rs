//! Dropping a sandbox frees what its definitions held: Chez never reclaims an environment, so
//! the drop clears its bindings.

mod support;

use pa_chez::{Activation, CellOutcome, Sandbox};
use support::{run, BASE};

/// Bytes the probe sandbox reports live after a full collection.
fn live_bytes(probe: &mut Sandbox, activation: &Activation) -> u64 {
    match run(
        probe,
        activation,
        "(collect (collect-maximum-generation)) (bytes-allocated)",
    )
    .outcome
    {
        CellOutcome::Value(bytes) => bytes.parse().expect("a byte count"),
        other => panic!("the probe failed: {other:?}"),
    }
}

#[test]
fn dropping_a_sandbox_frees_its_definitions() {
    const MIB: u64 = 1024 * 1024;
    let activation = Activation::enter().expect("boot Chez");
    let mut probe = Sandbox::new(
        &activation,
        &["collect", "collect-maximum-generation", "bytes-allocated"],
        &[],
    )
    .expect("build the probe sandbox");
    let mut session = Sandbox::new(&activation, BASE, &[]).expect("build the session sandbox");

    let before = live_bytes(&mut probe, &activation);
    // 2,000,000 slots: 16 MB, held by a definition and by a closure over it.
    run(
        &mut session,
        &activation,
        "(define big (make-vector 2000000 0)) (define (get) big)",
    );
    let held = live_bytes(&mut probe, &activation);
    drop(session);
    let after = live_bytes(&mut probe, &activation);

    assert!(
        held >= before + 15 * MIB,
        "the definition holds 16 MB: {before} -> {held}"
    );
    assert!(
        after < before + 2 * MIB,
        "the drop freed it: {before} -> {after}"
    );
}
