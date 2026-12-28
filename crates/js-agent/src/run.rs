//! The loop around a [`Session`]: tick, log, wait, and when the wait is cut short by a
//! stop request, drain and end.
//!
//! # The drain
//!
//! A stop request (SIGTERM or SIGINT) ends a session with no jobs with one heartbeat of
//! the phase `draining`, so the server leases the host no more.
//!
//! A session with jobs drains like this: the worker takes no new job from then on; the
//! next heartbeat says `draining` at once (the server then sends no start and books
//! nothing more on the host) and carries what the worker holds; the loop goes on
//! heartbeating, every interval, while a run or a result the server has not acknowledged
//! is left, so the results of jobs that end reach the server and are acknowledged. A run whose
//! post-job checks found the taint (`Blocked`) is not waited for: it has no container, and it
//! leaves only when the taint clears, which no wait brings about (see [`drain_waits`]). When
//! [`Drain::wait`] has passed it asks the worker to stop what still runs, and keeps
//! heartbeating for [`Drain::settle`] more. It ends, with status 0, when a heartbeat that
//! listed nothing has been sent, when that time has passed, or at a second stop request.
//! What is left then is not dropped: a run whose container still exists is adopted by the
//! next process of the agent, which lists it first, and its result is sent from there.
//!
//! A stop request that finds the drain bound file in the state root (the update hook writes it
//! before it stops an agent whose update drains the host, see
//! [`crate::lifecycle::drain_bound`]), in a session given the state root to look in
//! ([`Session::with_handover`]), drains the same way with a shorter wait: the runs are stopped
//! once the file's bound has passed, or [`Drain::wait`] when that is shorter. A file that is
//! there but not of its form changes nothing, and the log says why.
//!
//! # The handover
//!
//! A stop request that finds the handover file in the state root (the update hook writes it
//! before it stops the agent to restart it on another release, see
//! [`crate::lifecycle::handover`]) does not drain, in a session given the state root to look
//! in ([`Session::with_handover`]): the worker takes no new job and the next heartbeat says
//! `draining` at once, as in a drain; then, after each heartbeat, the worker is asked to park
//! ([`Worker::park`](crate::Worker::park)), which it does only once no start, no stop and no
//! finished job's cleanup is under way, and no VM run runs. Parked, it does nothing more, and
//! the loop ends with status 0, every run left as it is for the next process to adopt and
//! every result not yet acknowledged kept in the state root for it to send. Nothing is stopped
//! and no result is waited for, except a VM run's: the next process does not adopt a VM but
//! destroys it at its start, so the hand-over waits for every VM run to end (by itself, or at
//! its wall-time limit, which the worker still enforces) and heartbeats meanwhile, so the
//! run's result reaches the server. A request that asks for the VM runs to be stopped
//! ([`Handover::AskedStoppingVms`]) has each stopped as soon as it runs instead (`killed`,
//! detail `host-stop`: the server ends it lost and runs it again), and [`Drain::wait`] is then
//! counted from the start of the hand-over. When [`Drain::wait`] passes before the worker parks
//! with no VM run left (counted from when the last one ended), or at a second stop request, the
//! loop ends all the same and says so: what was under way is then the next process's, as
//! after a crash. A file that is there but not of its form is not a request:
//! the stop drains, and the log says why. However a handover or a drain of a session with jobs
//! ended, the session's agent process id is then left in the state root, and the next process
//! says hello as it, so the server takes that hello at once instead of refusing it `host-live`
//! until the grace of this session runs out (see [`crate::lifecycle::handover`]).
//!
//! # The handover in place
//!
//! A replace request (SIGHUP to the main process, which the update hook sends after it wrote the
//! handover file, instead of stopping the unit) hands over the same way, in a session given the
//! state root and holding jobs, when the handover file is there and of its form. The loop does
//! what a stop does with that file (see the handover above) and ends with [`Exit::Replaced`]
//! instead of [`Exit::Stopped`]: the program then runs again in the same process (see
//! `crate::in_place`), so systemd sees no stop and starts nothing, and the next process of the
//! agent adopts the runs as after any handover. A stop request during that hand-over ends it
//! with [`Exit::Stopped`]: a stop wins, the process exits and nothing is run again; so does one
//! that comes after the loop ended and before the exec ([`Sleeper::ready_to_run_again`], which
//! also gives SIGTERM and SIGINT their default action and ignores SIGHUP until the next program
//! installs its handlers). Another
//! replace request during it is ignored. A replace request with no handover file, or one that
//! is not of its form, or in a session with no jobs, is ignored with a line that says why, and
//! the loop goes on as before; one during a drain is ignored too.
//!
//! # The other ends
//!
//! The agent never leaves a container without somebody to enforce its wall limit if it can
//! help it:
//!
//! - **The server refuses the host for good** ([`Exit::Fatal`]: a refusal only the operator
//!   can resolve, such as a revoked token; see [`Session`] for the list): no heartbeat can be
//!   sent, so there is no drain. The runs are handed over as at a stop that found the
//!   handover file (above), but with no heartbeat: the worker is closed, so it takes no new
//!   job, and asked to park, once and then again after each wait of `PARK_WAIT`, until it parks,
//!   [`Drain::wait`] has passed (counted as those waits) or a stop request comes. Nothing is
//!   stopped: the loop ends, the exit status is the refusal's (2), and every run is left as
//!   it is with every result not yet acknowledged kept in the state root. The supervisor
//!   starts the agent again (`Restart=always`); the next process adopts the runs as after an
//!   update, lists them in its first hello and sends their results once the server takes
//!   it again. The worker takes a step before it answers each park, so a run past its wall
//!   limit is stopped first: a refusal that lasts, which restarts the agent again and again
//!   and has each process park at once, still ends every run at its wall limit, give or take
//!   the supervisor's restart delay. This is the end of every agent that runs jobs, since
//!   jobs need a state root.
//!   A session given no state root to hand over in ([`Session::with_handover`] with `None`)
//!   cannot leave its runs to anybody, so it stops them instead: the worker is closed, asked to
//!   stop every run, and waited for until none runs or the worker has ended, for the stop
//!   grace and a minute; what it did not stop is stopped through the runtime directly, as
//!   below. The results of those stopped runs are not sent and may be lost.
//! - **The job worker is gone or stalled** ([`Exit::Failed`]): the worker cannot be asked,
//!   so the agent makes a runtime of its own, lists its containers by their label and stops
//!   them, each call bounded by the runner's limit and the stop grace, the whole bounded to
//!   ten minutes (or the stop grace and a minute, when that is longer); the worker is
//!   closed first, so a worker that wakes from a stall starts nothing more. A container that could not be stopped is named in the log. The agent then relies
//!   on its supervisor (for example systemd `Restart=`) to start a new process, which
//!   adopts what still exists.
//! - Without `--container-bin` there is no worker and both ends are as they were.

