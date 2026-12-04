//! The scenarios of the server's faults that are not an outage: its errors (503, then 404),
//! its busy span longer than the grace, and its name not found once the agent has reached it.
//! Each is checked while the fault lasts, not only after: every listing of the hosts the driver
//! reads must answer (a failed read fails the scenario, but while the server itself restarts),
//! no listing may show the host lost where the pass condition says so, and the agent's process
//! must not have exited. A stand-in that took no request during a fault fails the scenario: the
//! agent never met the fault.

use js_blackbox::{BUSY_SPAN, ERROR_SPAN, GRACE, LOST, SESSION_WITHIN, Seen};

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
/// front of it does not have) for as long. Through each, and until the host is in a session
/// again (within [`SESSION_WITHIN`]), the agent does not exit and no listing shows the host
/// lost: the spans are shorter than the grace by more than the agent's longest wait between two
/// tries. Catches an agent that ends on a 404 (an error that only an operator can resolve) or
/// waits past the grace between its tries.
pub fn server_errors(rig: &mut Rig) -> Result<(), String> {
    for (status, code) in [(503, "state-write-failed"), (404, "not-found")] {
        rig.steady()?;
        let answered = faulted(rig, (status, code), ERROR_SPAN, kept)?;
        let back = watch(|w| {
            w.hold_until(SESSION_WITHIN, &mut || -> Result<bool, String> {
                kept(rig)?;
                Ok(matches!(rig.session_now(), Seen::Yes))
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
/// 503 (`session-unavailable`). The agent does not exit while it lasts, and once the server
/// answers again it is in a session within [`GRACE`]: it tries again well inside the grace, and
/// says hello again when its session was lost meanwhile. Catches an agent whose wait between two
/// tries outgrows the grace after a long run of failures.
pub fn server_busy(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    let answered = faulted(rig, (503, "session-unavailable"), BUSY_SPAN, running)?;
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
/// agent does not exit, and no listing read after the restart shows the host lost until the host
/// is in a session again (within [`SESSION_WITHIN`]), the name still not found: the agent reaches
/// the server at the address it last reached it at. At least one listing is read. Catches an
/// agent that looks the name up for every request and fails the request when the lookup fails.
pub fn name_not_found(rig: &mut Rig) -> Result<(), String> {
    rig.steady()?;
    let outcome = rig.hosts.forget().and_then(|()| restarted_unnamed(rig));
    rig.hosts.learn();
    outcome
}

/// The restart and the hold of [`name_not_found`], with the name taken away.
fn restarted_unnamed(rig: &mut Rig) -> Result<(), String> {
    rig.server.restart(&rig.files);
    let mut seen = 0u32;
    let held = watch(|w| {
        w.hold_until(SESSION_WITHIN, &mut || -> Result<bool, String> {
            running(rig)?;
            // The restarted server may not answer yet; a read that answers must not show the
            // host lost.
            let Ok(host) = rig.host() else {
                return Ok(false);
            };
            seen += 1;
            if host.state == LOST {
                return Err(format!("the host is listed {LOST} ({host:?})"));
            }
            Ok(matches!(rig.session_now(), Seen::Yes))
        })
    });
    held.kept(
        "with the server's name not found, the host is never shown lost and is in a session again",
    )?;
    if seen == 0 {
        return Err("the restarted server never listed the hosts".to_owned());
    }
    println!("name-not-found: {seen} listing(s) read; the host was never shown lost");
    Ok(())
}
