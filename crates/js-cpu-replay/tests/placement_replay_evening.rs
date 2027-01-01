//! The placement replay gate's evening (`docs/design/placement-replay.md`, section 4): the
//! replay of the recorded day's runs (`fixtures/placement.runs.gz`) from 2026-12-28 17:00Z to
//! 21:00Z, held to `fixtures/placement.evening.baseline`.
//!
//! Each part of the gate is a test binary of its own, so that it is a Buck2 test action of its
//! own (`tests/placement/recorded.rs`).

// Each test binary of the gate compiles the whole of `tests/placement` and uses a part of it.
#[allow(
    dead_code,
    reason = "each test binary of the placement replay uses a different part of tests/placement"
)]
mod placement;

use placement::recorded::{EVENING, EVENING_BASELINE, FARM, gate_part};

/// The farm's recorded runs: its Linux x86-64 hosts that ran work, sampled (the design page,
/// section 6, says which and how), the runs they ran from 2026-12-28 17:00Z to 2026-12-29 03:00Z,
/// and the runs of the day before that teach the placer.
const RECORDED: &[u8] = include_bytes!("fixtures/placement.runs.gz");

#[test]
fn the_recorded_farm_evening_replays_within_its_baseline() {
    gate_part("evening", (RECORDED, EVENING, FARM), EVENING_BASELINE);
}