use std::io::Write;
use std::time::Duration;

use crate::hold_cordon::Keeper;
use crate::lifecycle::drain_bound::DrainBound;
use crate::lifecycle::handover::Handover;
use crate::session::{Drain, Fatal, Note, Session, Step};
use crate::worker::{Parked, Snapshot};

/// The longest a handover waits for the worker's answer to a park before it heartbeats again
/// and asks later: a worker inside a slow runtime call holds neither the heartbeats nor the
/// handover's bound.
const PARK_WAIT: Duration = Duration::from_secs(5);

/// How a wait ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wake {
    /// The time passed.
    Elapsed,
    /// The process was asked to stop (SIGTERM or SIGINT).
    Stop,
    /// The process was asked to hand its runs over and run its program again in place
    /// (SIGHUP). A stop request comes before it.
    Replace,
    /// The bell rang: the job worker has news for the server ([`Sleeper::sleep_or_bell`]).
    Bell,
}

/// Lets time pass, and tells the loop when the process is asked to stop. The real one
/// waits on the signal thread's channel; a test counts the waits and decides when to stop.
pub trait Sleeper {
    /// Waits `duration`, or until a stop request arrives, whichever is first. A stop
    /// request that arrived earlier ends the wait at once.
    fn sleep(&mut self, duration: Duration) -> Wake;

