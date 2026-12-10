//! The hand-over of the files in place: the agent's unit is not stopped. The hook writes the
//! handover file in the agent's state root and sends the unit's main process SIGHUP; an agent
//! that lists `in-place` on its `stops:` line takes no new job, waits until no start, stop or
//! post-job check is under way, and runs its command line again in the same process. The
//! command line names the flags file and does not hold its words, so the program that runs again
//! reads the files now in place, adopts every run and removes the handover file at its start.
//! The unit stays active, systemd starts nothing, and the host is never out of service: the one
//! hand-over the package update of the agent makes too (see the update hook's `cutover`).
//!
//! An agent with the VM backend on waits for its VM runs to end before it runs again (the
//! program run again would destroy them), so on such a host the hand-over can take as long as
//! the longest VM job left: `cutover` is deferred and tried again while it is under way, never
//! failed for it (see [`Overdue`]).
//!
//! [`way`] says whether it can be made; else the unit is stopped and started, which drains the
//! host. [`hand_over`] makes it and [`resume`] carries on with one a run left begun.

use std::path::{Path, PathBuf};
use std::time::Duration;

use js_update_hook::{Outcome, POLL_SECS, SYSTEMCTL, UnitState};

use crate::lifecycle::StateRoot;
use crate::update_hook::StateView;
use crate::update_hook::step::{EGRESS_WORD, HANDOVER_WORD, IN_PLACE_WORD, Life, life};

use super::super::Done;
use super::super::params::Params;
use super::super::reason::Reason;
use super::{CUTOVER_RETRY_SECS, Env, environment, show, start_and_wait, wait_down, wait_up};

/// The word of an agent whose hand-over waits for every VM run to end instead of leaving it to
/// the program run again, which destroys a VM it finds (see [`crate::lifecycle::handover`]): a
/// host with the VM backend on is handed over in place only to an agent that lists it.
const VM_WORD: &str = "vm-handover";

/// What the hook learns of the agent its unit runs, for a hand-over in place.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RunningAgent {
    /// The words on the `stops:` line of the `--version` of the program the agent runs now (the
    /// one the signal reaches); none when it cannot be run.
    pub running: Vec<String>,
    /// The words on the `stops:` line of the `--version` of the program the signal runs again:
    /// the program its command line names, as that file is now; none when it cannot be run.
    pub next: Vec<String>,
    /// The agent's command line, its flags file read as it is now (the flags the program run
    /// again starts on), runs its jobs on crun: neither `--no-jobs` nor
    /// `--allow-container-engine`.
    pub crun: bool,
    /// Those flags set an egress ceiling (`--egress allow-list` or `open`).
    pub egress: bool,
    /// Those flags turn the VM backend on (`--vm-driver`): the agent may run VM jobs, which
    /// the program run again would not adopt.
    pub vms: bool,
    /// Those flags' `--state-root`.
    pub state_root: Option<PathBuf>,
}

/// How the agent the unit runs is looked at (see [`RunningAgent`]). The error is why it cannot
/// be: the unit has no main process, or its command line cannot be read or parsed.
pub type AgentOf<'a> = dyn Fn(&Params) -> Result<RunningAgent, String> + 'a;

