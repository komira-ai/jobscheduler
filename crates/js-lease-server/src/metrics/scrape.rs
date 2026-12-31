//! A scrape: the snapshot read from the state `GET /v1/hosts` reads and from the job tables,
//! rendered with the recorder's counts and followed by the server process's own figures
//! ([`super::process`]), the server's own work ([`super::work`]) and the program's build
//! ([`super::build`]), and the router of the metrics listener.
//!
//! A scrape reads the jobs that have not ended, the pending callbacks' entries, the node rows
//! and the live allocations: what it costs grows with the work in hand and the hosts, never
//! with the ended jobs the store keeps.

use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::http::header::CONTENT_TYPE;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use js_jobs::{AllocationRecord, Booked, JobStoreError, NodeRow};
use js_registry::HostState;
use js_sched_placer::curves::{CurveView, MemoryShadowView, SumView};
use js_sched_placer::telemetry::Telemetry;
use js_state::StoreTime;
use js_types::HostId;
use tracing::warn;

use super::Recorder;
use super::build;
use super::process::{self, Process};
use super::render::{HostSeen, JobsSeen, Snapshot, Split, render};
use super::work::{self, Work};
use crate::api::{Peer, Shared, not_found, peer_may_read_status};
use crate::hosts::{HostEntry, HostList, listing};
use crate::job_store::ServerJobs;
use crate::util::blocking;

/// The content type of the Prometheus text format.
pub(crate) const TEXT_FORMAT: &str = "text/plain; version=0.0.4; charset=utf-8";

/// What a scrape reads: the server's state, the events counted since it started, and the
/// figures of its process.
struct Scrape {
    shared: Arc<Shared>,
    recorder: Arc<Recorder>,
    process: Process,
}

/// The router of the metrics listener: `GET /metrics` over `shared`, `recorder` and
/// `process`, to a private peer only. Any other request is answered as an unknown route.
pub(crate) fn router(shared: Arc<Shared>, recorder: Arc<Recorder>, process: Process) -> Router {
    let scrape = Arc::new(Scrape {
        shared,
        recorder,
        process,
    });
    Router::new()
        .route("/metrics", get(metrics))
        .fallback(|| async { not_found() })
        .with_state(scrape)
}

async fn metrics(State(scrape): State<Arc<Scrape>>, peer: Peer) -> Response {
    if !peer_may_read_status(&peer) {
        return not_found();
    }
    match snapshot(&scrape.shared).await {
        Ok(seen) => {
            let mut text = render(&seen, &scrape.recorder);
            process::write(&mut text, &scrape.process.read());
            work::write(&mut text, &Work::now(&scrape.shared, &scrape.recorder));
            build::write(&mut text, build::THIS);
            ([(CONTENT_TYPE, TEXT_FORMAT)], text).into_response()
        }
        Err(error) => {
            warn!(%error, "a scrape could not read the job tables");
            let text = "the job tables could not be read\n";
            (StatusCode::SERVICE_UNAVAILABLE, text).into_response()
        }
    }
}

/// What a scrape reads of `shared` now.
///
/// # Errors
/// The [`JobStoreError`] of a failed read of the job tables.
pub(crate) async fn snapshot(shared: &Shared) -> Result<Snapshot, JobStoreError> {
    let list = listing(shared);
    let agents = shared.agents();
    let jobs = match agents.jobs.clone() {
        Some(jobs) => Some(blocking(move || read_jobs(&jobs)).await?),
        None => None,
    };
    let views = match agents.placer.clone() {
        Some(placer) => {
            let read = move || {
                let telemetry = Some(placer.telemetry());
                (placer.curve_view(), placer.memory_shadow_view(), telemetry)
            };
            blocking(read).await
        }
        None => (None, None, None),
    };
    Ok(combine(list, jobs, views))
}

/// Every job of `jobs` that has not ended counted by state, and the oldest queued job's wait, at
/// the store's clock now (by which each job's submit was stamped, so its age is one clock's),
/// the pending completion callbacks, the orphans of each host and the live allocations.
fn read_jobs(jobs: &ServerJobs) -> Result<(JobsSeen, Vec<AllocationRecord>), JobStoreError> {
    let now = jobs.now()?;
    let mut seen = JobsSeen::default();
    for job in jobs.unended()? {
        seen.count(job.state, now.since(job.submitted_at));
    }
    seen.callbacks_pending(jobs.callbacks_pending()?);
    let (at, rows) = jobs.nodes()?;
    for (host, count, oldest) in orphans_seen(&rows, at) {
        seen.orphans(&host, count, oldest);
    }
    Ok((seen, jobs.live_allocations()?))
}

