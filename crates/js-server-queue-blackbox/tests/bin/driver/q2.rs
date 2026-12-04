//! Q2, backfill under load (on the farm, one unplaceable compile held every Linux host
//! closed while 100+ small jobs waited). The server runs with the farm's flags. Three stand-in
//! hosts each run a job that leaves room for small jobs and not for the big one; the big job is
//! queued, then 120 small jobs. Each pass the server runs is read from the job service's API
//! (`js_server_queue_blackbox::backfill::held_host`): the big job waits, small jobs are placed, one
//! host is kept for the big job. Then that host's job ends, and the big job must be placed there
//! within its bound, ahead of every small job (`js_server_queue_blackbox::backfill::bound_kept`).

use std::collections::BTreeMap;

use js_server_queue_blackbox::backfill::{BOUND_PASSES, Started, Tick, bound_kept, held_host};
use js_server_queue_blackbox::{
    Q2_BIG_CPU, Q2_FILL_CPU, Q2_HOST_CPU, Q2_HOSTS, Q2_PASSES, Q2_SMALL_CPU, Q2_SMALLS,
};
use serde_json::Value;

use crate::server::{Files, GIB, Server, number};
use crate::standin::{Standin, beat_passes, beat_until};
use crate::{Ctx, Outcome};

/// The big job.
const BIG: &str = "big";

/// The small jobs' memory.
const SMALL_MEMORY: u64 = 64 << 20;

/// The small jobs placed on each host, each with when it was placed (`placedAtMs`).
type SmallsByHost = BTreeMap<String, Vec<(String, u64)>>;

/// What the job service shows placed after a pass: the big job's host, and the small jobs on
/// each host with when each was placed.
fn read(server: &Server, pass: u64) -> Result<(Tick, SmallsByHost), String> {
    let mut big_host = None;
    let mut smalls = SmallsByHost::new();
    for job in server.live_jobs()? {
        let id = job["id"].as_str().unwrap_or_default();
        let host = job["hostId"].as_str().unwrap_or_default().to_owned();
        if id == BIG {
            big_host = Some(host);
        } else if id.starts_with("small-") {
            let at = number(&job["times"]["placedAtMs"])
                .ok_or(format!("{id} is placed and has no placed time: {job}"))?;
            smalls.entry(host).or_default().push((id.to_owned(), at));
        }
    }
    let counts = smalls
        .iter()
        .map(|(h, jobs)| (h.clone(), u32::try_from(jobs.len()).unwrap_or(u32::MAX)))
        .collect();
    Ok((
        Tick {
            pass,
            big_host,
            smalls_by_host: counts,
        },
        smalls,
    ))
}

/// Runs the scenario.
pub fn run(ctx: &Ctx) -> Outcome {
    let store = ctx.pg.database("q2")?;
    let server = Server::start(ctx, Files::write(ctx, "q2", &store, &[])?)?;
    let mut hosts = Vec::new();
    for at in 0..Q2_HOSTS {
        hosts.push(Standin::hello(
            ctx,
            &server,
            &format!("standin-{at}"),
            Q2_HOST_CPU,
            32 * GIB,
            false,
        )?);
    }
    let names: Vec<String> = hosts.iter().map(|h| h.id.clone()).collect();
    for at in 0..Q2_HOSTS {
        server.submit(
            &server.farm_client,
            &format!("fill-{at}"),
            Q2_FILL_CPU,
            4 * GIB,
        )?;
    }
    beat_until(&mut hosts, "every host busy with one job", |h| {
        Ok(h.iter().all(|s| s.running().len() == 1))
    })?;
    server.submit(&server.farm_client, BIG, Q2_BIG_CPU, 4 * GIB)?;
    for at in 0..Q2_SMALLS {
        server.submit(
            &server.farm_client,
            &format!("small-{at:03}"),
            Q2_SMALL_CPU,
            SMALL_MEMORY,
        )?;
    }
    let mut ticks = Vec::new();
    for _ in 0..Q2_PASSES {
        let pass = beat_passes(&server, &mut hosts, 1)?;
        let (tick, _) = read(&server, pass)?;
        println!(
            "q2: pass {}: big job {}, small jobs placed by host {:?}",
            tick.pass,
            tick.big_host.as_deref().unwrap_or("queued"),
            tick.smalls_by_host
        );
        ticks.push(tick);
    }
    let held = match held_host(&names, &ticks) {
        Ok(held) => held,
        Err(broke) => return Ok(vec![broke]),
    };
    println!("q2: the big job holds {held}");
    let at = hosts
        .iter()
        .position(|h| h.id == held)
        .ok_or("the held host is not a stand-in")?;
    let fill = hosts[at]
        .running()
        .first()
        .cloned()
        .ok_or(format!("{held} runs nothing"))?;
    hosts[at].end(&fill)?;
    beat_until(&mut hosts, "the held host's job gone", |h| {
        Ok(!h[at].holds(&fill))
    })?;
    let freed = server.passes()?;
    let mut started = None;
    let mut seen = freed;
    while started.is_none() && seen <= freed + BOUND_PASSES {
        seen = beat_passes(&server, &mut hosts, 1)?;
        let big: Value = server.job(BIG)?;
        if big["state"] != "JOB_STATE_QUEUED" {
            let host = big["hostId"].as_str().unwrap_or_default().to_owned();
            println!("q2: pass {seen}: the big job was placed on {host}");
            started = Some(Started { host, pass: seen });
        }
    }
    let big = server.job(BIG)?;
    // A big job still queued has no placed time: every small job then counts as ahead of it,
    // and `bound_kept` names the job still queued first.
    let big_at = number(&big["times"]["placedAtMs"]).unwrap_or(u64::MAX);
    let (_, smalls) = read(&server, seen)?;
    let ahead: Vec<String> = smalls
        .get(&held)
        .into_iter()
        .flatten()
        .filter(|(_, at)| *at < big_at)
        .map(|(id, _)| id.clone())
        .collect();
    Ok(bound_kept(&held, freed, started.as_ref(), &ahead)
        .err()
        .into_iter()
        .collect())
}
