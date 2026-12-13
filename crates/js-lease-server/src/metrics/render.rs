//! The text a scrape answers: the snapshot it read and the events the recorder counted, in
//! the Prometheus text format, every family with its `HELP` and `TYPE` lines and in a fixed
//! order, so the same state renders the same text.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::sync::atomic::Ordering;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use js_jobs::JobState;
use js_registry::HostMark;
use js_sched_placer::curves::{
    CurveView, HELD_SLOTS, HeldCount, HostMemoryShadow, MemoryHeld, MemoryShadowView,
};
use js_sched_placer::telemetry::{FIT_BOUNDS_PERMILLE, Telemetry};
use js_types::HostId;

use super::{
    AGENT_ROUTES, Acquires, CALLBACK_RESULTS, FAILURE_CODES, Histogram, RETRY_OUTCOMES, Recorder,
    SUBMIT_PHASES, TABLES_FROM,
};
use super::{ends, placement, requests};
use crate::hosts::mark_text;

/// The states of jobs that have not ended, in the order they are written. A scrape reads no
/// ended job (what that would cost grows with the history the store keeps), so no ended state
/// is written.
const STATES: [&str; 4] = ["queued", "placed", "starting", "running"];

/// The slot of `state` in [`STATES`]; `None` for an ended state.
fn state_slot(state: JobState) -> Option<usize> {
    match state {
        JobState::Queued => Some(0),
        JobState::Placed => Some(1),
        JobState::Starting => Some(2),
        JobState::Running => Some(3),
        JobState::Succeeded
        | JobState::Failed
        | JobState::Cancelled
        | JobState::Lost
        | JobState::FailedToStart(_) => None,
    }
}

/// What a scrape read of the job tables: how many jobs are in each state, how long the
/// oldest queued job has waited (zero with none queued), how many completion callbacks are
/// pending, and each host that holds orphans ([`crate::orphans`]) with how many and how long
/// the oldest has been listed.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct JobsSeen {
    by_state: [u64; 4],
    oldest_queued: Duration,
    callbacks_pending: u64,
    orphans: Vec<(String, u64, Duration)>,
}

impl JobsSeen {
    /// Counts a job in `state`, submitted `waited` ago; a job that ended is not counted.
    pub(crate) fn count(&mut self, state: JobState, waited: Duration) {
        let Some(slot) = state_slot(state) else {
            return;
        };
        self.by_state[slot] += 1;
        if state == JobState::Queued {
            self.oldest_queued = self.oldest_queued.max(waited);
        }
    }

    /// Records that `pending` completion callbacks are pending.
    pub(crate) fn callbacks_pending(&mut self, pending: u64) {
        self.callbacks_pending = pending;
    }

    /// Records that `host` holds `count` orphans, the oldest listed for `oldest`.
    pub(crate) fn orphans(&mut self, host: &str, count: u64, oldest: Duration) {
        self.orphans.push((host.to_owned(), count, oldest));
    }
}

/// Booked and free, of one resource of a host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Split {
    pub(crate) booked: u64,
    pub(crate) free: u64,
}

impl Split {
    /// `booked` of `total`; none is free once all is booked (a CPU slack books past it).
    pub(crate) fn of(total: u64, booked: u64) -> Self {
        Self {
            booked,
            free: total.saturating_sub(booked),
        }
    }
}

/// What a scrape read of one host.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct HostSeen {
    pub(crate) host: HostId,
    /// In thousandths of a core.
    pub(crate) cpu: Split,
    /// In bytes.
    pub(crate) memory: Split,
    pub(crate) mark: Option<HostMark>,
    /// Whether the registry lists the host live: it said hello or beat within the grace.
    pub(crate) live: bool,
    /// The host's cumulative CPU pressure (some) time in microseconds, 0 when its agent does
    /// not measure it; `None` for a host with no load reported.
    pub(crate) cpu_pressure_some_usec: Option<u64>,
    /// How many times the OOM killer ran for the limit of the host's actions control group;
    /// `None` for a host that reported none.
    pub(crate) actions_oom_events: Option<u64>,
    /// The host's swap in use, in bytes, as of its newest reading; `None` for a host that
    /// reported none.
    pub(crate) host_swap_used_bytes: Option<u64>,
    /// The version of the agent program whose hello began the host's session; `None` for a
    /// host that reported none and for a lost host.
    pub(crate) agent_version: Option<String>,
    /// When that agent program started, in whole seconds since the Unix epoch; `None` for a
    /// host that reported none and for a lost host.
    pub(crate) agent_start_secs: Option<u64>,
    /// The agent process's own resident memory, in bytes, as of the host's newest reading;
    /// `None` for a host that reported none and for a lost host.
    pub(crate) agent_rss_bytes: Option<u64>,
}

