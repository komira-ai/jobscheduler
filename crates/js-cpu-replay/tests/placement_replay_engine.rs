//! The placement replay gate's engine compiles (`docs/design/placement-replay.md`, section 4):
//! the replay of the engine compiles' recorded runs (`fixtures/placement.engine.runs.gz`) from
//! 2026-12-30 20:00Z to 21:30Z, when a build host took compiles that held far more than their
//! curves and went to swap, held to `fixtures/placement.engine.baseline`; its hosts hold what a
//! host of the farm read outside its jobs.
//!
//! Each part of the gate is a test binary of its own, so that it is a Buck2 test action of its
//! own (`tests/placement/recorded.rs`).

// Each test binary of the gate compiles the whole of `tests/placement` and uses a part of it.
#[allow(
    dead_code,
    reason = "each test binary of the placement replay uses a different part of tests/placement"
)]
mod placement;

use placement::recorded::{ENGINE, ENGINE_BASELINE, ENGINE_FARM, gate_part};

/// The farm's recorded runs of the engine compiles that went to swap: the three hosts of the pool
/// whose runs held the most memory together in the window, the compiles' host among them, the runs
/// they ran from 2026-12-30 19:00Z to 21:30Z, and the runs from 03:00Z that teach the placer (the
/// design page, section 6).
const ENGINE_RECORDED: &[u8] = include_bytes!("fixtures/placement.engine.runs.gz");

#[test]
fn the_recorded_farm_engine_compiles_replay_within_their_baseline() {
    gate_part(
        "engine compiles",
        (ENGINE_RECORDED, ENGINE, ENGINE_FARM),
        ENGINE_BASELINE,
    );
}