/// The agent's state root, opened, when the agent the unit runs can take the files in place;
/// else why not, in a few words for the detail of the step. The agent must run its jobs on
/// crun, whose runs outlive it, with its state root the one the params name (where the hook
/// writes the request); the program that runs now must list `handover` and `in-place` on its
/// `stops:` line, and the program the signal runs again `in-place`; when the flags now in
/// place set an egress ceiling, both must list `egress-handover`, so the runs' network wiring is
/// left and adopted; and when they turn the VM backend on, the program that runs now must list
/// `vm-handover`: its hand-over waits for every VM run to end, where an older agent's leaves the
/// VM to the program run again, which destroys it at its start.
pub(super) fn way(env: &Env<'_>, params: &Params) -> Result<StateRoot, String> {
    let agent = (env.agent)(params)?;
    if agent.state_root.as_deref() != Some(params.state_root.as_path()) {
        return Err(format!(
            "the agent does not run on the state root {} the params name",
            params.state_root.display()
        ));
    }
    if !agent.crun {
        return Err("the agent does not run its jobs on crun".to_owned());
    }
    let egress = agent.egress.then_some(EGRESS_WORD);
    let _vms = agent.vms.then_some(VM_WORD);
    if let Some(word) = missing(
        &agent.running,
        &[Some(HANDOVER_WORD), Some(IN_PLACE_WORD), egress],
    ) {
        return Err(format!(
            "the running agent does not list `{word}` on its `stops:` line"
        ));
    }
    if let Some(word) = missing(&agent.next, &[Some(IN_PLACE_WORD), egress]) {
        return Err(format!(
            "the program the agent runs again does not list `{word}` on its `stops:` line"
        ));
    }
    StateRoot::open(&params.state_root).map_err(|why| format!("the agent's state root: {why}"))
}