/// What a scrape read: the job tables (`None` without the job service), the hosts, the curve
/// view of the placer (`None` under `--placement-curves off`; under `shadow` it has the class
/// counts and no host peaks), its memory shadow (`None` unless it runs, under `shadow` and
/// `on`) and the placer's telemetry (`None` without a placer).
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Snapshot {
    pub(crate) jobs: Option<JobsSeen>,
    pub(crate) hosts: Vec<HostSeen>,
    pub(crate) curves: Option<CurveView>,
    pub(crate) telemetry: Option<Telemetry>,
    pub(crate) memory: Option<MemoryShadowView>,
}

/// `value` as a label value: a backslash, a double quote and a line feed escaped.
pub(crate) fn label(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            other => out.push(other),
        }
    }
    out
}

/// A duration in seconds, as the text writes a number.
pub(super) fn seconds(value: Duration) -> String {
    value.as_secs_f64().to_string()
}

pub(super) fn family(out: &mut String, name: &str, kind: &str, help: &str) {
    let _ = writeln!(out, "# HELP {name} {help}\n# TYPE {name} {kind}");
}

fn histogram(out: &mut String, name: &str, help: &str, histogram: &Histogram) {
    family(out, name, "histogram", help);
    let (below, count, sum_micros) = histogram.read();
    for (le, seen) in below {
        let _ = writeln!(out, "{name}_bucket{{le=\"{le}\"}} {seen}");
    }
    let sum = Duration::from_micros(sum_micros);
    let _ = writeln!(out, "{name}_bucket{{le=\"+Inf\"}} {count}");
    let _ = writeln!(out, "{name}_sum {}", seconds(sum));
    let _ = writeln!(out, "{name}_count {count}");
}

fn submit_phases(out: &mut String, recorder: &Recorder) {
    let name = "js_submit_phase_seconds";
    let help = "How long each phase of each SubmitJob call took, by phase: validation (the checks of the job), get (the read of its id, for a job with one), admission (for a job not yet held), insert-checkout (of the insert, getting connections of the store's pool), insert-transaction (the rest of the insert) or note-inserted (the placer told of the job, never waiting for a pass). A call is timed in each phase it reaches, whatever the answer.";
    family(out, name, "histogram", help);
    for (phase, histogram) in SUBMIT_PHASES.iter().zip(&recorder.submit_phases) {
        requests::series(out, name, ("phase", phase), histogram);
    }
}

pub(super) fn counter(out: &mut String, name: &str, help: &str, value: u64) {
    family(out, name, "counter", help);
    let _ = writeln!(out, "{name} {value}");
}