    /// [`Sleeper::sleep`], also ended by the bell ([`Wake::Bell`]): rung since the last
    /// wait that it ended, it ends this one at once. A stop request comes before the bell.
    /// The default has no bell and only sleeps.
    fn sleep_or_bell(&mut self, duration: Duration) -> Wake {
        self.sleep(duration)
    }

    /// Readies the process to run its program again in place ([`crate::in_place`]) after the
    /// loop ended [`Exit::Replaced`], and says whether it may: `false` when a stop request came
    /// in the meantime, which then wins (the process exits, its runs handed over). The default,
    /// a test's sleeper, readies nothing and finds no stop.
    fn ready_to_run_again(&mut self) -> bool {
        true
    }

    /// The bell [`Sleeper::sleep_or_bell`] wakes on, for the job worker to ring; none for a
    /// sleeper without one (the default).
    fn bell(&self) -> Option<crate::lifecycle::Wake> {
        None
    }
}

/// How the loop ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Exit {
    /// A stop request: the host announced that it drains.
    Stopped,
    /// A replace request handed the runs over: the program runs again in this process.
    Replaced,
    /// The server refused the host for good.
    Fatal(Fatal),
    /// The agent cannot go on: its job worker is gone.
    Failed(String),
}

/// Runs `session` until the server refuses the host for good or `sleeper` reports a stop.
/// Every note, and every line the session's worker wants printed (and the changes of its
/// health verdict, with `--health-listen`), goes to `log` as one line.
pub fn drive(session: &mut Session<'_>, sleeper: &mut dyn Sleeper, log: &mut dyn Write) -> Exit {
    drive_holding(session, sleeper, log, None)
}

/// [`drive`], stepping `keeper` (the cordon of a held host, see [`crate::hold_cordon`]) after
/// each exchange and before its wait, and telling it when the exchange was an accepted
/// hello. The keeper's lines go to `log` too.
pub fn drive_holding(
    session: &mut Session<'_>,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
    mut keeper: Option<&mut Keeper<'_>>,
) -> Exit {
    loop {
        let step = session.tick();
        print(session, log);
        match step {
            Step::Fatal(fatal) => return refused(session, fatal, sleeper, log),
            Step::Failed(why) => return failed(session, why, log),
            Step::Wait { after, note } => {
                note.iter().for_each(|note| {
                    let _ = writeln!(log, "js-agent: {note}; next in {}ms", after.as_millis());
                });
                let hello = matches!(note, Some(Note::Registered { .. }));
                let held = keeper.as_deref_mut().map(|keeper| keeper.step(hello));
                held.into_iter().flatten().for_each(|line| {
                    let _ = writeln!(log, "js-agent: {line}");
                });
                // The wait after an accepted heartbeat ends early when the worker has news
                // for the server (a job that runs, or ended); no other wait does.
                let woken = match session.beats_on_news() {
                    true => sleeper.sleep_or_bell(after),
                    false => sleeper.sleep(after),
                };
                match woken {
                    Wake::Stop => return stop(session, sleeper, log),
                    Wake::Replace => {
                        if let Some(exit) = replace(session, sleeper, log) {
                            return exit;
                        }
                    }
                    Wake::Elapsed | Wake::Bell => {}
                }
            }
        }
    }
}

/// The end after a refusal for good: the runs are left to the next process when it can adopt
/// them, and stopped first when it cannot, see the module documentation.
fn refused(
    session: &mut Session<'_>,
    fatal: Fatal,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
) -> Exit {
    match session.drain_plan().filter(|_| session.adoptable()) {
        Some(plan) => leave_to_next(session, plan, sleeper, log),
        None => session.wind_down_jobs().iter().for_each(|line| {
            let _ = writeln!(log, "js-agent: {line}");
        }),
    }
    print(session, log);
    Exit::Fatal(fatal)
}