/// Each host of `rows` that holds orphans, in host order, with how many and how long, at
/// `now` by the store's clock, the oldest has been listed.
pub(crate) fn orphans_seen(rows: &[NodeRow], now: StoreTime) -> Vec<(String, u64, Duration)> {
    let held = rows.iter().filter_map(|row| {
        let orphans = &row.record.state.orphans;
        let first = orphans.values().map(|orphan| orphan.first_seen).min()?;
        let count = u64::try_from(orphans.len()).unwrap_or(u64::MAX);
        Some((row.record.host.to_string(), count, now.since(first)))
    });
    held.collect()
}

/// The snapshot of the hosts of `list`, each booked with the live allocations of `jobs`, of
/// the jobs, and of the placer's curve view, memory shadow view and telemetry, `views`.
fn combine(
    list: HostList,
    jobs: Option<(JobsSeen, Vec<AllocationRecord>)>,
    (curves, memory, telemetry): (
        Option<CurveView>,
        Option<MemoryShadowView>,
        Option<Telemetry>,
    ),
) -> Snapshot {
    let (jobs, live) = jobs.map_or((None, Vec::new()), |(seen, live)| (Some(seen), live));
    let hosts = list.hosts.into_iter();
    let sums = (curves.as_ref(), memory.as_ref());
    let hosts = hosts.map(|entry| host_seen(entry, &live, sums)).collect();
    Snapshot {
        jobs,
        hosts,
        curves,
        telemetry,
        memory,
    }
}

/// What a scrape shows a host as booked: its CPU and memory booked and free, the flat bookings of
/// its allocations, and the sums of the placer's walk that booked them.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Bookings {
    pub(super) cpu: Split,
    pub(super) memory: Split,
    pub(super) cpu_flat: u64,
    pub(super) memory_flat: u64,
    pub(super) cpu_sum: Option<SumView>,
    pub(super) memory_sum: Option<SumView>,
}

/// What `host` of `whole` CPU and memory has booked: its jobs' allocations among `live`, one that
/// books the whole host counted as its whole shape, and, for a resource the placer books of the
/// host by curve (`curves` for its CPU, `memory` for its memory judged by curve), the host's sum
/// now in its place. The flat bookings of the allocations are kept beside.
pub(super) fn bookings(
    host: &HostId,
    whole: (u64, u64),
    live: &[AllocationRecord],
    (curves, memory): (Option<&CurveView>, Option<&MemoryShadowView>),
) -> Bookings {
    let allocated = live.iter().filter(|allocation| &allocation.host == host);
    let allocated = allocated.map(|allocation| match allocation.booked {
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            ..
        } => (cpu_millis, memory_bytes),
        Booked::WholeHost => whole,
    });
    let add = |(cpu, memory): (u64, u64), (more_cpu, more_memory): (u64, u64)| {
        (
            cpu.saturating_add(more_cpu),
            memory.saturating_add(more_memory),
        )
    };
    let (cpu, flat_memory) = allocated.fold((0, 0), add);
    let cpu_sum = curves.and_then(|view| view.host_sums.get(host)).copied();
    let memory_sum = memory.and_then(|view| view.hosts.get(host));
    let memory_sum = memory_sum.and_then(|seen| seen.judged);
    Bookings {
        cpu: Split::of(whole.0, cpu_sum.map_or(cpu, |sum| sum.now)),
        memory: Split::of(whole.1, memory_sum.map_or(flat_memory, |sum| sum.now)),
        cpu_flat: cpu,
        memory_flat: flat_memory,
        cpu_sum,
        memory_sum,
    }
}

/// What `entry` has booked ([`bookings`]), with what else a scrape reads of it.
fn host_seen(
    entry: HostEntry,
    live: &[AllocationRecord],
    views: (Option<&CurveView>, Option<&MemoryShadowView>),
) -> HostSeen {
    let whole = (entry.shape.cpu_millis, entry.shape.memory_bytes);
    let booked = bookings(&entry.id, whole, live, views);
    // A lost host's agent is not known to be running: what it said of itself is not shown.
    let running = entry.state != Some(HostState::Lost);
    HostSeen {
        host: entry.id,
        cpu: booked.cpu,
        memory: booked.memory,
        cpu_flat: booked.cpu_flat,
        memory_flat: booked.memory_flat,
        cpu_sum: booked.cpu_sum,
        memory_sum: booked.memory_sum,
        mark: entry.mark,
        live: entry.state == Some(HostState::Live),
        cpu_pressure_some_usec: entry.cpu_pressure_some_usec,
        actions_oom_events: entry.actions_oom_events,
        host_swap_used_bytes: entry.host_swap_used_bytes,
        agent_version: entry.agent_version.filter(|_| running),
        agent_start_secs: entry.agent_start_secs.filter(|_| running),
        agent_rss_bytes: entry.agent_rss_bytes.filter(|_| running),
    }
}