/// The text of a scrape that read `seen`, with the events `recorder` counted.
pub(crate) fn render(seen: &Snapshot, recorder: &Recorder) -> String {
    let mut out = String::new();
    if let Some(jobs) = &seen.jobs {
        family(
            &mut out,
            "js_jobs",
            "gauge",
            "Jobs in the job tables that have not ended, by state: queued, placed, starting or running.",
        );
        for (state, count) in STATES.iter().zip(jobs.by_state) {
            let _ = writeln!(out, "js_jobs{{state=\"{state}\"}} {count}");
        }
        let oldest = "js_queue_oldest_age_seconds";
        let help =
            "How long the oldest queued job has waited since its submit; 0 with none queued.";
        family(&mut out, oldest, "gauge", help);
        let _ = writeln!(out, "{oldest} {}", seconds(jobs.oldest_queued));
        let [longest, with_room] = recorder.take_oldest_queued();
        let name = "js_queue_oldest_age_seconds_max";
        let help = "The longest the oldest queued job had waited since its submit, of what each pass over the queued jobs found before placing since the last scrape and of this scrape's own reading; each scrape sets it back.";
        family(&mut out, name, "gauge", help);
        let longest = longest.max(jobs.oldest_queued);
        let _ = writeln!(out, "{name} {}", seconds(longest));
        let name = "js_queue_oldest_age_seconds_while_free_cpu";
        let help = "The longest the oldest queued job had waited since its submit, of what the passes over the queued jobs found since the last scrape while an open host had room on its booked CPU for that job; 0 when none found such room. Each scrape sets it back.";
        family(&mut out, name, "gauge", help);
        let _ = writeln!(out, "{name} {}", seconds(with_room));
        let pending = "js_callback_pending";
        let help = "Completion callbacks of ended jobs not yet delivered, abandoned or expired; one past its deadline counts until a try finds it expired.";
        family(&mut out, pending, "gauge", help);
        let _ = writeln!(out, "{pending} {}", jobs.callbacks_pending);
        orphans(&mut out, &jobs.orphans);
    }
    let placed = recorder.placed.load(Ordering::Relaxed);
    let help = "Queued jobs placed on a host.";
    counter(&mut out, "js_job_placements_total", help, placed);
    let help = "How long each placed job waited in the queue, from its submit to its placement.";
    histogram(
        &mut out,
        "js_queue_wait_seconds",
        help,
        &recorder.queue_wait,
    );
    let help = "How long each placed job of the class release waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds.";
    let release = &recorder.class_waits.release;
    histogram(&mut out, "js_queue_wait_release_seconds", help, release);
    let help = "How long each placed job of the class pr-check waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds.";
    let pr_check = &recorder.class_waits.pr_check;
    histogram(&mut out, "js_queue_wait_pr_check_seconds", help, pr_check);
    super::start::write(&mut out, recorder);
    let name = "js_job_start_failures_total";
    let help = "Jobs that failed to start, by failure code.";
    family(&mut out, name, "counter", help);
    for (code, count) in FAILURE_CODES.iter().zip(&recorder.start_failures) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{code=\"{code}\"}} {count}");
    }
    let lost = recorder.lost.load(Ordering::Relaxed);
    let help = "Jobs lost with their host or container.";
    counter(&mut out, "js_jobs_lost_total", help, lost);
    let name = "js_job_retries_total";
    let help = "Attempts of jobs that ended in a way that retries and were followed by another, by how they ended: start-failed (a start failure of the host's), host-lost, memory (a kill at the job's own memory limit, run again with more memory outside its retry policy) or host-memory (the kernel ended it for its host's memory, retried whatever the retry policy and however often).";
    family(&mut out, name, "counter", help);
    for (outcome, count) in RETRY_OUTCOMES.iter().zip(&recorder.retries) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{outcome=\"{outcome}\"}} {count}");
    }
    let exhausted = recorder.attempts_exhausted.load(Ordering::Relaxed);
    let help =
        "Jobs that ended in a way that retries with no attempt left under their retry policy.";
    counter(&mut out, "js_job_attempts_exhausted_total", help, exhausted);
    recorder.absent.render(&mut out);
    ends::write(&mut out, &recorder.ends);
    let failed = recorder.store_write_failures.load(Ordering::Relaxed);
    let help = "Passes over the job tables the server makes itself (the job pass, a placement, a heartbeat's job listing) that failed, so their write did not commit.";
    counter(&mut out, "js_store_write_failures_total", help, failed);
    let help = "How long each job pass of the tick took.";
    histogram(
        &mut out,
        "js_job_pass_duration_seconds",
        help,
        &recorder.job_pass,
    );
    let name = "js_job_tables_total";
    let help = "Passes over the queued jobs, by where each took the job tables from: read from the store, kept from the last read with no write since, kept with the jobs this server's submits recorded since added to them, or brought up to date from the store's feed with the rows that changed since the last read.";
    family(&mut out, name, "counter", help);
    for (from, count) in TABLES_FROM.iter().zip(&recorder.job_tables) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{from=\"{from}\"}} {count}");
    }
    submit_phases(&mut out, recorder);
    callbacks(&mut out, recorder);
    refusals(&mut out, recorder);
    start_refusals(&mut out, recorder);
    recorder.streaks.render(&mut out);
    bodies_too_large(&mut out, recorder);
    unknown(&mut out, recorder);
    acquires(&mut out, recorder);
    requests::write(&mut out, &recorder.requests);
    hosts(&mut out, seen);
    placement::write(&mut out, seen);
    if let Some(view) = &seen.curves {
        curves(&mut out, view);
    }
    if let Some(view) = &seen.memory {
        memory_shadow(&mut out, view);
    }
    out
}

