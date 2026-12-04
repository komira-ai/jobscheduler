//! `restart`: the store's history is filled past 16,384 ended runs, with classes of 12 runs each
//! among them (each a curve), the server is read (`js_curve_classes{state="curve"}` and the
//! booking of a probe of one of those classes), stopped with SIGTERM and started again over the
//! same store while jobs keep being submitted, and read the same way at its first readiness.
//!
//! It passes when the two readings are equal (`js_server_blackbox::kept_across`) and every job
//! submitted across the restart ended successfully.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use js_server_blackbox::profile::{Class, GIB, JobName, Phase};
use js_server_blackbox::scrape::{CURVE_CLASSES, value};
use js_server_blackbox::{Booked, Reading, kept_across};

use crate::host::watch;
use crate::jobs::Gateway;
use crate::rig::{READY_WITHIN, Rig};

/// The filler runs before the kept classes' runs, the oldest of the history.
const FILL_BEFORE: u32 = 6_000;

/// The filler runs after them, so the newest runs of the history are all filler, and the history
/// holds more than 16,384 runs.
const FILL_AFTER: u32 = 11_000;

/// How many filler jobs are submitted at once: few enough that no host holds more than its
/// stand-in's heartbeat can list.
const WAVE: u32 = 300;

/// The classes a restart must keep the curves of, and the runs each has.
const KEPT: std::ops::RangeInclusive<u8> = 1..=6;

/// The runs of each kept class.
const KEPT_RUNS: u32 = 12;

/// What each filler and steady job is booked: a quarter core and 1 GiB.
const SMALL_NEEDS: (u64, u64) = (250, GIB);

/// How long a wave, or the kept classes' runs, may take to end.
const WAVE_WITHIN: Duration = Duration::from_secs(900);

/// How long a probe may take to be started.
const PROBE_WITHIN: Duration = Duration::from_secs(120);

/// How long the steady jobs may take to end once their submission stopped.
const STEADY_WITHIN: Duration = Duration::from_secs(300);

/// How many steady jobs end before the first reading, so their class is a curve on both sides.
const STEADY_BEFORE: u32 = 4;

/// Runs the scenario.
pub fn run(rig: &mut Rig) -> Result<(), String> {
    fill(rig, 0, FILL_BEFORE)?;
    let kept: Vec<JobName> = KEPT
        .flat_map(|n| (0..KEPT_RUNS).map(move |i| JobName::new(Class::Kept(n), Phase::Teach, i)))
        .collect();
    rig.submit(&kept, None)?;
    rig.wait_ended(&kept, WAVE_WITHIN, "the kept classes' runs")?;
    rig.gateway.all_succeeded(&kept)?;
    fill(rig, FILL_BEFORE, FILL_BEFORE + FILL_AFTER)?;
    let steady = Steady::start(rig.gateway.clone());
    let first_steady: Vec<JobName> = (0..STEADY_BEFORE)
        .map(|i| JobName::new(Class::Steady, Phase::Run, i))
        .collect();
    rig.wait_ended(&first_steady, WAVE_WITHIN, "the first steady jobs")?;
    let before = reading(rig, 0, None)?;
    rig.server.stop()?;
    rig.server.start_again();
    rig.server.wait_ready(READY_WITHIN)?;
    let curves_now = curve_classes(&rig.server.metrics()?)?;
    let after = reading(rig, 1, Some(curves_now))?;
    println!("restart: before {before:?}, at the first readiness after {after:?}");
    let kept_result = kept_across(before, after);
    let submitted = steady.stop();
    rig.wait_ended(
        &submitted,
        STEADY_WITHIN,
        "the jobs submitted across the restart",
    )?;
    rig.gateway.all_succeeded(&submitted)?;
    kept_result?;
    println!(
        "restart: {} jobs submitted across the restart ended successfully",
        submitted.len()
    );
    Ok(())
}

/// Runs the filler jobs `from..to`, a wave at a time.
fn fill(rig: &Rig, from: u32, to: u32) -> Result<(), String> {
    let mut at = from;
    while at < to {
        let end = (at + WAVE).min(to);
        let wave: Vec<JobName> = (at..end)
            .map(|i| JobName::new(Class::Filler, Phase::Run, i))
            .collect();
        rig.submit(&wave, Some(SMALL_NEEDS))?;
        rig.wait_ended(
            &wave,
            WAVE_WITHIN,
            &format!("the filler jobs {at} to {end}"),
        )?;
        at = end;
    }
    Ok(())
}

/// The reading of the server: the classes it books a curve (`curves`, or read now) and the
/// booking of the probe `index` of the first kept class.
fn reading(rig: &Rig, index: u32, curves: Option<u64>) -> Result<Reading, String> {
    let curve_classes = match curves {
        Some(n) => n,
        None => curve_classes(&rig.server.metrics()?)?,
    };
    let probe = JobName::new(Class::Kept(1), Phase::Probe, index);
    rig.gateway.submit(&probe, None)?;
    let id = probe.id();
    let mut booked: Option<Booked> = None;
    watch(|w| {
        w.hold_until(PROBE_WITHIN, &mut || {
            booked = rig.board.state().booked.get(&id).copied();
            Ok(booked.is_some())
        })
    })
    .kept(&format!("the start of {id}"))?;
    let booking = booked.ok_or_else(|| format!("{id} was not started"))?;
    Ok(Reading {
        curve_classes,
        booking,
    })
}

/// `js_curve_classes{state="curve"}` in `text`.
fn curve_classes(text: &str) -> Result<u64, String> {
    value(text, CURVE_CLASSES, &[("state", "curve")])
        .map(|v| v as u64)
        .ok_or_else(|| format!("the server writes no {CURVE_CLASSES}{{state=\"curve\"}}"))
}

/// The jobs submitted while the server is read, stopped and started again: one each
/// [`STEADY_EVERY`], each submit tried again until the service takes it (it does not while the
/// server is stopped).
struct Steady {
    stop: Arc<AtomicBool>,
    thread: std::thread::JoinHandle<Vec<JobName>>,
}

/// How often a steady job is submitted.
const STEADY_EVERY: Duration = Duration::from_millis(500);

impl Steady {
    fn start(gateway: Gateway) -> Steady {
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = Arc::clone(&stop);
        let thread = std::thread::spawn(move || {
            let mut submitted = Vec::new();
            let mut next = 0;
            while !stopping.load(Ordering::SeqCst) {
                let name = JobName::new(Class::Steady, Phase::Run, next);
                if gateway.submit(&name, Some(SMALL_NEEDS)).is_ok() {
                    submitted.push(name);
                    next += 1;
                }
                std::thread::sleep(STEADY_EVERY);
            }
            submitted
        });
        Steady { stop, thread }
    }

    /// Stops the submissions: the jobs the service took.
    fn stop(self) -> Vec<JobName> {
        self.stop.store(true, Ordering::SeqCst);
        self.thread.join().unwrap_or_default()
    }
}
