//! `restart`: classes of 12 runs each (each a curve) end, then more filler runs than the
//! newest 10,000 a server reads at its start before it loads what the last server kept
//! (komira-ai/jobscheduler#1327), so those classes' runs are older than any such read; the server
//! is read (`js_curve_classes{state="curve"}` and the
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

/// The filler runs after the kept classes' runs: more than the 10,000 newest (ten pages of 1,000
/// freed allocations) a server before komira-ai/jobscheduler#1327 taught itself from at its
/// start, so the kept classes' runs are none of those.
const FILL: u32 = 10_500;

/// The classes a restart must keep the curves of, and the runs each has.
const KEPT: std::ops::RangeInclusive<u8> = 1..=6;

/// The runs of each kept class.
const KEPT_RUNS: u32 = 12;

/// What each filler and steady job is booked: a quarter core and 1 GiB.
const SMALL_NEEDS: (u64, u64) = (250, GIB);

/// How long the kept classes' runs, or the filler runs, may take to end.
const WAVE_WITHIN: Duration = Duration::from_secs(540);

/// How long a probe may take to be started.
const PROBE_WITHIN: Duration = Duration::from_secs(120);

/// How long the steady jobs may take to end once their submission stopped.
const STEADY_WITHIN: Duration = Duration::from_secs(300);

/// How many steady jobs end before the first reading, so their class is a curve on both sides.
const STEADY_BEFORE: u32 = 4;

/// Runs the scenario.
pub fn run(rig: &mut Rig) -> Result<(), String> {
    progress("the server is ready and the stand-ins welcomed");
    let kept: Vec<JobName> = KEPT
        .flat_map(|n| (0..KEPT_RUNS).map(move |i| JobName::new(Class::Kept(n), Phase::Teach, i)))
        .collect();
    rig.submit(&kept, None)?;
    rig.wait_ended(&kept, WAVE_WITHIN, "the kept classes' runs")?;
    rig.gateway.all_succeeded(&kept)?;
    progress("the kept classes' runs ended");
    fill(rig)?;
    let steady = Steady::start(rig.gateway.clone());
    let first_steady: Vec<JobName> = (0..STEADY_BEFORE)
        .map(|i| JobName::new(Class::Steady, Phase::Run, i))
        .collect();
    rig.wait_ended(&first_steady, WAVE_WITHIN, "the first steady jobs")?;
    let before = reading(rig, 0, None)?;
    progress("read before the restart");
    rig.server.stop()?;
    progress("the server exited after SIGTERM");
    rig.server.start_again();
    rig.server.wait_ready(READY_WITHIN)?;
    progress("the restarted server is ready");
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

/// Prints how far the scenario got, and when (the driver's clock, from its first call): a
/// record for the test's output, never a pass condition.
fn progress(what: &str) {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    let start = START.get_or_init(std::time::Instant::now);
    println!("restart: {what}, {} s in", start.elapsed().as_secs());
}

/// Runs the filler jobs, submitted all at once (the server places them as they come), and waits
/// for every one to end.
fn fill(rig: &Rig) -> Result<(), String> {
    let filler: Vec<JobName> = (0..FILL)
        .map(|i| JobName::new(Class::Filler, Phase::Run, i))
        .collect();
    rig.submit(&filler, Some(SMALL_NEEDS))?;
    progress("the filler jobs submitted");
    rig.wait_ended(&filler, WAVE_WITHIN, "the filler jobs")?;
    progress("the filler jobs ended");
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
