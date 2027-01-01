//! The placement replay gate's CPU incident (`docs/design/placement-replay.md`, section 4): the
//! replay of the incident's recorded runs (`fixtures/placement.cpu-incident.runs.gz`) from
//! 2026-12-29 14:00Z to 16:00Z, when the placer refused jobs for CPU on hosts with idle cores,
//! held to `fixtures/placement.cpu-incident.baseline`.
//!
//! Each part of the gate is a test binary of its own, so that it is a Buck2 test action of its
//! own (`tests/placement/recorded.rs`).

// Each test binary of the gate compiles the whole of `tests/placement` and uses a part of it.
#[allow(
    dead_code,
    reason = "each test binary of the placement replay uses a different part of tests/placement"
)]
mod placement;

use placement::recorded::{CPU_INCIDENT, CPU_INCIDENT_BASELINE, FARM, gate_part};

/// The farm's recorded runs of the hours in which the placer refused jobs for CPU on hosts with
/// idle cores: its ten 112-core hosts (the design page, section 6, says how they were taken), the
/// runs they ran from 2026-12-29 13:00Z to 16:00Z, and the runs of the day before that teach
/// the placer. Each run carries how long its tasks waited for a CPU.
const CPU_INCIDENT_RECORDED: &[u8] = include_bytes!("fixtures/placement.cpu-incident.runs.gz");

/// The CPU incident's hours: on hosts about half busy whose tasks waited for a CPU, a placer that
/// charges the waiting in full refuses jobs while cores stand idle, and its runs wait far longer
/// than the baseline's room-wait, which is that of a placer that charges the waiting only beyond
/// the idle cores.
#[test]
fn the_recorded_farm_hours_of_cpu_refused_on_idle_cores_replay_within_their_baseline() {
    let hours = (CPU_INCIDENT_RECORDED, CPU_INCIDENT, FARM);
    gate_part("CPU incident", hours, CPU_INCIDENT_BASELINE);
}
