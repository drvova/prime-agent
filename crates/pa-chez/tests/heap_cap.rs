//! The soft heap cap stops a runaway allocation recoverably: the cell ends with
//! `HeapCapExceeded`, its garbage is collected, and the next cell runs.

mod support;

use pa_chez::{set_heap_cap, Activation, CellOutcome, HeapCap, Sandbox};
use support::{run, value, BASE};

#[test]
fn the_heap_cap_stops_a_runaway_cell_and_the_next_cell_runs() {
    const MIB: u64 = 1024 * 1024;
    let activation = Activation::enter().expect("boot Chez");
    let mut names = BASE.to_vec();
    names.extend(["collect", "collect-maximum-generation", "bytes-allocated"]);
    let mut sandbox = Sandbox::new(&activation, &names, &[]).expect("build the sandbox");
    let baseline = match run(
        &mut sandbox,
        &activation,
        "(collect (collect-maximum-generation)) (bytes-allocated)",
    )
    .outcome
    {
        CellOutcome::Value(bytes) => bytes.parse::<u64>().expect("a byte count"),
        other => panic!("the baseline cell failed: {other:?}"),
    };
    set_heap_cap(HeapCap::Bytes(baseline + 128 * MIB));

    let runaway = run(
        &mut sandbox,
        &activation,
        "(let loop ([l '()]) (loop (cons (make-vector 100 0) l)))",
    );
    let next = run(&mut sandbox, &activation, "(length (list 1 2 3))");
    set_heap_cap(HeapCap::Unlimited);

    assert!(
        matches!(runaway.outcome, CellOutcome::HeapCapExceeded(_)),
        "the runaway cell ended with {runaway:?}"
    );
    assert_eq!(next, value("3"));
}
