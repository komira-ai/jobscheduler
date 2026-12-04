//! `placer`: the server is taught four classes through ended runs, then given three bursts, each
//! more than the hosts hold at once, and every placement of a burst's jobs is judged as its start
//! reaches the stand-in agent (the bounds of `js_server_blackbox::ledger`), the server's own
//! fullest booked CPU slot of each host with them while the heavy-tail burst is placed.
//!
//! It passes when no placement broke a bound, every job of each burst ended successfully, and at
//! least one reading of the server's queue during each burst showed a job waiting (the burst
//! loaded the hosts past what they hold, so the server chose what waits).

use std::time::Duration;

use js_server_blackbox::profile::{
    COMPILE_TEACH, Class, JobName, LINK_CHUNK, LINK_TEACH, Phase, SMALL_TEACH, YOUNG_TEACH,
};
use js_server_blackbox::scrape::{JOBS, value};

use crate::host::watch;
use crate::rig::Rig;

/// How long the teaching of one chunk may take to end.
const TEACH_WITHIN: Duration = Duration::from_secs(600);

/// How long one burst may take to end.
const BURST_WITHIN: Duration = Duration::from_secs(1200);

/// The jobs `range` of `class` in `phase`.
fn jobs(class: Class, phase: Phase, range: std::ops::Range<u32>) -> Vec<JobName> {
    range.map(|i| JobName::new(class, phase, i)).collect()
}

/// Runs the scenario.
pub fn run(rig: &mut Rig) -> Result<(), String> {
    let mut first = jobs(Class::Compile, Phase::Teach, 0..COMPILE_TEACH);
    first.extend(jobs(Class::Link, Phase::Teach, 0..LINK_CHUNK));
    first.extend(jobs(Class::Small, Phase::Teach, 0..SMALL_TEACH));
    first.extend(jobs(Class::Young, Phase::Teach, 0..YOUNG_TEACH));
    teach(rig, &first, "the first teaching")?;
    let mut from = LINK_CHUNK;
    while from < LINK_TEACH {
        let chunk = jobs(Class::Link, Phase::Teach, from..from + LINK_CHUNK);
        teach(
            rig,
            &chunk,
            &format!("the bimodal class's teaching from run {from}"),
        )?;
        from += LINK_CHUNK;
    }
    let small = |range| jobs(Class::Small, Phase::Burst, range);
    let mut heavy_tail = jobs(Class::Compile, Phase::Burst, 0..42);
    heavy_tail.extend(small(0..10));
    burst(rig, "the heavy-tail burst", &heavy_tail)?;
    let mut bimodal = jobs(Class::Link, Phase::Burst, 0..30);
    bimodal.extend(small(10..20));
    burst(rig, "the bimodal burst", &bimodal)?;
    let mut young = jobs(Class::Young, Phase::Burst, 0..15);
    young.extend(small(20..30));
    burst(rig, "the young class's burst", &young)?;
    let judged = rig.board.state().ledger.judged();
    let submitted = (heavy_tail.len() + bimodal.len() + young.len()) as u64;
    println!("placer: {judged} placements of {submitted} burst jobs judged, none past a bound");
    Ok(())
}

/// Submits the teaching runs `names` and waits for them to end successfully.
fn teach(rig: &Rig, names: &[JobName], what: &str) -> Result<(), String> {
    rig.submit(names, None)?;
    rig.wait_ended(names, TEACH_WITHIN, what)?;
    rig.gateway.all_succeeded(names)
}

/// Submits the burst `names`, judges every placement of it until each of its jobs ended, and
/// holds it to ending successfully with a job seen waiting in the server's queue.
fn burst(rig: &Rig, what: &str, names: &[JobName]) -> Result<(), String> {
    rig.submit(names, None)?;
    let ids: Vec<String> = names.iter().map(JobName::id).collect();
    let mut most_queued = 0.0f64;
    watch(|w| {
        w.hold_until(BURST_WITHIN, &mut || {
            rig.board.breach()?;
            let text = rig.server.metrics()?;
            let queued = value(&text, JOBS, &[("state", "queued")]).unwrap_or(0.0);
            most_queued = most_queued.max(queued);
            let state = rig.board.state();
            Ok(ids.iter().all(|id| state.ended.contains(id)))
        })
    })
    .kept(&format!(
        "{what}, every placement within its bounds until every job ended"
    ))?;
    if most_queued < 1.0 {
        return Err(format!(
            "{what}: no reading of {JOBS}{{state=\"queued\"}} showed a job waiting, so the burst did not load the hosts past what they hold"
        ));
    }
    rig.gateway.all_succeeded(names)?;
    println!("placer: {what} ended, {most_queued} jobs waiting at most");
    Ok(())
}
