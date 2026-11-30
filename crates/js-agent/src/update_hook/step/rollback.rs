//! `rollback` (host-updates design, 4.2): start the previous release again. It is run after a
//! failed, killed or deferred `prepare` or `cutover`, and after a `verify` that failed; it
//! decides from the record and from what the machine shows, and a rerun after a kill at any
//! point goes on from there and makes no act twice.
//!
//! In this order, each before anything is changed:
//! 1. the lock, the record and the params agree, or the record is of another target and is
//!    rolled back with the params it was written under (below); a taint the restarted agent
//!    will not re-check halts (76), here and again before each phase below (an agent with such a taint refuses
//!    every start, the old release included, so nothing is gained by going on; a taint it will
//!    re-check, a residue of a post-job check the pin file does not name, does not halt the
//!    step; if the previous release is one that predates self-clearing, such a taint stays
//!    standing and that agent refuses starts until an operator clears it, which is accepted
//!    because a halt would stop every release of the group). An `owed-*` record halts too once
//!    the agent was signalled (`stop_begun`; for a first install, `link_moved`), here and before
//!    each phase below, except on an update that hands the runs over, whose agents run their
//!    checks while this step waits: the stop left it, and the agent started next taints itself
//!    for it. Before the signal it does not: the agent that runs is the one that wrote it and
//!    settles it once the job's checks have run, and this step does not touch that agent (a
//!    `prepare` or `cutover` that deferred for the record is rolled back here). A rollback with
//!    no record has nothing to undo: it has finished before, or `prepare` never wrote one, and
//!    only a taint halts it;
//! 2. the agent was never signalled (no `stop_begun`; for a first install, no `link_moved`):
//!    there is nothing to repair beyond the cordon. It is lifted if this update placed it, the
//!    record is deleted, and the step ends `reversible: true`;
//! 3. a first install that has moved the link (`link_moved`) has no previous release to
//!    restore: the step takes down the agent `cutover` started and ends in success, so the
//!    updater records a first install that was rolled back, not one that failed after the
//!    commit. A unit that is down is left so; one that is stopping is waited for. A unit that is
//!    up, starting or waiting to restart (the agent was refused and exits, and the manager
//!    starts it again) is stopped once the host can hold no work: the lease server knows no
//!    such host (`unknown-host`), or does not take the hook's credential as the host's (one of
//!    `cordon::CREDENTIAL_CODES`: an agent that was never welcomed holds no host credential,
//!    and the hook then presents the join token), or it shows the host and the host holds no
//!    lease under a cordon of this update's, kept as in item 5 and within the drain bound
//!    (`drain_bound`, class environment, nothing stopped, after it). A server that does not
//!    answer, or refuses for another reason, is waited for as in `read_host` and ends the step
//!    `lease_unreachable` with nothing stopped. Then item 7. No mark is written for the stop:
//!    a stop of a unit that is down is a no-op, so a rerun reads the unit and goes on. Neither
//!    the step nor the agent disables the unit: hostkeeper enables the units it links, and its
//!    removal of a failed first install takes them off the host;
//! 4. otherwise the release link must be on the previous release (`link_failed`, class
//!    environment, nothing done, if it is not): the updater moves it back before this step runs,
//!    and the hook reads it and never writes it. The link cannot say which agent runs, so the
//!    record does: the first row that matches is taken (the system is believed over the marks):
//!    a unit that is `deactivating` is waited for and then taken as stopped; a unit that is up
//!    after `cutover` issued the start, and before this step has, is the new agent and is drained
//!    and stopped; any other unit that is up is the previous agent and needs no act; a stopped
//!    unit needs the start;
//! 5. drain (new agent only, and not on an update that hands the runs over, whose new agent hands
//!    them back as the cutover's did; the cordon is kept up, or put back if it lapsed, within
//!    the cap):
//!    wait up to the drain bound for the host to hold no lease, then mark `rb.drained`. A lease
//!    after the bound fails the step (`drain_bound`, class environment) with nothing stopped
//!    and the cordon left to lapse: the SIGTERM would land on a job of unknown phase;
//! 6. stop (`rb.stop_begun` first, then, on a handover, the handover file as `cutover` writes
//!    it, the stop and a wait for the unit to be down, and the file removed), the mark
//!    that the link is on the previous release (`rb.link_restored`, first), the start
//!    (`rb.start_issued` first, and before it, on a launchd host whose previous release's tree
//!    carries the retired root helper's plist, the helper booted out and bootstrapped from that
//!    tree and started, see `helper`, and then, with a `pf_unit` whose plist that tree carries,
//!    the pf job booted out and bootstrapped from it, see `pf`) and the wait for the previous agent's hello, and then
//!    `rb.hello_ok`, after it;
//!    An update that hands the runs over in place (the record's `in_place`, see `prepare`)
//!    does not stop the new agent when it runs: the record gets `rb.stop_begun` and
//!    `rb.link_restored`, the handover file is written, the record gets `rb.start_issued`, and
//!    the unit's main process is sent SIGHUP (see `cutover` and [`in_place`]); the previous
//!    release's program runs in its place as the same process, and the step waits until it has
//!    taken the request, for at most the stop's bound, before it waits for its hello. A rerun
//!    that finds `rb.start_issued` with the unit up and the request still there signals again.
//!    A previous agent that runs because the cutover never marked its start was never
//!    signalled: a request the cutover wrote is removed, so that a later stop drains, and only
//!    its hello is awaited. A unit that is not up goes the way above (it is started). A start that fails ends
//!    `start_failed` and its detail adds that the previous release is installed again (the
//!    release link is on it) but its agent is not running, so the update is undone on disk
//!    and the host runs no agent until the unit starts;
//! 7. the cordon is lifted if this update placed it and it has not lapsed or been left
//!    unconfirmed, and the record is deleted. A lease server that does not answer the lift
//!    does not hold the step: the cordon is ours and nothing renews it any more, so it lapses
//!    within one lease; the step ends in success and says `cordon left to lapse`.
//!
//! The hello that proves the previous agent is a live session other than the one the server
//! showed in the last reading before this step's first act (recorded with the mark of that act
//! as `rb_pre_stop_session_ms`, and compared by equality: both are the server's stamps), of the
//! previous version, on the execution mode the declared runtime names
//! (`Settings::hello_runtime`). A step that makes no act (the previous agent already runs on
//! the previous release) asks for no other session.
//!
//! A hello that names no runtime is accepted by version alone. Only a previous agent from before
//! the hello carried the runtime can send one, and neither the record (which holds the previous
//! version as a string) nor the settings say which versions report it; requiring it would
//! refuse exactly the old agents a rollback exists to bring back. A hello that names one must
//! name the declared mode.
//!
//! A session the server shows with no version is accepted by its session alone. A server that
//! did not take the host's hello itself reads the session from the store's row of the host,
//! which keeps no version, so such a reading says nothing of which agent runs. The session is
//! still proof: after an act of this step it must differ from the one recorded before that act,
//! and every agent process begun since then runs the previous release, since the release link
//! is on it before the first act and the unit's program is reached through it; with no act made
//! the agent that runs is the one that always did, which the record says is not the one the
//! update started (item 4). A session that names a version must name the previous one.
//!
//! Whose cordon it lifts is `cutover`'s rule: only one marked as placed by this update, not
//! left unconfirmed, and not past its expiry; an operator's, and one that may be anyone's, are
//! never touched, renewed or placed again.
//!
//! The update rolled back is the one on record. A record of an update to another target that
//! this hook wrote (it keeps every rule under its own target, previous version, digest and
//! releases) and that returns the host to the previous version and release the params name is
//! rolled back with those params of its own, and the last line of every ending says so: an update that failed half way
//! through its rollback is finished by the updater's rollback of the next order, whose
//! `prepare` refused it (see [`supersede`](super::supersede)). A record of another target that
//! returns the host elsewhere, and a first install's record of another target, are refused
//! (`state_invalid`) and kept, and the detail says that its rollback needs the params it was
//! written under; so is every other record that does not
//! agree with the params.
//!
//! The ending: the record is deleted (no `cleanup` follows a rollback), so a rerun finds none
//! and says so (`reversible: true`: it knows nothing, and the updater does not decide with the
//! flag on a success). A tombstone would have to be cleared by the next `prepare`, which
//! cannot tell it from the record of an update that was abandoned.
//!
//! Exit codes: 0; 1 (every ending after the stop says `reversible: false`); 76 on a taint
//! the agent cannot clear, or an owed check after the stop. Never 75: the declared contract
//! gives a rollback no deferral. A lease server that
//! does not answer before the first act is waited for inside the step (bounded as below), and then
//! the step fails with `lease_unreachable` (class
//! environment) having changed nothing.
//!
//! Each outage wait is bounded by the declared `rollback` timeout less the start wait, the hello
//! wait and the margin, counted from the start of that wait; the drain, the stop, the start
//! and the hello have bounds of their own. The step as a whole is therefore not held to the
//! declared timeout: a long outage followed by a recovery can run past it, and the updater then
//! kills the step. That is safe: the marks say how far it got, and the rerun goes on from
//! there. A server that flaps (answers, fails, answers) starts a new outage wait at each
//! failure, and a server that answers with an error the hook cannot tell from an outage (for
//! instance a refused credential, on an update; a first install reads one as item 3 says) is
//! waited for like one, and ends as `lease_unreachable`.