fn callbacks(out: &mut String, recorder: &Recorder) {
    let name = "js_callback_deliveries_total";
    let help = "Tries of jobs' completion callbacks whose answer was recorded, by result: delivered (a 2xx), abandoned (a 410), failed (any other status, a timeout, a refused connection, a redirect or a name that did not resolve) or refused-address (the address rule refused an address of the receiver, and nothing was sent).";
    family(out, name, "counter", help);
    for (result, count) in CALLBACK_RESULTS.iter().zip(&recorder.callbacks) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{result=\"{result}\"}} {count}");
    }
}

fn refusals(out: &mut String, recorder: &Recorder) {
    let name = "js_placement_refusals_total";
    let help = "Refusals of a host to a queued job by the placement, by host and by the predicate that refused: cpu (CPU slack), cpu-curve (the curve hosts' slot-by-slot CPU check), memory-curve (the memory hosts' remaining-maximum check), predicted-memory (the load predicate's memory side), booked-memory (the flat memory guard), booked-open-files (a Mac's open-file budget), cold-cap or unread-cpu (a quarter of the host's cores of jobs no reading covers yet), or provider-down (the host's agent reports down a mount provider the job names). A job is counted once for each host that refused it, in each pass.";
    family(out, name, "counter", help);
    for ((host, reason), count) in recorder.refusals() {
        let host = label(&host);
        let _ = writeln!(out, "{name}{{host=\"{host}\",reason=\"{reason}\"}} {count}");
    }
}

fn start_refusals(out: &mut String, recorder: &Recorder) {
    let name = "js_agent_start_refusals_total";
    let help = "Job starts a host's agent refused, by host and refusal code (the agent's code, or other), counted when the refusal is recorded, whether the job then goes back to the queue or fails.";
    family(out, name, "counter", help);
    for ((host, code), count) in recorder.start_refusals() {
        let host = label(&host);
        let _ = writeln!(out, "{name}{{host=\"{host}\",code=\"{code}\"}} {count}");
    }
}

fn bodies_too_large(out: &mut String, recorder: &Recorder) {
    let name = "js_agent_bodies_too_large_total";
    let help = "Agents' hellos and heartbeats refused 413 body-too-large, their body over the cap the server reads (65536 bytes), by route. The agent ends at such an answer, so each is an agent that stopped.";
    family(out, name, "counter", help);
    for (route, count) in AGENT_ROUTES.iter().zip(&recorder.bodies_too_large) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{route=\"{route}\"}} {count}");
    }
}

/// The hosts that hold orphans now, each with how many and how long the oldest has been
/// listed: a host is written only while it holds one, so either gauge above 0 is a host that
/// takes no new job.
fn orphans(out: &mut String, held: &[(String, u64, Duration)]) {
    let count = "js_host_orphans";
    let help = "Jobs a host lists that the job store holds no record of (its orphans), by host, written only for a host that holds one. While it does, the host takes no new job: see docs/runbooks/orphan-jobs.md.";
    family(out, count, "gauge", help);
    for (host, held, _) in held {
        let _ = writeln!(out, "{count}{{host=\"{}\"}} {held}", label(host));
    }
    let age = "js_host_oldest_orphan_age_seconds";
    let help = "How long the oldest orphan of a host has been listed, by the store's clock, by host, written only for a host that holds one.";
    family(out, age, "gauge", help);
    for (host, _, oldest) in held {
        let _ = writeln!(
            out,
            "{age}{{host=\"{}\"}} {}",
            label(host),
            seconds(*oldest)
        );
    }
}

