//! `recorded`: the server is taught the classes of a part of the farm's recorded runs through
//! their own recorded runs (`js_server_blackbox::recorded`), in waves in the order they ended,
//! each held for no time; then the part opens, every run that arrived in it is submitted at its
//! recorded time after the opening, and the stand-ins play each on whichever host the server
//! starts it, holding the memory its recorded series says it holds at its age, until the close.
//!
//! It passes when no stand-in saw a breach (a job the test did not submit, a job started twice
//! at once, a job stopped before its run ended) and, at the close, what each host held second by
//! second stayed within the judge's bounds (`js_server_blackbox::held::judge`): never above its
//! memory and swap together, above its memory for at most half a minute in all, and nine in ten
//! of the runs the farm had started by the close started.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use js_server_blackbox::held::{LIMITS, gib, judge};
use js_server_blackbox::recorded::Plan;

use crate::host::watch;
use crate::rig::Rig;

/// How many teaching runs are submitted at once: the server learns them in about the order they
/// ended on the farm, a wave at a time.
const TEACH_WAVE: usize = 500;

/// How long one wave of teaching runs may take to end.
const WAVE_WITHIN: Duration = Duration::from_secs(300);

/// How many threads submit the part's runs, each every that many runs in arrival order.
const SUBMITTERS: usize = 4;

/// The longest a submitter sleeps before it looks whether the part has been called off.
const NAP: Duration = Duration::from_secs(1);

/// Runs the scenario.
pub fn run(rig: &mut Rig) -> Result<(), String> {
    let plan = rig
        .board
        .plan()
        .ok_or_else(|| "the recorded scenario has no plan to play".to_owned())?;
    for (wave, jobs) in plan.teach.chunks(TEACH_WAVE).enumerate() {
        rig.submit_recorded(jobs)?;
        let ids: Vec<String> = jobs.iter().map(|job| job.id.clone()).collect();
        let what = format!("the teaching runs from {}", wave * TEACH_WAVE);
        rig.wait_ids_ended(&ids, WAVE_WITHIN, &what)?;
    }
    println!(
        "recorded: {} teaching runs ended, {} s in",
        plan.teach.len(),
        rig.board.now_ms() / 1000
    );
    let until_ms = plan.part.close_ms - plan.part.open_ms;
    rig.board.open();
    play(rig, &plan, until_ms)?;
    let state = rig.board.state();
    let held = judge(&plan, &state.placements, until_ms, LIMITS)?;
    for host in &held {
        println!(
            "recorded: {} held at most {}, more than its memory for {} s",
            host.host,
            gib(host.most_bytes),
            host.over_secs
        );
    }
    println!(
        "recorded: {} of the part's {} runs started by its close, the farm {}",
        state.placements.started_by(until_ms),
        plan.play.len(),
        plan.farm_started_by(until_ms)
    );
    Ok(())
}

/// Submits the part's runs at their recorded times after the opening while every stand-in's
/// placement is watched for a breach, until `until_ms` after the opening.
fn play(rig: &Rig, plan: &Plan, until_ms: u64) -> Result<(), String> {
    let called_off = AtomicBool::new(false);
    std::thread::scope(|scope| {
        let submitters: Vec<_> = (0..SUBMITTERS)
            .map(|first| {
                let (rig, called_off) = (&*rig, &called_off);
                scope.spawn(move || {
                    for job in plan.play.iter().skip(first).step_by(SUBMITTERS) {
                        let at = job.at_ms(plan.part);
                        loop {
                            if called_off.load(Ordering::SeqCst) {
                                return Ok(());
                            }
                            let now = rig.board.part_ms();
                            if now >= at {
                                break;
                            }
                            std::thread::sleep(Duration::from_millis(at - now).min(NAP));
                        }
                        rig.gateway.submit_recorded(job)?;
                    }
                    Ok::<(), String>(())
                })
            })
            .collect();
        let watched =
            watch(|w| w.hold(Duration::from_millis(until_ms), &mut || rig.board.breach()))
                .kept("the recorded part, until its close");
        called_off.store(true, Ordering::SeqCst);
        let submitted = submitters.into_iter().try_for_each(|thread| {
            thread
                .join()
                .unwrap_or_else(|_| Err("a submitter panicked".to_owned()))
        });
        watched.map(|_| ())?;
        submitted
    })
}