use std::path::Path;
use std::time::Duration;

use crate::update_hook::{
    Cordon, Done, Held, HostReading, LeaseError, POLL_SECS, Params, ROLLBACK_HELLO_SECS,
    ROLLBACK_MARGIN_SECS, Reason, Record, Report, START_WAIT_SECS,
};

use super::cutover::{
    Life, begun, bring_up, environment, irreversible, life, linked, mark, ours, pause,
    request_handover, show, withdraw_handover,
};
use super::prepare::{place, refuse_host, refuse_host_in, refuse_taint, renew};
use super::supersede::{for_rollback, noted};
use super::{Env, OnLease, failure, lease_failure, open_unchecked, save, state_failure, success};
use super::{helper, in_place, pf};
use crate::cordon::CREDENTIAL_CODES;

/// Runs `rollback`.
pub fn rollback(env: &Env<'_>, params: &Params) -> Done {
    run(env, params).unwrap_or_else(|done| done)
}

fn run(env: &Env<'_>, params: &Params) -> Result<Done, Done> {
    let (held, loaded) = open_unchecked(env, params)?;
    let Some(mut record) = loaded else {
        refuse_taint(env)?;
        return Ok(Done {
            report: Report {
                detail: Some(
                    "there is no record: the rollback has finished, or prepare never wrote one"
                        .to_owned(),
                ),
                ..Report::default()
            },
            ..success()
        });
    };
    let (params, note) = for_rollback(params, &record)?;
    let done = go(env, &params, &held, &mut record).unwrap_or_else(|done| done);
    let done = noted(done, note, None);
    // Once the agent was stopped (or a first install moved its link) nothing is reversible.
    Ok(if begun(&record) {
        irreversible(done)
    } else {
        done
    })
}