fn unknown(out: &mut String, recorder: &Recorder) {
    let (found, guarded) = recorder.unknown();
    let name = "js_unknown_jobs_found_total";
    let help = "Jobs a host's heartbeat listed that the store holds no record of, by host, each counted once, at the beat that first listed it. They are kept running as orphans of the host, which takes no job while it lists one.";
    family(out, name, "counter", help);
    for (host, count) in found {
        let host = label(&host);
        let _ = writeln!(out, "{name}{{host=\"{host}\"}} {count}");
    }
    let name = "js_unknown_listing_guarded_total";
    let help = "Heartbeats whose listing was more than half jobs the store holds no record of, by host: the reply told the host to stop nothing but the orphans an operator ended (a stop already in its dispatch queue is still handed out). Any rise means the store may have lost or rolled back its tables.";
    family(out, name, "counter", help);
    for (host, count) in guarded {
        let host = label(&host);
        let _ = writeln!(out, "{name}{{host=\"{host}\"}} {count}");
    }
}

fn acquires(out: &mut String, recorder: &Recorder) {
    let pools = recorder.acquires();
    let asked = "js_acquires_total";
    let help = "Launches the scaler ran, by pool, whatever their answer.";
    family(out, asked, "counter", help);
    for (pool, seen) in &pools {
        let _ = writeln!(out, "{asked}{{pool=\"{}\"}} {}", label(pool), seen.asked);
    }
    let over = "js_acquire_failovers_total";
    let help = "Launches refused for capacity or quota, after which the scaler tries another offer, by pool.";
    family(out, over, "counter", help);
    for (pool, seen) in &pools {
        let _ = writeln!(
            out,
            "{over}{{pool=\"{}\"}} {}",
            label(pool),
            seen.failed_over
        );
    }
}

/// A gauge of each host: its name, its help, and how it is read from a host.
struct PerHost {
    name: &'static str,
    help: &'static str,
    of: fn(&HostSeen) -> u64,
}

/// The gauges of each host's CPU and memory, booked and free.
const PER_HOST: [PerHost; 4] = [
    PerHost {
        name: "js_host_cpu_booked_millicores",
        help: "CPU booked on each host, in thousandths of a core.",
        of: |host| host.cpu.booked,
    },
    PerHost {
        name: "js_host_cpu_free_millicores",
        help: "CPU free on each host, in thousandths of a core.",
        of: |host| host.cpu.free,
    },
    PerHost {
        name: "js_host_memory_booked_bytes",
        help: "Memory booked on each host.",
        of: |host| host.memory.booked,
    },
    PerHost {
        name: "js_host_memory_free_bytes",
        help: "Memory free on each host, of what it may book.",
        of: |host| host.memory.free,
    },
];

fn hosts(out: &mut String, seen: &Snapshot) {
    for PerHost { name, help, of } in PER_HOST {
        family(out, name, "gauge", help);
        for host in &seen.hosts {
            let host_label = label(host.host.as_str());
            let _ = writeln!(out, "{name}{{host=\"{host_label}\"}} {}", of(host));
        }
    }
    let name = "js_host_whole_mark";
    let help =
        "1 for each host set aside whole, by its mark: reserved, held, draining or releasing.";
    family(out, name, "gauge", help);
    let marked = seen
        .hosts
        .iter()
        .filter_map(|host| host.mark.map(|mark| (host, mark)));
    for (host, mark) in marked {
        let (host, state) = (label(host.host.as_str()), mark_text(mark));
        let _ = writeln!(out, "{name}{{host=\"{host}\",state=\"{state}\"}} 1");
    }
}

