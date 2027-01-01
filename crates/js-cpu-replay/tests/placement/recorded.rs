//! The parts of the farm's recorded runs the placement replay gate measures
//! (`docs/design/placement-replay.md`, section 4): each part's window, the settings it is replayed
//! under and the baseline it is held to, and the replay of a part held to its baseline
//! ([`gate_part`]). Each part's test is a test binary of its own,
//! `tests/placement_replay_<part>.rs`, which holds the part's recorded runs, so that each part's
//! replay is a Buck2 test action of its own and the parts run in parallel.

use js_cpu_replay::runs::Runs;
use js_sched_placer::sizes::ColdSize;

use super::gate;
use super::replay::{Settings, replay};

/// A gibibyte, in bytes.
pub(crate) const GIB: u64 = 1 << 30;

/// The memory the machine the farm's job server ran on had, 30.4 GiB (its `MemTotal`, no container
/// limit on the server): what the server read as its memory limit, so the class profiles were
/// bounded by a quarter of it, as the replay bounds them.
pub(crate) const SERVER_MEMORY: u64 = 304 * GIB / 10;

/// The figures the replay of the cancelled coverage compiles gives at the placer that charges a job
/// at least the lower bound its own class's cancelled runs measured and ends the memory chain at a
/// class whose only runs were cancelled (no host above its capacity; the placer of #1578 stood
/// above its capacity plus its swap for 90 host-seconds), which the gate holds it to.
pub(crate) const CANCELLED_BASELINE: &str =
    include_str!("../fixtures/placement.cancelled.baseline");

/// The figures the replay of the CPU incident's hours gives with the placer that charges a host's
/// waiting only beyond its idle cores, which the gate holds it to.
pub(crate) const CPU_INCIDENT_BASELINE: &str =
    include_str!("../fixtures/placement.cpu-incident.baseline");

/// The figures the replay of the incident gives at the placer that also charges a running job at
/// least its own fresh memory report until its predicted end (no host above capacity), which the
/// gate holds it to. The placer before it, which faded the report to the curve over 62 s, gave 110
/// host-seconds above capacity; before the lower bound of a class's cancelled runs, 185; before
/// reading a young job's memory by the runs that go on past its age, 350; without the charge of a
/// class that kept no curve, 330, since no class is let go here. Under the earlier 256 MiB bound
/// the placer without that charge gave 920 host-seconds above capacity on this part, and with
/// it 170.
pub(crate) const INCIDENT_BASELINE: &str = include_str!("../fixtures/placement.incident.baseline");

/// The figures the replay of the engine compiles gives at the placer that charges a running job
/// at least its own fresh memory report until its predicted end, which the gate holds it to: no
/// host's real memory above its capacity, as at the placer before it.
pub(crate) const ENGINE_BASELINE: &str = include_str!("../fixtures/placement.engine.baseline");

/// The part of the engine compiles' recorded runs the gate measures, in milliseconds since the
/// Unix epoch: 2026-12-30 20:00Z to 21:30Z. On the farm, eight engine compiles were placed on one
/// host at 20:35-20:36Z, each charged its class's curve, and each then held far more than it (one
/// 27 GiB against a 10 GiB curve); at 20:52Z the host had 176 GiB resident and 57 GiB in swap.
/// Their reports counted only now and faded to their curves over 62 s, so the walk went on
/// placing onto the memory they held.
pub(crate) const ENGINE: (u64, u64) = (1_798_660_800_000, 1_798_666_200_000);

/// The part of the incident's recorded runs the gate measures, in milliseconds since the Unix
/// epoch: 2026-12-29 21:00Z to 22:30Z. On the farm, a build host took coverage compiles at 21:31Z
/// whose classes' curves the profiles' old bound had dropped, so they were charged another
/// class's. The replay bounds the profiles by the server's budget, which lets no class go here, so
/// the incident does not happen in it: the part holds the placer to the farm's load of those
/// hours, a guard that no change does worse there.
pub(crate) const INCIDENT: (u64, u64) = (1_798_578_000_000, 1_798_583_400_000);

/// The CPU incident's hours the gate measures, in milliseconds since the Unix epoch: 2026-12-29
/// 14:00Z to 16:00Z, in which the placer refused jobs for CPU on hosts about half busy, their
/// tasks having waited for a CPU while cores stood idle.
pub(crate) const CPU_INCIDENT: (u64, u64) = (1_798_552_800_000, 1_798_560_000_000);

/// The figures the replay of the evening gives with the placer that charges a host's waiting only
/// beyond its idle cores, which the gate holds it to.
pub(crate) const EVENING_BASELINE: &str = include_str!("../fixtures/placement.evening.baseline");

/// The figures the replay of the night gives with the placer that charges a host's waiting only
/// beyond its idle cores, which the gate holds it to.
pub(crate) const NIGHT_BASELINE: &str = include_str!("../fixtures/placement.night.baseline");

/// The evening the gate measures, in milliseconds since the Unix epoch: 2026-12-28 17:00Z to
/// 21:00Z, the burst of 19:20Z and what followed it. The farm had no run waiting from 17:00Z.
pub(crate) const EVENING: (u64, u64) = (1_798_477_200_000, 1_798_491_600_000);