fn go(env: &Env<'_>, params: &Params, held: &Held, record: &mut Record) -> Result<Done, Done> {
    if !begun(record) {
        // The agent was never signalled: an owed check is one it is still running.
        refuse_taint(env)?;
        return finish(env, held, record);
    }
    refuse_host_in(env, record.handover)?;
    let Some(previous) = record.update.previous_target.clone() else {
        retire(env, params, held, record)?;
        return finish(env, held, record);
    };
    if !record.rb.hello_ok {
        restore(env, params, held, record, &previous)?;
    }
    finish(env, held, record)
}

/// A first install's rollback (item 3 of the module header): takes down the agent `cutover`
/// started, once the host can hold no work. The unit is read first, so a unit that is down is
/// not asked about.
fn retire(env: &Env<'_>, params: &Params, held: &Held, record: &mut Record) -> Result<(), Done> {
    let unit = record.update.unit.clone();
    let state = show(env, &unit, Reason::StopFailed)?;
    match life(&state) {
        Life::Down => return Ok(()),
        Life::Stopping => return wait_down(env, params, held, record, &unit),
        Life::Up | Life::Starting => {}
    }
    unloaded(env, params, held, record)?;
    refuse_host(env)?;
    env.ports.point();
    env.ports
        .units
        .stop_no_block(&unit)
        .map_err(|why| environment(Reason::StopFailed, format!("cannot stop {unit}: {why}")))?;
    wait_down(env, params, held, record, &unit)
}

