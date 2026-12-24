use super::*;

/// A rejection keeps the smallest refused size as the model's ceiling, which corrects an unknown
/// or larger stated window and leaves a smaller one alone; a success at or past the ceiling drops
/// it. Every change is saved as the whole document.
#[test]
fn rejections_set_the_ceiling_and_a_larger_success_drops_it() {
    let agent_dir = tempfile::tempdir().unwrap();
    let windows = LearnedWindows::for_agent_dir(agent_dir.path());
    let corrected = |stated| windows.corrected_window("p", "m", stated);
    let mut seen = vec![(windows.record_overflow("p", "m", 90_000), corrected(0))];
    let saved = crate::agent_state::kept_bytes(
        StateFile::LearnedContextWindows,
        &agent_dir.path().join(LEARNED_WINDOWS_FILENAME),
    )
    .expect("the ceiling was saved");
    seen.push((
        windows.record_overflow("p", "m", 120_000),
        corrected(200_000),
    ));
    seen.push((None, corrected(50_000)));
    let dropped_early = windows.record_success("p", "m", 80_000);
    let dropped = windows.record_success("p", "m", 95_000);
    seen.push((None, corrected(0)));
    assert_eq!(
        (
            seen,
            serde_json::from_slice::<serde_json::Value>(&saved).unwrap(),
            dropped_early,
            dropped,
        ),
        (
            vec![
                (Some(90_000), Some(90_000)),
                (None, Some(90_000)),
                (None, None),
                (None, None),
            ],
            serde_json::json!({ "ceilings": { "p/m": 90_000 } }),
            false,
            true,
        )
    );
}