/// The families of the memory shadow, written only while it runs (`--placement-curves shadow`
/// and `on`): how each placement compared with a booking that follows the classes' memory
/// curves and with one that charges each job its remaining maximum, and each host's projected
/// memory and remaining-maximum charge, the projection against its readings, the placements the
/// memory charge admitted under `on` that the shadow refused, and what each prediction of a host's
/// or a running job's memory later met ([`memory_held`]). They count; the booking by remaining
/// maximum on the named hosts under `on` is the placer's.
fn memory_shadow(out: &mut String, view: &MemoryShadowView) {
    let name = "js_memory_curve_placements_total";
    let help = "Placements of queued jobs by how a booking that follows the classes' memory curves would have placed them (shadow only, nothing is booked by it): same, sooner (an earlier walk fitted a host the flat memory booking refused) or later (the curve would not have fitted the host the flat booking chose).";
    family(out, name, "counter", help);
    let verdicts = [
        ("same", view.same),
        ("sooner", view.sooner),
        ("later", view.later),
    ];
    for (verdict, count) in verdicts {
        let _ = writeln!(out, "{name}{{verdict=\"{verdict}\"}} {count}");
    }
    let help = "The time, summed over the placements counted sooner, from the first walk at which the memory curve fitted a host the flat memory booking refused to the placement, in milliseconds.";
    counter(
        out,
        "js_memory_curve_sooner_milliseconds_total",
        help,
        view.sooner_ms,
    );
    let help = "Placements of queued jobs under --placement-curves on that the memory charge admitted on a host whose memory it judges and the memory shadow's per-slot projection refused (counted later too): the two charge a job by one rule, so a count here is a class the shadow books flat (too few scored runs, or a held-out miss) or a defect in one of the two.";
    counter(
        out,
        "js_memory_curve_on_admitted_shadow_refused_total",
        help,
        view.on_admitted_shadow_refused,
    );
    let name = "js_memory_remaining_max_placements_total";
    let help = "Placements of queued jobs by how a booking of each running job's remaining maximum memory would have placed them (nothing is booked by this count): same, sooner (an earlier walk fitted a host the flat memory booking refused) or later (the remaining maximum would not have fitted the host the flat booking chose).";
    family(out, name, "counter", help);
    let verdicts = [
        ("same", view.remaining_same),
        ("sooner", view.remaining_sooner),
        ("later", view.remaining_later),
    ];
    for (verdict, count) in verdicts {
        let _ = writeln!(out, "{name}{{verdict=\"{verdict}\"}} {count}");
    }
    let help = "The time, summed over the placements counted sooner by the remaining maximum, from the first walk at which it fitted a host the flat memory booking refused to the placement, in milliseconds.";
    counter(
        out,
        "js_memory_remaining_max_sooner_milliseconds_total",
        help,
        view.remaining_sooner_ms,
    );
    type Of = fn(&HostMemoryShadow) -> Option<u64>;
    let per_host: &[(&str, &str, &str, Of)] = &[
        (
            "js_host_memory_projected_bytes",
            "gauge",
            "What each host's live jobs are projected to hold now by their classes' memory curves (their flat memory booking where a class has none), as the last placement walk found it, in bytes.",
            |seen| Some(seen.projected_bytes),
        ),
        (
            "js_host_memory_measured_bytes",
            "gauge",
            "The memory each host's last reading showed in use (the whole host's non-file memory when its agent reports it), in bytes.",
            |seen| seen.measured_bytes,
        ),
        (
            "js_host_memory_projection_checks_total",
            "counter",
            "Readings of each host compared with the memory projection the walk before them made of their moment.",
            |seen| Some(seen.checks),
        ),
        (
            "js_host_memory_projection_low_total",
            "counter",
            "Readings of each host that showed more memory in use than the projection the walk before them made of their moment.",
            |seen| Some(seen.too_low),
        ),
        (
            "js_host_memory_projection_short_bytes_total",
            "counter",
            "What each host's readings showed beyond the projection, summed over the readings counted in js_host_memory_projection_low_total, in bytes.",
            |seen| Some(seen.short_bytes),
        ),
        (
            "js_host_memory_remaining_max_bytes",
            "gauge",
            "What each host's live jobs are charged now by their remaining maximum memory (the host's remaining maximum charge), as the last placement walk ended, in bytes; a host with no fresh reading has no line, as it books flat then.",
            |seen| seen.remaining_bytes,
        ),
    ];
    for &(name, kind, help, of) in per_host {
        family(out, name, kind, help);
        for (host, seen) in &view.hosts {
            if let Some(value) = of(seen) {
                let _ = writeln!(out, "{name}{{host=\"{}\"}} {value}", label(host.as_str()));
            }
        }
    }
    memory_held(out, &view.held);
}