/// The runs after a refusal for good, when the next process can adopt them: the worker takes
/// no new job and is asked to park, as in a handover but with no heartbeat (the server would
/// refuse it), until it parks or [`Drain::wait`] has passed, counted as the waits between the
/// asks, or a stop request comes. Nothing is stopped.
fn leave_to_next(
    session: &mut Session<'_>,
    plan: Drain,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
) {
    session.begin_drain();
    let _ = writeln!(
        log,
        "js-agent: the server refused the agent for good: no new job is taken, and the runs \
         are left running to the next process once no start, stop or check is under way"
    );
    let mut waited = Duration::ZERO;
    loop {
        let answer = session.park_jobs(PARK_WAIT);
        if !matches!(answer, Some(Parked::Busy | Parked::Holding)) {
            let _ = writeln!(
                log,
                "js-agent: handed over: every run is left as it is to the next process"
            );
            return;
        }
        waited = waited.saturating_add(PARK_WAIT);
        let stopped = waited < plan.wait && sleeper.sleep(PARK_WAIT) == Wake::Stop;
        if waited >= plan.wait || stopped {
            let _ = writeln!(log, "js-agent: {}", left_under_way(answer));
            return;
        }
    }
}

/// The line of a hand-over that ends with the worker not parked, its last answer `answer`.
fn left_under_way(answer: Option<Parked>) -> &'static str {
    match answer {
        Some(Parked::Holding) => {
            "handing over: a VM run still runs; the next process cannot adopt it, and \
             destroys it at its start"
        }
        _ => {
            "handing over: a start, a stop or a check is still under way and is left to the \
             next process"
        }
    }
}

/// The end after the worker's end: the containers are stopped without the worker, see the
/// module documentation.
fn failed(session: &Session<'_>, why: String, log: &mut dyn Write) -> Exit {
    session.rescue_jobs().iter().for_each(|line| {
        let _ = writeln!(log, "js-agent: {line}");
    });
    Exit::Failed(why)
}

/// The lines the session wants printed: its worker's, and the changes of the health verdict.
fn print(session: &Session<'_>, log: &mut dyn Write) {
    session.job_lines().iter().for_each(|line| {
        let _ = writeln!(log, "js-agent: {line}");
    });
}

/// The end after a stop request.
fn stop(session: &mut Session<'_>, sleeper: &mut dyn Sleeper, log: &mut dyn Write) -> Exit {
    match session.drain_plan() {
        Some(plan) => match session.handover() {
            Handover::Asked => {
                hand_over(session, plan, sleeper, log, (Ends::Stopped, VmRuns::Wait))
            }
            Handover::AskedStoppingVms => {
                hand_over(session, plan, sleeper, log, (Ends::Stopped, VmRuns::Stop))
            }
            Handover::Absent => {
                let plan = bounded(session, plan, log);
                let exit = drain_jobs(session, plan, sleeper, log);
                leaving(session, log, exit)
            }
            Handover::Refused(why) => {
                let _ = writeln!(
                    log,
                    "js-agent: the handover file is not used ({why}): the agent drains"
                );
                let plan = bounded(session, plan, log);
                let exit = drain_jobs(session, plan, sleeper, log);
                leaving(session, log, exit)
            }
        },
        None => {
            session.drain().iter().for_each(|note| {
                let _ = writeln!(log, "js-agent: {note}");
            });
            Exit::Stopped
        }
    }
}

/// The drain `plan` of a stop, with the bound of an update's drain when the state root holds a
/// request for one (see [`crate::lifecycle::drain_bound`]): the runs still running are stopped
/// once it has passed, or once [`Drain::wait`] has when that is shorter. A file that is not of
/// its form changes nothing, and the log says why.
fn bounded(session: &Session<'_>, plan: Drain, log: &mut dyn Write) -> Drain {
    match session.drain_bound() {
        DrainBound::Absent => plan,
        DrainBound::Asked(bound) => {
            let wait = plan.wait.min(bound);
            let _ = writeln!(
                log,
                "js-agent: an update drains the agent: the runs still running after {} s are \
                 stopped (killed, host-stop) and the server runs them again",
                wait.as_secs()
            );
            Drain { wait, ..plan }
        }
        DrainBound::Refused(why) => {
            let _ = writeln!(
                log,
                "js-agent: the drain bound file is not used ({why}): the runs still running \
                 after the drain wait of {} s are stopped",
                plan.wait.as_secs()
            );
            plan
        }
    }
}