/// Whether a lease server's error says the host can be given no work: it knows no such host,
/// or the credential the hook presents is not the host's.
fn no_work(error: &LeaseError) -> bool {
    match error {
        LeaseError::UnknownHost => true,
        LeaseError::Refused(code) => CREDENTIAL_CODES.contains(&code.as_str()),
        LeaseError::Unreachable(_) | LeaseError::Unusable(_) => false,
    }
}

/// Waits until the first install's host can hold no work (see [`no_work`]), or holds no lease
/// under a cordon of this update's, for at most the drain bound. A server that does not answer
/// (or refuses for another reason) is waited for as [`read_host`] waits, each outage bounded
/// from its start; the answer that ends it is judged as any other.
fn unloaded(env: &Env<'_>, params: &Params, held: &Held, record: &mut Record) -> Result<(), Done> {
    let bound_ms = params.drain_wait_secs.saturating_mul(1000);
    let began = env.ports.clock.now_ms();
    let mut outage = None;
    loop {
        refuse_host(env)?;
        let host = match env.ports.lease.host() {
            Ok(host) => host,
            Err(why) if no_work(&why) => return Ok(()),
            Err(why) => {
                let now = env.ports.clock.now_ms();
                let since = *outage.get_or_insert(now);
                if now.saturating_sub(since) >= outage_bound_ms(params) {
                    return Err(lease_failure(why));
                }
                env.ports.clock.pause(Duration::from_secs(POLL_SECS));
                continue;
            }
        };
        outage = None;
        keep_out(env, params, held, record, &host)?;
        if host.leases == 0 && !host.releasing {
            return Ok(());
        }
        if env.ports.clock.now_ms().saturating_sub(began) >= bound_ms {
            return Err(environment(
                Reason::DrainBound,
                format!(
                    "the host still held {} lease(s) after {} s under the cordon: the agent is not stopped and the cordon is left to lapse",
                    host.leases, params.drain_wait_secs
                ),
            ));
        }
        pause(env, held, record, params)?;
    }
}

/// Everything from the unit's state to the previous agent's hello. The updater has moved the
/// release link back to the previous release; the hook reads it and never writes it.
///
/// Which agent runs is not read from the link (it points at the previous release in every case):
/// the record says. A unit that is up after `cutover` issued the start, and before this step
/// has, is the new agent; one that is up otherwise is the previous agent, which the stop never
/// reached or this step started.
fn restore(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
    previous: &Path,
) -> Result<(), Done> {
    let unit = record.update.unit.clone();
    if !linked(env, &params.release_link, previous)? {
        return Err(environment(
            Reason::LinkFailed,
            format!(
                "the release link {} is not on the previous release {}: the updater moves it back before rollback",
                params.release_link.display(),
                previous.display()
            ),
        ));
    }
    let state = show(env, &unit, Reason::StopFailed)?;
    let mut down = matches!(life(&state), Life::Down);
    if matches!(life(&state), Life::Stopping) {
        wait_down(env, params, held, record, &unit)?;
        down = true;
    }
    if !down {
        let new_agent = record.start_issued && !record.rb.start_issued;
        if !new_agent {
            if record.in_place {
                if record.rb.start_issued {
                    // A rerun after the signal that handed the runs back in place: the request
                    // may still be there, and the signal is sent again.
                    if in_place::pending(env)? {
                        signal_and_wait(env, params, held, record)?;
                    }
                } else {
                    // The previous agent runs and was never signalled (the cutover's marks
                    // come before its signal): a request the cutover wrote is taken back, so
                    // that a later stop drains as it should.
                    withdraw_handover(env, record);
                }
            }
            return await_hello(env, params, held, record);
        }
        if record.in_place {
            hand_back(env, params, held, record)?;
            return await_hello(env, params, held, record);
        }
        // The new agent hands its runs over to the previous one as the cutover's did.
        if !record.handover {
            drain(env, params, held, record)?;
        }
        stop(env, params, held, record, &unit)?;
    }
    refuse_host_in(env, record.handover)?;
    if !record.rb.link_restored {
        mark_act(env, params, held, record, set_link_restored)?;
    }
    refuse_host_in(env, record.handover)?;
    // The helper of a previous release that still had one runs before its agent starts, and then
    // the previous release's pf job replaces the staged one; a rerun that finds the start issued
    // has done this already.
    if !record.rb.start_issued {
        helper::restore(env, held, record, params, previous)?;
        pf::restore(env, params, previous)?;
    }
    refuse_host_in(env, record.handover)?;
    if !record.rb.start_issued {
        mark_act(env, params, held, record, set_start_issued)?;
    }
    let note = previous_not_running(record);
    bring_up(env, held, record, params, &note)?;
    await_hello(env, params, held, record)
}

