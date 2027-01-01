//! The placement replay gate's coverage compiles incident (`docs/design/placement-replay.md`,
//! section 4): the replay of the incident's recorded runs (`fixtures/placement.incident.runs.gz`)
//! from 2026-12-29 21:00Z to 22:30Z, when a build host took coverage compiles charged another
//! class's curve, held to `fixtures/placement.incident.baseline`.
//!
//! Each part of the gate is a test binary of its own, so that it is a Buck2 test action of its
//! own (`tests/placement/recorded.rs`).

// Each test binary of the gate compiles the whole of `tests/placement` and uses a part of it.
#[allow(
    dead_code,
    reason = "each test binary of the placement replay uses a different part of tests/placement"
)]
mod placement;

use placement::recorded::{FARM, INCIDENT, INCIDENT_BASELINE, gate_part};

/// The farm's recorded runs of the coverage compiles' incident: every Linux x86-64 host of the pool
/// that ran work (the design page, section 6, says why all of them), the runs they ran from
/// 2026-12-29 20:00Z to 22:30Z, and the runs from 02:00Z that teach the placer.
const INCIDENT_RECORDED: &[u8] = include_bytes!("fixtures/placement.incident.runs.gz");

#[test]
fn the_recorded_farm_coverage_compiles_incident_replays_within_its_baseline() {
    gate_part(
        "incident",
        (INCIDENT_RECORDED, INCIDENT, FARM),
        INCIDENT_BASELINE,
    );
}