/// The end after a replace request, see the module documentation: `None` when it is ignored
/// and the loop goes on, with the line that says why.
fn replace(
    session: &mut Session<'_>,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
) -> Option<Exit> {
    let Some(plan) = session.drain_plan() else {
        let _ = writeln!(
            log,
            "js-agent: a replace request is ignored: the agent has no jobs"
        );
        return None;
    };
    match session.handover() {
        Handover::Asked => {
            let how = (Ends::Replaced, VmRuns::Wait);
            Some(hand_over(session, plan, sleeper, log, how))
        }
        Handover::AskedStoppingVms => {
            let how = (Ends::Replaced, VmRuns::Stop);
            Some(hand_over(session, plan, sleeper, log, how))
        }
        Handover::Absent => {
            let _ = writeln!(
                log,
                "js-agent: a replace request is ignored: there is no handover file"
            );
            None
        }
        Handover::Refused(why) => {
            let _ = writeln!(
                log,
                "js-agent: a replace request is ignored: the handover file is not used ({why})"
            );
            None
        }
    }
}

/// What a handover ends with once the worker parked or the wait passed.
#[derive(Debug, Clone, Copy)]
enum Ends {
    /// After a stop request: [`Exit::Stopped`].
    Stopped,
    /// After a replace request: [`Exit::Replaced`].
    Replaced,
}

impl Ends {
    fn exit(self) -> Exit {
        match self {
            Self::Stopped => Exit::Stopped,
            Self::Replaced => Exit::Replaced,
        }
    }
}

/// What a handover does with the VM runs, which the next process does not adopt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum VmRuns {
    /// It waits until each has ended, however long that takes.
    Wait,
    /// It stops them, and the server runs them again.
    Stop,
}

impl VmRuns {
    /// The line that says so, the first time one holds the handover.
    fn line(self) -> &'static str {
        match self {
            Self::Wait => {
                "handing over: a VM run is waited for until it ends, however long that takes: \
                 the next process cannot adopt it"
            }
            Self::Stop => {
                "handing over: the VM runs are stopped (killed, host-stop) and the server runs \
                 them again: the next process cannot adopt them"
            }
        }
    }
}

/// The drain of a session with jobs, see the module documentation. Time passes only in
/// `sleeper`, and is counted as the waits asked for.
fn drain_jobs(
    session: &mut Session<'_>,
    plan: Drain,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
) -> Exit {
    session.begin_drain();
    let end = plan.wait.saturating_add(plan.settle);
    let mut waited = Duration::ZERO;
    loop {
        // What this heartbeat lists is what the server then believes: the drain is done
        // when a heartbeat that listed nothing has been sent.
        let idle = !session.drain_left();
        let after = match beat(session, sleeper, log) {
            Ok(after) => after,
            Err(exit) => return exit,
        };
        waited = waited.saturating_add(after);
        if idle || waited >= end {
            return leave(session, log);
        }
        if waited >= plan.wait {
            session.stop_jobs();
        }
        if sleeper.sleep(after) == Wake::Stop {
            return leave(session, log);
        }
    }
}

/// The handover of a session with jobs, see the module documentation, and then the session's
/// agent process id left for the next process ([`leaving`]).
fn hand_over(
    session: &mut Session<'_>,
    plan: Drain,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
    how: (Ends, VmRuns),
) -> Exit {
    let exit = hand_runs_over(session, plan, sleeper, log, how);
    leaving(session, log, exit)
}

/// The end `exit` of a session with jobs at a stop or replace request, a handover or a drain,
/// once the session's agent process id is left in the state root for the next process, which
/// says hello as it: the process ends after either however it ended. A process file that
/// cannot be written is named in a warning, and the next process waits out the server's grace
/// as it would without.
fn leaving(session: &Session<'_>, log: &mut dyn Write, exit: Exit) -> Exit {
    if let Err(why) = session.leave_process() {
        let _ = writeln!(
            log,
            "js-agent: warning: the agent process id cannot be left to the next process ({why}): \
             its hello waits out the server's grace for this session"
        );
    }
    exit
}