/// What a failed start of the previous agent adds to the detail: the previous release is
/// installed again, and no agent runs.
fn previous_not_running(record: &Record) -> String {
    format!(
        "; the previous release {} is installed again (the release link is on it) but its agent is not running, so the update is undone on disk but the host runs no agent until the unit starts",
        record.update.previous.as_deref().unwrap_or_default()
    )
}

/// Hands the runs back to the previous release's agent in place, with the new agent running
/// (the cutover's in-place hand-over undone): the marks of the stop and of the link, the
/// request, the mark of the start, each before the act it names, and the signal; then the wait
/// until the agent has taken the request.
fn hand_back(env: &Env<'_>, params: &Params, held: &Held, record: &mut Record) -> Result<(), Done> {
    refuse_host_in(env, record.handover)?;
    if !record.rb.stop_begun {
        mark_act(env, params, held, record, set_stop_begun)?;
    }
    if !record.rb.link_restored {
        mark_act(env, params, held, record, set_link_restored)?;
    }
    // The request is on disk before the start is marked, so that a rerun that finds the start
    // marked and the request gone knows the agent has taken it.
    request_handover(env, record)?;
    // Not marked yet: only an agent this step has not signalled is handed the runs back here.
    mark_act(env, params, held, record, set_start_issued)?;
    signal_and_wait(env, params, held, record)
}

/// Signals the agent and waits until it has taken the request, for at most the stop's bound; a
/// unit that is not active meanwhile, or that the signal found with no agent, is brought up
/// (see [`in_place::signal_and_wait`]).
fn signal_and_wait(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
) -> Result<(), Done> {
    let note = previous_not_running(record);
    in_place::signal_and_wait(env, held, record, params, stop_bound_ms(params), &note)
}

fn set_start_issued(record: &mut Record) {
    record.rb.start_issued = true;
}

fn set_stop_begun(record: &mut Record) {
    record.rb.stop_begun = true;
}

fn set_link_restored(record: &mut Record) {
    record.rb.link_restored = true;
}

fn set_drained(record: &mut Record) {
    record.rb.drained = true;
}

fn set_hello_ok(record: &mut Record) {
    record.rb.hello_ok = true;
}

/// The host as the lease server shows it. A server that does not answer is waited for, up to the
/// declared `rollback` timeout less the start wait, the hello wait and the margin, and then the
/// step fails as an environment matter (`lease_unreachable`): asked only before this step's
/// first act, so nothing is half-done. The bound is of this one wait, counted from this call:
/// the step as a whole is not held to the declared timeout (see the module header).
fn read_host(env: &Env<'_>, params: &Params) -> Result<HostReading, Done> {
    let bound_ms = outage_bound_ms(params);
    let began = env.ports.clock.now_ms();
    loop {
        match env.ports.lease.host() {
            Ok(host) => return Ok(host),
            Err(why) => {
                if env.ports.clock.now_ms().saturating_sub(began) >= bound_ms {
                    return Err(lease_failure(why));
                }
            }
        }
        env.ports.clock.pause(Duration::from_secs(POLL_SECS));
    }
}

/// The longest one wait for a lease server that does not answer may be: what the declared
/// `rollback` bound leaves for the other waits, the start, the hello and a margin.
fn outage_bound_ms(params: &Params) -> u64 {
    params
        .settings
        .timeouts
        .rollback
        .saturating_sub(START_WAIT_SECS)
        .saturating_sub(ROLLBACK_HELLO_SECS)
        .saturating_sub(ROLLBACK_MARGIN_SECS)
        .saturating_mul(1000)
}

