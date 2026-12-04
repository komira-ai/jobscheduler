//! Q1, queue order by class (on the farm, release builds queued 12-19 min behind pr-check
//! jobs, all of one priority in submit order). The server runs with the farm's flags as a
//! configuration file that adds two clients, one of class `release` and one of class
//! `pr-check`. One stand-in host has room for one job at a time, and a job of the farm's own
//! client holds it. Twenty pr-check jobs are submitted, then one release job; then the host's
//! job ends, the server places the next one, and so on until all are placed, the driver reading
//! each placement from the job service's API (the job placed, its class by its submitter, its
//! queued time from the server's clock). The order is judged by
//! `js_server_blackbox::order::order_breaks`.

use js_server_blackbox::order::{Class, Placement, order_breaks};
use js_server_blackbox::{Q1_CHECKS, Q1_HOST_CPU};

use crate::server::{Files, GIB, Server, number};
use crate::standin::{Standin, beat_until};
use crate::{Ctx, Outcome};

/// The client of class release.
const RELEASE: &str = "release-client";

/// The client of class pr-check.
const CHECK: &str = "check-client";

/// The job that holds the host before the others are submitted.
const BLOCKER: &str = "blocker";

/// Runs the scenario.
pub fn run(ctx: &Ctx) -> Outcome {
    let store = ctx.pg.database("q1")?;
    let files = Files::write(
        ctx,
        "q1",
        &store,
        &[(RELEASE, Class::Release), (CHECK, Class::PrCheck)],
    )?;
    let server = Server::start(ctx, files)?;
    let token = |client: &str| {
        server
            .classed
            .get(client)
            .cloned()
            .ok_or(format!("no token of {client}"))
    };
    let (release, check) = (token(RELEASE)?, token(CHECK)?);
    let mut hosts = vec![Standin::hello(
        ctx,
        &server,
        "standin-q1",
        Q1_HOST_CPU,
        8 * GIB,
        false,
    )?];
    hosts[0].beat()?;
    server.submit(&server.farm_client, BLOCKER, Q1_HOST_CPU, GIB)?;
    beat_until(&mut hosts, "the blocker started on the host", |h| {
        Ok(h[0].running() == [BLOCKER])
    })?;
    let mut classes = std::collections::BTreeMap::new();
    for at in 0..Q1_CHECKS {
        let id = format!("check-{at:02}");
        server.submit(&check, &id, Q1_HOST_CPU, GIB)?;
        classes.insert(id, Class::PrCheck);
    }
    server.submit(&release, "release-00", Q1_HOST_CPU, GIB)?;
    classes.insert("release-00".to_owned(), Class::Release);
    println!(
        "q1: {} pr-check jobs, then one release job, queued behind {BLOCKER}",
        Q1_CHECKS
    );
    let mut placed = Vec::new();
    let mut current = BLOCKER.to_owned();
    while placed.len() < classes.len() {
        hosts[0].end(&current)?;
        let mut next = String::new();
        beat_until(&mut hosts, "the next job started on the host", |h| {
            let running = h[0].running();
            next = running.first().cloned().unwrap_or_default();
            Ok(running.len() == 1)
        })?;
        // What the job service's API shows placed: exactly the job the host was told to start.
        let live = server.live_jobs()?;
        let ids: Vec<&str> = live.iter().filter_map(|j| j["id"].as_str()).collect();
        if ids != [next.as_str()] {
            return Err(format!(
                "the host was started {next}, and the job service shows placed {ids:?}"
            ));
        }
        let job = &live[0];
        let class = *classes.get(&next).ok_or(format!(
            "{next} was placed, which the scenario never submitted"
        ))?;
        let queued_at_ms = number(&job["times"]["queuedAtMs"])
            .ok_or(format!("{next} has no queued time: {job}"))?;
        println!(
            "q1: placed #{}: {next} ({}, queued at {queued_at_ms} ms)",
            placed.len() + 1,
            class.name()
        );
        placed.push(Placement {
            job: next.clone(),
            class,
            queued_at_ms,
        });
        current = next;
    }
    Ok(order_breaks(&placed))
}