/// The families of step A of `docs/design/memory-host-charge.md`, written with the memory
/// shadow's: for each host, charge and slot ahead, what was held over what was predicted, and
/// the pairs in which it was above and by how much, for the hosts' charges
/// (`js_host_memory_held_*`) and for the running jobs' own rows (`js_job_memory_held_*`).
fn memory_held(out: &mut String, held: &MemoryHeld) {
    let series = [
        (
            "js_host_memory_held",
            "each host's memory charge H(k) as a placement walk ended, against the host's first reading at or after the moment slot k ahead is for (within 15 s of it), counted only while no job was placed on the host since the prediction",
            &held.hosts,
        ),
        (
            "js_job_memory_held",
            "each running job's own row at slot k ahead as a placement walk ended, against the job's first report from its host at or after the moment slot k ahead is for (within 15 s of it), whatever was placed since",
            &held.jobs,
        ),
    ];
    for (prefix, what, hosts) in series {
        let mut rows: Vec<(String, &HeldCount)> = Vec::new();
        for (host, pairs) in hosts {
            let host = label(host.as_str());
            for (charge, counts) in [("today", &pairs.today), ("mean", &pairs.mean)] {
                for (slot, count) in HELD_SLOTS.iter().zip(counts) {
                    let labels = format!("host=\"{host}\",slot=\"{slot}\",charge=\"{charge}\"");
                    rows.push((labels, count));
                }
            }
        }
        let name = format!("{prefix}_over_predicted");
        let help = format!(
            "What was held over what was predicted, one observation per pair (a prediction of 0 taken as one byte): {what}. charge is today (the memory charge the walk judges) or mean (the recency-weighted mean of the classes' recent runs, with no margin); slot is the memory slot ahead: 0, 8, 32, 64, 90 or 119, that is now, 16 s, 64 s, 128 s, 960 s and from 1888 s on. Nothing is placed by it."
        );
        family(out, &name, "histogram", &help);
        for (labels, count) in &rows {
            let mut below = 0;
            for (bound, seen) in FIT_BOUNDS_PERMILLE.iter().zip(&count.ratio.counts) {
                below += seen;
                let le = placement::decimal(*bound);
                let _ = writeln!(out, "{name}_bucket{{{labels},le=\"{le}\"}} {below}");
            }
            let total = count.ratio.count();
            let _ = writeln!(out, "{name}_bucket{{{labels},le=\"+Inf\"}} {total}");
            let sum = placement::decimal(count.ratio.sum_permille);
            let _ = writeln!(out, "{name}_sum{{{labels}}} {sum}");
            let _ = writeln!(out, "{name}_count{{{labels}}} {total}");
        }
        let name = format!("{prefix}_above_total");
        let help = format!(
            "The pairs of {prefix}_over_predicted in which what was held was above what was predicted."
        );
        family(out, &name, "counter", &help);
        for (labels, count) in &rows {
            let _ = writeln!(out, "{name}{{{labels}}} {}", count.above);
        }
        let name = format!("{prefix}_above_bytes_total");
        let help = format!(
            "What was held beyond what was predicted, in bytes, summed over the pairs counted in {prefix}_above_total."
        );
        family(out, &name, "counter", &help);
        for (labels, count) in &rows {
            let _ = writeln!(out, "{name}{{{labels}}} {}", count.above_bytes);
        }
    }
}