/// Sets a mark of an act in the record, durably, before the act it names. The first of them is
/// saved with the session the lease server shows now: the one the previous agent's must differ
/// from. A server that does not answer is waited for (see `read_host`) and then ends the step here
/// with exit 1, class environment, `lease_unreachable`, and nothing begun.
fn mark_act(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
    set: fn(&mut Record),
) -> Result<(), Done> {
    let rb = &record.rb;
    let acted = rb.stop_begun || rb.link_restored || rb.start_issued;
    let mut next = record.clone();
    if !acted {
        let host = read_host(env, params)?;
        next.rb_pre_stop_session_ms = host.session_started_ms;
    }
    set(&mut next);
    save(env, held, &next)?;
    *record = next;
    Ok(())
}

/// Keeps the host out of placement: a cordon of ours is renewed, one that is not ours is left
/// alone, and a cordon that is gone is put back within the cap (a cap that is spent fails the
/// step: the stop must not land on a job that came in).
fn keep_out(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
    host: &HostReading,
) -> Result<(), Done> {
    if host.cordon.is_some() {
        if ours(record, env.ports.clock.now_ms()) {
            renew(env, held, record, params, OnLease::Fail)?;
        }
        return Ok(());
    }
    place(env, held, record, params, false, OnLease::Fail)
}

/// Waits up to the drain bound for the host to hold no lease, keeping the cordon up, and marks
/// it. Nothing is stopped if a lease is still there.
fn drain(env: &Env<'_>, params: &Params, held: &Held, record: &mut Record) -> Result<(), Done> {
    // Once seen it is not waited for again: a rerun goes on to the stop.
    if record.rb.drained {
        return Ok(());
    }
    let bound_ms = params.drain_wait_secs.saturating_mul(1000);
    let began = env.ports.clock.now_ms();
    loop {
        refuse_host(env)?;
        let host = read_host(env, params)?;
        keep_out(env, params, held, record, &host)?;
        if host.leases == 0 && !host.releasing {
            break;
        }
        if env.ports.clock.now_ms().saturating_sub(began) >= bound_ms {
            return Err(environment(
                Reason::DrainBound,
                format!(
                    "the host still held {} lease(s) after {} s under the cordon: the agent is not stopped and the cordon is left to lapse",
                    host.leases, params.drain_wait_secs
                ),
            ));
        }
        pause(env, held, record, params)?;
    }
    // After the observation, so that a mark means it was made.
    mark(env, held, record, set_drained)
}

/// The longest the wait for the unit to stop may be: what the declared bound leaves after the
/// drain, the start, the hello and a margin.
fn stop_bound_ms(params: &Params) -> u64 {
    params
        .settings
        .timeouts
        .rollback
        .saturating_sub(params.drain_wait_secs)
        .saturating_sub(START_WAIT_SECS)
        .saturating_sub(ROLLBACK_HELLO_SECS)
        .saturating_sub(ROLLBACK_MARGIN_SECS)
        .saturating_mul(1000)
}

/// Marks the stop, signals the unit and waits for it to be down.
fn stop(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
    unit: &str,
) -> Result<(), Done> {
    refuse_host_in(env, record.handover)?;
    if !record.rb.stop_begun {
        mark_act(env, params, held, record, set_stop_begun)?;
    }
    request_handover(env, record)?;
    env.ports.point();
    if let Err(why) = env.ports.units.stop_no_block(unit) {
        withdraw_handover(env, record);
        return Err(environment(
            Reason::StopFailed,
            format!("cannot stop {unit}: {why}"),
        ));
    }
    wait_down(env, params, held, record, unit)?;
    withdraw_handover(env, record);
    Ok(())
}

fn wait_down(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
    unit: &str,
) -> Result<(), Done> {
    let bound_ms = stop_bound_ms(params);
    let began = env.ports.clock.now_ms();
    loop {
        refuse_host_in(env, record.handover)?;
        let state = show(env, unit, Reason::StopFailed)?;
        if matches!(life(&state), Life::Down) {
            return Ok(());
        }
        if env.ports.clock.now_ms().saturating_sub(began) >= bound_ms {
            return Err(environment(
                Reason::StopFailed,
                format!(
                    "{unit} is still {} after {} s",
                    state.active,
                    bound_ms / 1000
                ),
            ));
        }
        pause(env, held, record, params)?;
    }
}

/// What the last look of the lease server showed.
pub(super) enum Look {
    /// No other session said hello (not yet, or the server shows the one of before).
    Silent,
    /// Another session said hello, and it is not the previous agent.
    Wrong(String),
    /// The server did not answer.
    Unreachable(LeaseError),
}