/// The handover of the runs, see the module documentation, which does with the VM runs what
/// `vms` says; it ends with `ends`, except that a stop request during it ends it with
/// [`Exit::Stopped`]. Time passes only in `sleeper`, and is counted as the waits asked for; a
/// replace request during it is ignored and ends the wait it came in, so the next heartbeat is sent
/// at once.
fn hand_runs_over(
    session: &mut Session<'_>,
    plan: Drain,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
    (ends, vms): (Ends, VmRuns),
) -> Exit {
    session.begin_drain();
    let _ = writeln!(
        log,
        "js-agent: handing over: no new job is taken, and the runs are left to the next \
         process once no start, stop or check is under way"
    );
    let mut waited = Duration::ZERO;
    let mut told_holding = false;
    loop {
        let after = match beat(session, sleeper, log) {
            Ok(after) => after,
            Err(exit) => return exit,
        };
        // Asked after the heartbeat, so the worker has the reply's stops and acknowledgements
        // before it looks.
        let answer = match vms {
            VmRuns::Wait => session.park_jobs(PARK_WAIT),
            VmRuns::Stop => session.park_jobs_stopping_vms(PARK_WAIT),
        };
        let holding = answer == Some(Parked::Holding);
        if !holding && answer != Some(Parked::Busy) {
            let _ = writeln!(
                log,
                "js-agent: handed over: every run is left as it is to the next process"
            );
            return ends.exit();
        }
        if holding && !told_holding {
            told_holding = true;
            let _ = writeln!(log, "js-agent: {}", vms.line());
        }
        // A VM run that is waited for holds the hand-over past its wait, which counts again from
        // when none runs (its cleanup is then under way): only a stop request ends it while one
        // runs. One that is stopped does not: its stop counts as any other's.
        let held = holding && vms == VmRuns::Wait;
        waited = match held {
            true => Duration::ZERO,
            false => waited.saturating_add(after),
        };
        let stopped = (held || waited < plan.wait) && sleeper.sleep(after) == Wake::Stop;
        if (!held && waited >= plan.wait) || stopped {
            let _ = writeln!(log, "js-agent: {}", left_under_way(answer));
            return if stopped { Exit::Stopped } else { ends.exit() };
        }
    }
}

/// One heartbeat of a drain or a handover, and the lines it makes: the wait it asks for, or the
/// end a refusal for good or the end of the worker makes (see the module documentation).
fn beat(
    session: &mut Session<'_>,
    sleeper: &mut dyn Sleeper,
    log: &mut dyn Write,
) -> Result<Duration, Exit> {
    let step = session.tick();
    print(session, log);
    match step {
        Step::Fatal(fatal) => Err(refused(session, fatal, sleeper, log)),
        Step::Failed(why) => Err(failed(session, why, log)),
        Step::Wait { after, note } => {
            note.iter().for_each(|note| {
                let _ = writeln!(log, "js-agent: {note}");
            });
            Ok(after)
        }
    }
}

/// The end of a drain, with a line when something is left.
fn leave(session: &Session<'_>, log: &mut dyn Write) -> Exit {
    if session.drain_left() {
        let _ = writeln!(
            log,
            "js-agent: draining: a run or a result is left; the next start adopts what \
             still exists"
        );
    } else if session.jobs_left() {
        let _ = writeln!(
            log,
            "js-agent: draining: only the runs whose checks found the taint are left; they \
             leave with the taint, which the next start reads from the marker again"
        );
    }
    Exit::Stopped
}

/// Whether a drain waits on what `snapshot` holds: a job that is not `Blocked`
/// ([`Snapshot::blocked`]), a job's result or a retired job id the server has not
/// acknowledged. A `Blocked` job's container and scratch directory are gone and it leaves
/// only when the taint clears, which no wait of the drain brings about: a tainted agent that
/// holds nothing else leaves at once instead of heartbeating `draining` for the whole
/// `--drain-wait`.
pub(crate) fn drain_waits(snapshot: &Snapshot) -> bool {
    let waits = |id: &String| !snapshot.blocked.contains(id);
    let job = snapshot
        .jobs
        .iter()
        .any(|job| job.result.is_some() || waits(&job.job_id));
    job || !snapshot.retired_jobs.is_empty()
}

#[cfg(test)]
#[path = "run_tests.rs"]
mod tests;
