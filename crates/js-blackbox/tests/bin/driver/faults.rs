//! The scenarios of the server's faults that are not an outage: its errors (503, then 404),
//! its busy span longer than the grace, and its name not found once the agent has reached it.
//! Each is checked while the fault lasts, not only after: every listing of the hosts the driver
//! reads must answer (a failed read fails the scenario, but while the server itself restarts),
//! no listing may show the host lost where the pass condition says so, and the agent's process
//! must not have exited. A stand-in that took no request during a fault fails the scenario: the
//! agent never met the fault.

use js_blackbox::{
    BUSY_SPAN, BUSY_TRIES, ERROR_SPAN, GRACE, Heard, LOST, NAME_SPAN, SESSION_WITHIN, Seen,
};
use js_system_clock::SystemMonotonic;
use js_types::Monotonic;

use crate::host::watch;
use crate::scenarios::Rig;

/// The agent's process has not exited.
fn running(rig: &mut Rig) -> Result<(), String> {
    match rig.agent.exited() {
        Some(how) => Err(format!("the agent exited: {how}")),
        None => Ok(()),
    }
}

/// The agent's process has not exited, the listing of the hosts answers, and it does not show
/// the host lost.
fn kept(rig: &mut Rig) -> Result<(), String> {
    running(rig)?;
    let host = rig.host()?;
    match host.state == LOST {
        true => Err(format!("the host is listed {LOST} ({host:?})")),
        false => Ok(()),
    }
}

/// The router sends the agent to the stand-in, answering `status` with `code`, for `span`,
/// holding `probe` at every look; then back to the server. How many requests the stand-in
/// answered, or what broke.
fn faulted(
    rig: &mut Rig,
    (status, code): (u16, &str),
    span: std::time::Duration,
    probe: fn(&mut Rig) -> Result<(), String>,
) -> Result<u32, String> {
    rig.stub.answer(status, code);
    let before = rig.stub.answered();
    rig.router.to(rig.stub.addr);
    let held = watch(|w| w.hold(span, &mut || probe(rig)));
    rig.router.to(rig.files.agent_addr());
    held.kept(&format!("while the server answered {status} ({code})"))?;
    match rig.stub.answered() - before {
        0 => Err(format!(
            "the agent sent no request while the server answered {status} ({code})"
        )),
        answered => Ok(answered),
    }
}

/// The server answers every request of the agent with 503 (`state-write-failed`, its store
/// not written) for [`ERROR_SPAN`], and once it is back with 404 (`not-found`, a route a proxy in
/// front of it does not have) for as long. Each span starts from a host the server has just
/// heard ([`Rig::steady`]). Through each, and until the host is in a session again (within
/// [`SESSION_WITHIN`]: the server answered a hello or heartbeat of the agent after the span and
/// lists the host live), the agent does not exit and no listing shows the host lost: one span is
/// shorter than the grace by more than the agent's longest wait between two tries. The 404 span
/// does not start until the agent was heard after the 503 span: a listing still live because the
/// grace has not run out would let the two spans run back to back, longer than the grace.
/// Catches an agent that ends on a 404 (an error that only an operator can resolve) or waits
/// past the grace between its tries.
pub fn server_errors(rig: &mut Rig) -> Result<(), String> {
    for (status, code) in [(503, "state-write-failed"), (404, "not-found")] {
        rig.steady()?;
        let answered = faulted(rig, (status, code), ERROR_SPAN, kept)?;
        let mut heard = Heard::default();
        let back = watch(|w| {
            w.hold_until(SESSION_WITHIN, &mut || -> Result<bool, String> {
                kept(rig)?;
                Ok(matches!(rig.heard_now(&mut heard), Seen::Yes))
            })
        });
        back.kept(&format!(
            "after {} s of {status}, the host is never shown lost and is in a session again",
            ERROR_SPAN.as_secs()
        ))?;
        println!(
            "server-errors: {answered} request(s) answered {status} ({code}); the host was never shown lost"
        );
    }
    Ok(())
}

/// The server is busy for [`BUSY_SPAN`], longer than the grace: it answers every request with
/// 503 (`session-unavailable`). The agent does not exit while it lasts and makes at least
/// [`BUSY_TRIES`] requests (one for each half of the grace), and once the server answers again it
/// is in a session within [`GRACE`]: it says hello again when its session was lost meanwhile.
/// Catches an agent whose wait between two tries outgrows the grace after a long run of failures.
pub fn server_busy(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    let answered = faulted(rig, (503, "session-unavailable"), BUSY_SPAN, running)?;
    if answered < BUSY_TRIES {
        return Err(format!(
            "the agent made {answered} request(s) in the {} s the server was busy, fewer than {BUSY_TRIES} (one for each half of the grace)",
            BUSY_SPAN.as_secs()
        ));
    }
    let back = rig
        .in_session(GRACE)
        .map_err(|e| format!("after the server was busy: {e}"))?;
    println!(
        "server-busy: {answered} request(s) answered 503; in a session {} ms after the server answered again",
        back.as_millis()
    );
    Ok(())
}

/// The server's name stops resolving after the agent has reached it (its line is taken out of
/// the hosts file), and the server is restarted, which ends every connection the agent holds. The
/// agent does not exit, and for [`NAME_SPAN`] (twice the grace) after the restart no listing
/// shows the host lost, and at least one is read: an agent that cannot reach the server again
/// is listed lost inside that span. Then the host is in a session (within [`SESSION_WITHIN`]),
/// the name still not found: the agent reaches the server at the address it last reached it at.
/// Catches an agent that looks the name up for every connection and fails when the lookup fails.
pub fn name_not_found(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    let outcome = rig.hosts.forget().and_then(|()| restarted_unnamed(rig));
    rig.hosts.learn();
    outcome
}

/// The restart and the hold of [`name_not_found`], with the name taken away. How long the
/// restart took is reported beside the outcome, and judges nothing: the host's silence through a
/// restart is that time and the agent's wait for its next try.
fn restarted_unnamed(rig: &mut Rig) -> Result<(), String> {
    let clock = SystemMonotonic::default();
    let began = clock.reading();
    rig.server.restart(&rig.files);
    let took = clock.reading().saturating_sub(began).as_millis();
    let mut seen = 0u32;
    let held = watch(|w| {
        w.hold(NAME_SPAN, &mut || -> Result<(), String> {
            running(rig)?;
            // The restarted server may not answer yet; a read that answers must not show the
            // host lost.
            let Ok(host) = rig.host() else {
                return Ok(());
            };
            seen += 1;
            match host.state == LOST {
                true => Err(format!("the host is listed {LOST} ({host:?})")),
                false => Ok(()),
            }
        })
    });
    held.kept(&format!(
        "for {} s after the restart ({took} ms) with the server's name not found, the host is never shown lost",
        NAME_SPAN.as_secs()
    ))?;
    if seen == 0 {
        return Err("the restarted server never listed the hosts".to_owned());
    }
    let back = rig
        .in_session(SESSION_WITHIN)
        .map_err(|e| format!("with the server's name not found: {e}"))?;
    println!(
        "name-not-found: the restart took {took} ms; {seen} listing(s) read in {} s, the host never shown lost; in a session {} ms after",
        NAME_SPAN.as_secs(),
        back.as_millis()
    );
    Ok(())
}
