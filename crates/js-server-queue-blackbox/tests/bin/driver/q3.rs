//! Q3, the store's cost (on the farm, the lease server burned 8-9 cores starting 10,400
//! threads a second, one for each Postgres statement, while heartbeats walked the queue). The
//! server runs with the farm's flags over Postgres. Sixteen stand-in hosts are each full with one
//! job and send a load reading in every heartbeat. Over a short queue and then a long one, a
//! window of heartbeat rounds that change nothing and a few SubmitJob calls are measured from
//! `/metrics` and from the thread ids the system handed out (a thread the driver starts before
//! and after each window), and judged by `js_server_queue_blackbox::cost`.

use js_server_queue_blackbox::cost::{Submits, Window, submit_breaks, window_breaks};
use js_server_queue_blackbox::{Q3_HOST_CPU, Q3_HOSTS, Q3_LONG, Q3_ROUNDS, Q3_SHORT, Q3_SUBMITS};

use crate::server::{Files, GIB, PASSES, Server};
use crate::standin::{Standin, beat_all, beat_passes, beat_rounds, beat_until};
use crate::{Ctx, Outcome};

/// The passes run before a window, so that every queued job's status is written once.
const SETTLE_PASSES: u64 = 3;

/// The heartbeat rounds a window waits in their place on a server that does not count its
/// passes (a release from before the count): one pass a tick, a tick a second, a round a second,
/// and two more for a pass that ran long.
const SETTLE_ROUNDS: u32 = 5;

/// How many submits go between two rounds of heartbeats while the queue is filled, so that no
/// host goes unheard for its grace.
const SUBMITS_A_ROUND: u64 = 50;

/// The id the system gives a thread the driver starts now: the next of the ids of the
/// driver's process namespace.
fn next_id() -> Result<u64, String> {
    let read = std::thread::spawn(|| std::fs::read_link("/proc/thread-self"))
        .join()
        .map_err(|_| "the probe thread failed".to_owned())?
        .map_err(|e| format!("/proc/thread-self: {e}"))?;
    let text = read.display().to_string();
    text.rsplit('/')
        .next()
        .and_then(|tid| tid.parse().ok())
        .ok_or(format!("/proc/thread-self is {text}"))
}

/// Submits the jobs `from..to` of the queue, beating every host now and then.
fn fill(server: &Server, hosts: &mut [Standin], from: u64, to: u64) -> Result<(), String> {
    for at in from..to {
        server.submit(&server.farm_client, &format!("queued-{at:05}"), 1000, GIB)?;
        if (at + 1).is_multiple_of(SUBMITS_A_ROUND) {
            beat_all(hosts)?;
        }
    }
    Ok(())
}

/// A window of [`Q3_ROUNDS`] rounds of heartbeats at `queued` queued jobs, after the passes
/// have settled.
fn window(server: &Server, hosts: &mut [Standin], queued: u64) -> Result<Window, String> {
    if server.scrape()?.count(PASSES).is_some() {
        beat_passes(server, hosts, SETTLE_PASSES)?;
    } else {
        println!(
            "q3: the server does not count its passes; {SETTLE_ROUNDS} rounds of heartbeats settle them"
        );
        beat_rounds(hosts, SETTLE_ROUNDS)?;
    }
    let before = server.scrape()?;
    let first = next_id()?;
    for _ in 0..Q3_ROUNDS {
        beat_all(hosts)?;
    }
    let last = next_id()?;
    let after = server.scrape()?;
    let window = Window {
        queued,
        before,
        after,
        heartbeats: Q3_ROUNDS * hosts.len() as u64,
        ids_taken: last.saturating_sub(first).saturating_sub(1),
    };
    println!(
        "q3: {queued} queued: {} heartbeats, {} thread ids taken, heartbeat statements {:?} of {:?} requests, queue statuses written {:?}, store threads {:?}",
        window.heartbeats,
        window.ids_taken,
        window.after.rise(
            &window.before,
            js_server_queue_blackbox::cost::HEARTBEAT_STATEMENTS
        ),
        window
            .after
            .rise(&window.before, js_server_queue_blackbox::cost::HEARTBEATS),
        window.after.rise(
            &window.before,
            js_server_queue_blackbox::cost::QUEUE_STATUS_WRITES
        ),
        window
            .after
            .count(js_server_queue_blackbox::cost::STORE_CALL_THREADS),
    );
    Ok(window)
}

/// [`Q3_SUBMITS`] SubmitJob calls at `queued` queued jobs, numbered from `queued`.
fn submits(server: &Server, hosts: &mut [Standin], queued: u64) -> Result<Submits, String> {
    let before = server.scrape()?;
    fill(server, hosts, queued, queued + Q3_SUBMITS)?;
    let after = server.scrape()?;
    println!(
        "q3: {queued} queued: SubmitJob statements {:?} of {:?} calls",
        after.rise(&before, js_server_queue_blackbox::cost::SUBMIT_STATEMENTS),
        after.rise(&before, js_server_queue_blackbox::cost::SUBMITS),
    );
    Ok(Submits {
        queued,
        before,
        after,
    })
}

/// Runs the scenario.
pub fn run(ctx: &Ctx) -> Outcome {
    let store = ctx.pg.database("q3")?;
    let server = Server::start(ctx, Files::write(ctx, "q3", &store, &[])?)?;
    println!("q3: the server is process {}", server.pid);
    let mut hosts = Vec::new();
    for at in 0..Q3_HOSTS {
        hosts.push(Standin::hello(
            ctx,
            &server,
            &format!("standin-{at:02}"),
            Q3_HOST_CPU,
            16 * GIB,
            true,
        )?);
    }
    for at in 0..Q3_HOSTS {
        server.submit(
            &server.farm_client,
            &format!("fill-{at:02}"),
            Q3_HOST_CPU,
            GIB,
        )?;
    }
    beat_until(&mut hosts, "every host full", |h| {
        Ok(h.iter().all(|s| s.running().len() == 1))
    })?;
    fill(&server, &mut hosts, 0, Q3_SHORT)?;
    let short = window(&server, &mut hosts, Q3_SHORT)?;
    let short_submits = submits(&server, &mut hosts, Q3_SHORT)?;
    fill(&server, &mut hosts, Q3_SHORT + Q3_SUBMITS, Q3_LONG)?;
    let long = window(&server, &mut hosts, Q3_LONG)?;
    let long_submits = submits(&server, &mut hosts, Q3_LONG)?;
    let mut breaks = window_breaks(&short, &long);
    breaks.extend(submit_breaks(&short_submits, &long_submits));
    Ok(breaks)
}