/// The families of the curve mode, written only when the placer reads curves (`shadow` or
/// `on`): the classes booking their curve and those booking flat, how many classes pass each of
/// the four checks, and the fullest booked slot of each curve host (a host of none under
/// `shadow`, which books no curve).
fn curves(out: &mut String, view: &CurveView) {
    let name = "js_curve_classes";
    let help = "Job classes with a profile, by how they are booked: curve (a CPU run kept, booked by their CPU curve under `on`) or flat (no CPU run kept, booked their flat number).";
    family(out, name, "gauge", help);
    let _ = writeln!(out, "{name}{{state=\"curve\"}} {}", view.curve_classes);
    let _ = writeln!(out, "{name}{{state=\"flat\"}} {}", view.flat_classes);
    let name = "js_curve_class_checks";
    let help = "Job classes with a profile that pass each of the four checks of their CPU curve (scored, shaped, calibrated, usable) and all four (all); the checks measure the curves and gate none.";
    family(out, name, "gauge", help);
    let checks = &view.checks;
    for (check, classes) in [
        ("all", checks.all),
        ("calibrated", checks.calibrated),
        ("scored", checks.scored),
        ("shaped", checks.shaped),
        ("usable", checks.usable),
    ] {
        let _ = writeln!(out, "{name}{{check=\"{check}\"}} {classes}");
    }
    let name = "js_memory_curve_classes";
    let help = "Job classes with a profile, by whether their memory profile has kept a run: curve (charged their memory curve at their age on the memory curve hosts under `on`) or flat (none kept, charged their flat memory booking).";
    family(out, name, "gauge", help);
    let _ = writeln!(
        out,
        "{name}{{state=\"curve\"}} {}",
        view.memory_curve_classes
    );
    let _ = writeln!(out, "{name}{{state=\"flat\"}} {}", view.memory_flat_classes);
    let name = "js_memory_curve_class_checks";
    let help = "Job classes with a profile that pass each of the six checks of their memory curve (scored, shaped, held_out, exact_peak, series_whole, spread) and all six with the kill window (all); the checks measure the curves and gate none.";
    family(out, name, "gauge", help);
    let checks = &view.memory_checks;
    for (check, classes) in [
        ("all", checks.all),
        ("exact_peak", checks.exact_peak),
        ("held_out", checks.held_out),
        ("scored", checks.scored),
        ("series_whole", checks.series_whole),
        ("shaped", checks.shaped),
        ("spread", checks.spread),
    ] {
        let _ = writeln!(out, "{name}{{check=\"{check}\"}} {classes}");
    }
    let name = "js_host_cpu_booked_peak_millicores";
    let help = "The fullest slot of each curve host's booked CPU curve at the last placement pass, in thousandths of a core; js_host_cpu_booked_millicores stays the sum of flat bookings.";
    family(out, name, "gauge", help);
    for (host, peak) in &view.host_peaks {
        let _ = writeln!(out, "{name}{{host=\"{}\"}} {peak}", label(host.as_str()));
    }
}

impl Recorder {
    /// The callback answers counted, by result, in the order of [`CALLBACK_RESULTS`].
    #[cfg(test)]
    pub(crate) fn callbacks(&self) -> [u64; 4] {
        self.callbacks
            .each_ref()
            .map(|count| count.load(Ordering::Relaxed))
    }

    /// The starts an agent refused, by host and refusal code label.
    pub(super) fn start_refusals(&self) -> BTreeMap<(String, String), u64> {
        self.start_refusals
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The jobs unknown to the store first listed, and the beats the guard held, each by
    /// host.
    pub(super) fn unknown(&self) -> (BTreeMap<String, u64>, BTreeMap<String, u64>) {
        let read = |counts: &Mutex<BTreeMap<String, u64>>| {
            counts
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .clone()
        };
        (read(&self.unknown_found), read(&self.unknown_guarded))
    }

    /// The refusals counted, by host and reason.
    pub(super) fn refusals(&self) -> BTreeMap<(String, &'static str), u64> {
        self.refusals
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The pools the scaler asked a provider for, each with what it asked.
    pub(super) fn acquires(&self) -> BTreeMap<String, Acquires> {
        self.acquires
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}