/// The first word of `wanted` that `words` does not hold.
fn missing(words: &[String], wanted: &[Option<&'static str>]) -> Option<&'static str> {
    wanted
        .iter()
        .flatten()
        .copied()
        .find(|word| !words.iter().any(|listed| listed == *word))
}

/// The agent's state root, for a run that finds the hand-over begun.
pub(super) fn reopen(path: &Path) -> Result<StateRoot, Done> {
    StateRoot::open(path).map_err(|why| {
        environment(
            Reason::StopFailed,
            format!(
                "the hand-over in place is begun and the agent's state root cannot be opened: {why}"
            ),
        )
    })
}

/// Makes the hand-over: the request, the signal, and the wait until it is taken (see
/// [`signal`]), for at most `bound_secs`.
pub(super) fn hand_over(
    env: &Env<'_>,
    unit: &str,
    root: &StateRoot,
    bound_secs: u64,
) -> Result<(), Done> {
    request(unit, root)?;
    signal(env, unit, root, (bound_secs, Overdue::Fails))
}

/// Writes the request, the handover file of the agent's state root.
pub(super) fn request(unit: &str, root: &StateRoot) -> Result<(), Done> {
    root.request_handover().map_err(|why| {
        environment(
            Reason::StopFailed,
            format!("cannot ask the agent of {unit} to hand its jobs over in place: {why}"),
        )
    })
}

/// Carries on with a hand-over whose request is written (see [`request`]), for `cutover` with
/// `params`: the signal while the request is there (an agent that has taken it ignores a
/// repeat), else the wait alone, which ends at once with the unit active. A request that cannot
/// be looked at is signalled, and the wait then fails on it. A bound that passes with the
/// request still there, on a host whose flags turn the VM backend on, defers the step (see
/// [`Overdue::Defers`]).
pub(super) fn resume(
    env: &Env<'_>,
    params: &Params,
    root: &StateRoot,
    bound_secs: u64,
) -> Result<(), Done> {
    let (unit, overdue) = (params.unit.as_str(), Overdue::Defers(params));
    if root.handover_pending().unwrap_or(true) {
        signal(env, unit, root, (bound_secs, overdue))
    } else {
        wait_taken(env, unit, root, (bound_secs, overdue))
    }
}

/// How a wait for the agent to take the request ends when its bound passes with the request
/// still there.
#[derive(Clone, Copy)]
enum Overdue<'a> {
    /// The step fails, class environment (`rollback`).
    Fails,
    /// `cutover` with these params: as [`Overdue::Fails`], except when the agent the unit runs
    /// has the VM backend on ([`RunningAgent::vms`]). Its hand-over then waits for every VM run
    /// to end, which may take longer than any bound of the step, and is not stuck: the step is
    /// deferred, [`CUTOVER_RETRY_SECS`] later, with the request left, and a rerun waits again
    /// (or finds it taken).
    Defers(&'a Params),
}

/// Signals the unit's main process with SIGHUP (`systemctl kill --kill-whom=main`), then waits
/// until the agent has taken the request. A signal the unit manager refuses while the unit is
/// active reached no agent that could take it: the step fails, class environment, with the
/// request left, so a rerun signals again. Refused with the unit not active, there was no agent
/// to ask: the wait brings the unit up, and the agent it starts takes the request at its start.
fn signal(
    env: &Env<'_>,
    unit: &str,
    root: &StateRoot,
    bound: (u64, Overdue<'_>),
) -> Result<(), Done> {
    let args = ["kill", "--kill-whom=main", "--signal=SIGHUP", "--", unit];
    if let Err(why) = env.runner.run(SYSTEMCTL, &args) {
        let state = show(env, unit, Reason::StopFailed)?;
        if matches!(life(&state), Life::Up) {
            return Err(environment(
                Reason::StopFailed,
                format!(
                    "cannot signal {unit} to hand its jobs over in place: {why}; the request is \
                     left for it"
                ),
            ));
        }
    }
    wait_taken(env, unit, root, bound)
}

/// Whether the handover file is still there: the agent has not taken the request.
fn pending(unit: &str, root: &StateRoot) -> Result<bool, Done> {
    root.handover_pending().map_err(|why| {
        environment(
            Reason::StopFailed,
            format!(
                "cannot look at the request that the agent of {unit} hands its jobs over: {why}"
            ),
        )
    })
}

/// Waits, for at most `bound_secs`, until the request is gone with the unit active. A unit that
/// is not active (the agent ended instead of running again, or the program run again died) is
/// brought up (see [`bring_up`]). A bound that passes with the request still there ends the
/// step as `overdue` says, the request left for the agent.
fn wait_taken(
    env: &Env<'_>,
    unit: &str,
    root: &StateRoot,
    (bound_secs, overdue): (u64, Overdue<'_>),
) -> Result<(), Done> {
    let began = env.clock.now_ms();
    loop {
        let state = show(env, unit, Reason::StopFailed)?;
        if !matches!(life(&state), Life::Up) {
            return bring_up(env, unit, &state, bound_secs);
        }
        if !pending(unit, root)? {
            return Ok(());
        }
        if env.clock.now_ms().saturating_sub(began) >= bound_secs * 1000 {
            return Err(overdue_ending(env, unit, bound_secs, overdue));
        }
        env.clock.pause(Duration::from_secs(POLL_SECS));
    }
}

/// How a wait whose bound of `bound_secs` passed with the request still there ends (see
/// [`Overdue`]). The agent is looked at again for [`Overdue::Defers`]: one that cannot be
/// looked at is taken as having no VM backend, and the step fails.
fn overdue_ending(env: &Env<'_>, unit: &str, bound_secs: u64, overdue: Overdue<'_>) -> Done {
    let vms = match overdue {
        Overdue::Fails => false,
        Overdue::Defers(params) => {
            let _ = (env.agent, params);
            false
        }
    };
    if !vms {
        return environment(
            Reason::StopFailed,
            format!(
                "the agent of {unit} has not handed its jobs over in place in {bound_secs} s: \
                 the request is left for it"
            ),
        );
    }
    let mut done = environment(
        Reason::StopFailed,
        format!(
            "the agent of {unit} has not handed its jobs over in place in {bound_secs} s: it \
             runs VM jobs, and its hand-over waits for them to end; the request is left for it"
        ),
    );
    done.outcome = Outcome::Deferred;
    done.report.retry_after_secs = Some(CUTOVER_RETRY_SECS);
    done
}

/// Brings up a unit found not active during a hand-over in place: one on its way up is waited
/// for; one stopping is waited for until it is down (for at most `bound_secs`), then started and
/// waited for, as one that is down is. The start is judged as any start of the hook is.
fn bring_up(env: &Env<'_>, unit: &str, state: &UnitState, bound_secs: u64) -> Result<(), Done> {
    match life(state) {
        Life::Starting => wait_up(env, unit),
        Life::Stopping => {
            wait_down(env, unit, bound_secs)?;
            start_and_wait(env, unit)
        }
        Life::Up | Life::Down => start_and_wait(env, unit),
    }
}
