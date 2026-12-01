//! The `kernel-bench` command's choices: the engines and scenarios of
//! pa-core's in-process kernel benchmarks (`kernel::scheme::bench`).

use pa_core::kernel::scheme::bench;
use pa_core::kernel::scheme::SchemeEngine;

/// An engine the benchmarks run on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum Engine {
    Steel,
    Chez,
}

impl From<Engine> for SchemeEngine {
    fn from(engine: Engine) -> Self {
        match engine {
            Engine::Steel => SchemeEngine::Steel,
            Engine::Chez => SchemeEngine::Chez,
        }
    }
}

/// A kernel benchmark.
#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum Scenario {
    /// A new session's kernel with no spare engine: create -> first result.
    FirstEval,
    /// The same with a spare engine built ahead.
    WarmFirstEval,
    /// A numeric loop, and a list and hash workload, on a built kernel.
    Compute,
    /// Quiet sessions' cells alone and beside a session that allocates.
    MultiSession,
}

impl From<Scenario> for bench::Scenario {
    fn from(scenario: Scenario) -> Self {
        match scenario {
            Scenario::FirstEval => bench::Scenario::FirstEval,
            Scenario::WarmFirstEval => bench::Scenario::WarmFirstEval,
            Scenario::Compute => bench::Scenario::Compute,
            Scenario::MultiSession => bench::Scenario::MultiSession,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    /// Every scenario yields its series on each engine, each with samples.
    #[test]
    fn every_scenario_measures_each_engine() {
        let options = bench::Options {
            engines: vec![SchemeEngine::Steel, SchemeEngine::Chez],
            scenarios: vec![
                bench::Scenario::FirstEval,
                bench::Scenario::WarmFirstEval,
                bench::Scenario::Compute,
                bench::Scenario::MultiSession,
            ],
            runs: 1,
            sessions: 2,
            window: Duration::from_millis(200),
            retained_cells: 1000,
        };
        let measured: Vec<(SchemeEngine, bench::Scenario, String, bool)> = bench::run(&options)
            .unwrap()
            .into_iter()
            .map(|series| {
                let measure = series.measure.split(' ').next().unwrap().to_string();
                (series.engine, series.scenario, measure, series.samples > 0)
            })
            .collect();
        let mut expected = Vec::new();
        for (scenario, measures) in [
            (bench::Scenario::FirstEval, &["ensure-to-first-result"][..]),
            (
                bench::Scenario::WarmFirstEval,
                &["ensure-to-first-result"][..],
            ),
            (
                bench::Scenario::Compute,
                &["numeric-loop", "list-and-hash"][..],
            ),
            (
                bench::Scenario::MultiSession,
                &["quiet-cell-alone", "quiet-cell-beside-allocator"][..],
            ),
        ] {
            for engine in [SchemeEngine::Steel, SchemeEngine::Chez] {
                for measure in measures {
                    expected.push((engine, scenario, (*measure).to_string(), true));
                }
            }
        }
        assert_eq!(measured, expected);
    }
}