/// The night the gate measures, in milliseconds since the Unix epoch: 2026-12-28 23:00Z to
/// 2026-12-29 03:00Z, the busiest hours of the recorded day and the burst of 01:50Z. The farm had
/// no run waiting from 22:00Z.
pub(crate) const NIGHT: (u64, u64) = (1_798_498_800_000, 1_798_513_200_000);

/// The incident of the evening the gate measures as a part of its own, in milliseconds since the
/// Unix epoch: 2026-12-28 20:19Z to 20:24Z, when host-1 took coverage compiles whose own classes had
/// ended one run each, cancelled at a peak of about 23 GiB, and stood above its memory plus its
/// swap from 20:22Z.
pub(crate) const CANCELLED: (u64, u64) = (1_798_489_140_000, 1_798_489_440_000);

/// The settings of the replay of [`CANCELLED`]: the farm's, opening where the evening's replay
/// opens (2026-12-28 16:00Z), so that its hosts hold at 20:19Z what they hold in the evening's.
pub(crate) const CANCELLED_FARM: Settings = Settings {
    lead_ms: CANCELLED.0 - EVENING.0 + FARM.lead_ms,
    ..FARM
};

/// What each host of the engine compiles' part holds outside its jobs, in bytes: 26 GiB. It is a
/// stand-in, not the reading of 20:52Z, which no record keeps: the reading of a host of 250.5 GiB
/// that was in swap, taken on 2026-12-30 at 23:15Z, after the window, as the agent measures it (the
/// host's non-file memory less what its jobs' group holds of it). That day's hosts of 250.5 GiB,
/// the part's three among them, read 18.0 to 20.4 GiB with nothing in swap and 25.3 to 35.1 GiB
/// in swap.
pub(crate) const ENGINE_NONJOB: u64 = 26 * GIB;

/// The settings of the replay of [`ENGINE`]: the farm's, each host holding [`ENGINE_NONJOB`]
/// outside its jobs, which its agent reports with every beat and the measure adds to what its runs
/// hold.
pub(crate) const ENGINE_FARM: Settings = Settings {
    nonjob_bytes: ENGINE_NONJOB,
    ..FARM
};

/// The settings of the replays of the recorded day (`fixtures/placement.runs.gz`): the farm's
/// flags (the pool books the memory its hosts report, which the host rows record already cut to
/// the pool's share; a cold job books 4 cores and 4 GiB; a CPU slack of 1.1), a beat and a pass
/// every 5 s from the opening as the server's tick and the agents' beat run, a hindsight judgement
/// every 30 s, a step of a minute before the opening, the replay opening an hour before the part
/// it measures and going on at most 6 h after it, and stopping should more than 4,000 runs wait at
/// once: over three times the most the farm had waiting for these hosts at the start of any hour
/// of the recorded day (1,238, at 2026-12-29 02:00Z).
pub(crate) const FARM: Settings = Settings {
    memory_percent: 100,
    cold: ColdSize {
        cpu_millis: 4000,
        memory_bytes: 4 * GIB,
    },
    profile_limit_bytes: SERVER_MEMORY,
    cpu_slack_permille: 100,
    nonjob_bytes: 0,
    tick_ms: 5000,
    teach_tick_ms: 60_000,
    lead_ms: 3_600_000,
    room_every: 6,
    drain_ms: 6 * 3_600_000,
    most_waiting: 4000,
};

/// The runs of `file` (a recorded runs file, compressed), measured from `from_ms` to `to_ms`
/// (since the Unix epoch).
fn recorded(file: &[u8], (from_ms, to_ms): (u64, u64)) -> Runs {
    let mut text = String::new();
    std::io::Read::read_to_string(&mut flate2::read::GzDecoder::new(file), &mut text).unwrap();
    let mut runs = js_cpu_replay::runs::parse(&text).unwrap();
    runs.window_ms = (from_ms - runs.origin_ms, to_ms - runs.origin_ms);
    runs
}

/// What a baseline written from a failing run says above its figures.
fn baseline_comment(part: &str) -> String {
    format!(
        "The placement replay gate's baseline for the {part} (docs/design/placement-replay.md,
section 4): the figures the replay of that part of its recorded runs gives at the placer of the
change that wrote them. A change that moves them past their tolerance writes the figures its run
prints here, and says in its pull request why they moved."
    )
}

/// Replays `part` of `file` under `settings` and holds it to `baseline`, failing with every
/// failure, the report and the figures as a baseline writes them. When it passes, it writes the
/// report and the host-seconds above capacity by run ([`super::by_job`]) to the process's
/// standard output itself, past the test harness's capture of `println!`, so that the output of
/// the build of `//crates/js-cpu-replay:test`, which is the test binary's own, keeps them.
pub(crate) fn gate_part(
    part: &str,
    (file, window, settings): (&[u8], (u64, u64), Settings),
    baseline: &str,
) {
    let report = replay(&recorded(file, window), settings);
    let failures = gate::judge(&report, &gate::parse(baseline).unwrap());
    assert!(
        failures.is_empty(),
        "the placement replay gate failed for the {part}:\n{}\n\n{report}\nthe figures, as the \
         baseline writes them:\n{}",
        failures.join("\n"),
        gate::write(&report, &baseline_comment(part))
    );
    let text = format!("the {part}:\n{report}\n{}", report.by_job);
    std::io::Write::write_all(&mut std::io::stdout().lock(), text.as_bytes()).unwrap();
}