/// What a reading of the host says of the previous agent: `Ok` is proof. After an act of this
/// step the session must differ from the one recorded before it, by equality (both are the
/// server's stamps, never compared with the host's clock); with no act made the agent that
/// runs is the one that always did, and no other session is asked for.
pub(super) fn hello(
    host: &HostReading,
    record: &Record,
    previous: &str,
    runtime: &str,
) -> Result<(), Look> {
    let rb = &record.rb;
    let acted = rb.stop_begun || rb.link_restored || rb.start_issued;
    let other_session = match host.session_started_ms {
        None => false,
        Some(session) => !acted || Some(session) != record.rb_pre_stop_session_ms,
    };
    let new_session = host.state == "live" && other_session;
    if !new_session {
        return Err(Look::Silent);
    }
    let version_ok = match host.agent_version.as_deref() {
        None => true,
        Some(reported) => reported == previous,
    };
    let runtime_ok = match host.runtime.as_deref() {
        None => true,
        Some(reported) => reported == runtime,
    };
    if version_ok && runtime_ok {
        Ok(())
    } else {
        Err(Look::Wrong(format!(
            "the session is {} on {}, not {previous} on {runtime}",
            host.agent_version.as_deref().unwrap_or("of no version"),
            host.runtime.as_deref().unwrap_or("no runtime"),
        )))
    }
}

/// Looks until the previous agent is proved, or the bound passes, and then marks it.
fn await_hello(
    env: &Env<'_>,
    params: &Params,
    held: &Held,
    record: &mut Record,
) -> Result<(), Done> {
    let unit = record.update.unit.clone();
    let previous = record.update.previous.clone().unwrap_or_default();
    let bound_ms = ROLLBACK_HELLO_SECS * 1000;
    let began = env.ports.clock.now_ms();
    let mut last = Look::Silent;
    loop {
        refuse_host_in(env, record.handover)?;
        let state = show(env, &unit, Reason::StartFailed)?;
        let down = matches!(
            state.active.as_str(),
            "failed" | "inactive" | "deactivating"
        ) || state.sub == "auto-restart";
        if down {
            return Err(failure(
                Reason::StartFailed,
                format!(
                    "{unit} is {} ({}) while the previous agent is awaited",
                    state.active, state.sub
                ),
            ));
        }
        if state.active == "active" {
            last = match env.ports.lease.host() {
                Ok(host) => {
                    match hello(&host, record, &previous, params.settings.hello_runtime()) {
                        Ok(()) => break,
                        Err(look) => look,
                    }
                }
                Err(why) => Look::Unreachable(why),
            };
        }
        if env.ports.clock.now_ms().saturating_sub(began) >= bound_ms {
            return Err(match last {
                Look::Unreachable(why) => lease_failure(why),
                Look::Wrong(detail) => failure(Reason::VersionMismatch, detail),
                Look::Silent => failure(
                    Reason::NoHello,
                    format!(
                        "no session of the previous agent said hello in {} s",
                        bound_ms / 1000
                    ),
                ),
            });
        }
        pause(env, held, record, params)?;
    }
    // After the observation, so that a mark means it was made (a rerun with the mark set does
    // not come here). A step that made no act has nothing to follow: the rules let
    // `rb.hello_ok` follow `rb.start_issued` only.
    if record.rb.start_issued {
        mark(env, held, record, set_hello_ok)?;
    }
    Ok(())
}

/// Lifts the cordon if this update placed it and it is still ours, and deletes the record.
fn finish(env: &Env<'_>, held: &Held, record: &mut Record) -> Result<Done, Done> {
    let mut note = None;
    if ours(record, env.ports.clock.now_ms()) {
        env.ports.point();
        match env.ports.lease.uncordon() {
            Ok(_) => {
                // So that a kill before the delete does not lift, on a rerun, a cordon placed since.
                record.cordon = Cordon::default();
                save(env, held, record)?;
            }
            // Nothing renews it any more: it lapses within one lease.
            Err(why) => note = Some(format!("cordon left to lapse (could not be lifted: {why})")),
        }
    }
    env.ports.point();
    held.delete().map_err(state_failure)?;
    Ok(Done {
        report: Report {
            detail: note,
            ..Report::default()
        },
        ..success()
    })
}
