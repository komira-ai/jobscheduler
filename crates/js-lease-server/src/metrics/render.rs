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
    CurveView, HostErrors, HostMemoryShadow, MemoryShadowView, RECORD_OFFSETS_MS, RecordDefinition,
    RecordResource, SumView, TERM_OFFSETS_MS, TermTotals,
};
use js_sched_placer::telemetry::Telemetry;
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
    /// In thousandths of a core: booked is the host's sum now when the placer books it by curve,
    /// the sum of its allocations' flat bookings otherwise.
    pub(crate) cpu: Split,
    /// In bytes: booked is the host's memory sum now when the placer judges its memory by curve,
    /// the sum of its allocations' flat bookings otherwise.
    pub(crate) memory: Split,
    /// The sum of the host's allocations' flat bookings of CPU, in thousandths of a core.
    pub(crate) cpu_flat: u64,
    /// The sum of the host's allocations' flat bookings of memory, in bytes.
    pub(crate) memory_flat: u64,
    /// The host's CPU sum as the placer's last walk ended, for a host booked by curve.
    pub(crate) cpu_sum: Option<SumView>,
    /// The host's memory sum as the placer's last walk ended, for a host whose memory it judges by
    /// curve.
    pub(crate) memory_sum: Option<SumView>,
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
        let help = "The longest the oldest queued job had waited since its submit, of what the passes over the queued jobs found since the last scrape while an open host had CPU room for that job (on a host the placer books by curve, its sum fits the job's CPU curve from now, as a placement is tested; on any other, its booked CPU leaves the CPU the job asks for); 0 when none found such room. Each scrape sets it back.";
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
    let help = "How long each placed job of the class merge-queue waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds.";
    let merge_queue = &recorder.class_waits.merge_queue;
    histogram(
        &mut out,
        "js_queue_wait_merge_queue_seconds",
        help,
        merge_queue,
    );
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
    let help = "Refusals of a host to a queued job by the placement, by host and by the predicate that refused: cpu (CPU slack), cpu-curve (the curve hosts' check of their CPU sum over time), memory-curve (the memory hosts' check of their memory sum over time), memory-no-swap (a host whose memory is judged by curve and whose agent reports no swap behind it), predicted-memory (the load predicate's memory side), booked-memory (the flat memory guard), booked-open-files (a Mac's open-file budget), cold-cap (the cold leases admitted in this window reach the cap), or provider-down (the host's agent reports down a mount provider the job names). A job is counted once for each host that refused it, in each pass.";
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

/// The gauges of each host's CPU and memory, booked and free, and booked flat.
const PER_HOST: [PerHost; 6] = [
    PerHost {
        name: "js_host_cpu_booked_millicores",
        help: "CPU booked on each host, in thousandths of a core: on a host the placer books by curve, its sum now (its jobs' CPU curves at their own ages, the scheduler's other leases and the correction of its reading), a host the last walk did not offer (cordoned, draining or held) among them; on any other, the flat bookings of its allocations.",
        of: |host| host.cpu.booked,
    },
    PerHost {
        name: "js_host_cpu_free_millicores",
        help: "CPU free on each host, in thousandths of a core.",
        of: |host| host.cpu.free,
    },
    PerHost {
        name: "js_host_memory_booked_bytes",
        help: "Memory booked on each host: on a host whose memory the placer books by curve, its sum now (its jobs' memory curves at their own ages, the scheduler's other leases and the correction of its reading), a host the last walk did not offer (cordoned, draining or held) among them; on any other, the flat bookings of its allocations.",
        of: |host| host.memory.booked,
    },
    PerHost {
        name: "js_host_memory_free_bytes",
        help: "Memory free on each host, of what it may book.",
        of: |host| host.memory.free,
    },
    PerHost {
        name: "js_host_cpu_booked_flat_millicores",
        help: "CPU booked on each host by the flat bookings of its allocations, in thousandths of a core, whatever the host is booked by.",
        of: |host| host.cpu_flat,
    },
    PerHost {
        name: "js_host_memory_booked_flat_bytes",
        help: "Memory booked on each host by the flat bookings of its allocations, whatever the host is booked by.",
        of: |host| host.memory_flat,
    },
];

/// A gauge of each host that has a sum: its name, its help, and how it is read from a host.
struct PerSum {
    name: &'static str,
    help: &'static str,
    of: fn(&HostSeen) -> Option<String>,
}

/// How far ahead a sum first reaches its largest total, in seconds.
fn offset_of(sum: SumView) -> String {
    seconds(Duration::from_millis(sum.max_offset_ms))
}

/// The gauges of the largest total of each host's sum and where it is first reached: a line for
/// each host the placer books that resource of by curve.
const PER_SUM: [PerSum; 4] = [
    PerSum {
        name: "js_host_cpu_booked_max_millicores",
        help: "The largest total of each curve host's CPU sum over every offset ahead, as the last placement walk ended, in thousandths of a core; a host not booked by curve has no line.",
        of: |host| host.cpu_sum.map(|sum| sum.max.to_string()),
    },
    PerSum {
        name: "js_host_memory_booked_max_bytes",
        help: "The largest total of each host's memory sum over every offset ahead, as the last placement walk ended; a host whose memory is not booked by curve has no line.",
        of: |host| host.memory_sum.map(|sum| sum.max.to_string()),
    },
    PerSum {
        name: "js_host_cpu_booked_max_offset_seconds",
        help: "How far ahead, in seconds, the largest total of each curve host's CPU sum (js_host_cpu_booked_max_millicores) is first reached; a host not booked by curve has no line.",
        of: |host| host.cpu_sum.map(offset_of),
    },
    PerSum {
        name: "js_host_memory_booked_max_offset_seconds",
        help: "How far ahead, in seconds, the largest total of each host's memory sum (js_host_memory_booked_max_bytes) is first reached; a host whose memory is not booked by curve has no line.",
        of: |host| host.memory_sum.map(offset_of),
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
    for PerSum { name, help, of } in PER_SUM {
        family(out, name, "gauge", help);
        for host in &seen.hosts {
            if let Some(value) = of(host) {
                let host_label = label(host.host.as_str());
                let _ = writeln!(out, "{name}{{host=\"{host_label}\"}} {value}");
            }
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
/// and `on`): how each placement compared with what the memory sum would have placed,
/// each host's last reading and charge. They count; the memory sum on the hosts whose memory the
/// walk judges under `on` is the placer's.
fn memory_shadow(out: &mut String, view: &MemoryShadowView) {
    let name = "js_memory_remaining_max_placements_total";
    let help = "Placements of queued jobs by how the memory sum (each job its class's curve read at its own age, corrected by what its host reads, no margin) would have placed them (nothing is booked by this count): same, sooner (an earlier walk fitted a host the flat memory booking refused) or later (the job's curve did not fit the sum of the host it was placed on).";
    family(out, name, "counter", help);
    let verdicts = [
        ("same", view.remaining_same),
        ("sooner", view.remaining_sooner),
        ("later", view.remaining_later),
    ];
    for (verdict, count) in verdicts {
        let _ = writeln!(out, "{name}{{verdict=\"{verdict}\"}} {count}");
    }
    let help = "The time, summed over the placements counted sooner by the memory sum, from the first walk at which it fitted a host the flat memory booking refused to the placement, in milliseconds.";
    counter(
        out,
        "js_memory_remaining_max_sooner_milliseconds_total",
        help,
        view.remaining_sooner_ms,
    );
    type Of = fn(&HostMemoryShadow) -> Option<u64>;
    let per_host: &[(&str, &str, &str, Of)] = &[
        (
            "js_host_memory_measured_bytes",
            "gauge",
            "The memory each host's last reading showed in use (the whole host's non-file memory when its agent reports it), in bytes.",
            |seen| seen.measured_bytes,
        ),
        (
            "js_host_memory_remaining_max_bytes",
            "gauge",
            "The largest total of each host's memory sum (its jobs' curves, its other leases and the correction by what its reading showed), as the last placement walk ended, in bytes; a host with no fresh reading, or one refused for want of swap, has no line.",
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
    let name = "js_host_memory_no_swap";
    let help = "1 for each host the last placement walk refused every queued job for want of swap (memory-no-swap: its memory is judged by curve and its agent reports no swap behind its jobs), 0 for each other host the walk held to a memory capacity, and for each host it was not offered (cordoned, draining or held) whose memory a walk would judge by its sum; written under shadow and on only.";
    family(out, name, "gauge", help);
    for (host, seen) in &view.hosts {
        let refused = u8::from(seen.no_swap);
        let _ = writeln!(out, "{name}{{host=\"{}\"}} {refused}", label(host.as_str()));
    }
}

/// The families of what each host's predictions of its sums later met (`js_host_sum_prediction_*`
/// and `js_host_sum_predictions_total`): for each host, resource, offset ahead and definition,
/// what its first reading at or after the moment (within 15 s of it) showed less what its sum
/// predicted for the moment, summed with its sign and without it, and how many pairs. The
/// definitions are `survivor` (the sum placement reads, each point the mean over only the runs
/// that reached it) and `ended0` (the sum as placement once read it, a run that has ended counting
/// 0). Nothing is placed by them.
fn predictions(out: &mut String, predictions: &BTreeMap<HostId, HostErrors>) {
    let mut rows: Vec<(String, js_sched_placer::curves::Errors)> = Vec::new();
    for (host, errors) in predictions {
        let host = label(host.as_str());
        for resource in RecordResource::ALL {
            for (offset, ms) in RECORD_OFFSETS_MS.iter().enumerate() {
                for definition in RecordDefinition::ALL {
                    let labels = format!(
                        "host=\"{host}\",resource=\"{}\",offset_seconds=\"{}\",definition=\"{}\"",
                        resource.label(),
                        ms / 1000,
                        definition.label()
                    );
                    rows.push((labels, errors.of(resource, offset, definition)));
                }
            }
        }
    }
    let name = "js_host_sum_prediction_error_signed_sum";
    let help = "What each host's first reading at or after a moment (within 15 s of it) showed less what its sum predicted for the moment, summed over the pairs with its sign, in thousandths of a core for resource cpu and in bytes for memory. offset_seconds is how far ahead the prediction was made (0, 60, 300 or 900); definition is survivor (the sum placement reads, each point the mean over only the runs that reached it) or ended0 (the sum as placement once read it, a run that has ended counting 0). A placement on the host since the prediction drops it. Nothing is placed by it.";
    family(out, name, "gauge", help);
    for (labels, errors) in &rows {
        let _ = writeln!(out, "{name}{{{labels}}} {}", errors.signed);
    }
    let name = "js_host_sum_prediction_error_abs_sum_total";
    let help = "The distances between what each host's reading showed and what its sum predicted, summed over the pairs of js_host_sum_prediction_error_signed_sum without their sign, in the same units.";
    family(out, name, "counter", help);
    for (labels, errors) in &rows {
        let _ = writeln!(out, "{name}{{{labels}}} {}", errors.absolute);
    }
    let name = "js_host_sum_predictions_total";
    let help = "The pairs of js_host_sum_prediction_error_signed_sum: predictions a reading met within 15 s of their moment.";
    family(out, name, "counter", help);
    for (labels, errors) in &rows {
        let _ = writeln!(out, "{name}{{{labels}}} {}", errors.pairs);
    }
}

/// The families of the curve mode, written only when the placer reads curves (`shadow` or
/// `on`): the classes booking their curve and those booking flat, how many classes pass each of
/// the four checks, the largest total of each curve host's CPU sum (a host of none under
/// `shadow`, which books no curve) and what each host's predictions of its sums later met.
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
    predictions(out, &view.predictions);
    host_terms(out, &view.host_terms);
    let name = "js_host_cpu_booked_peak_millicores";
    let help = "The largest total of each curve host's CPU sum (its jobs' curves at their own ages and the reading's correction) at the last placement pass, in thousandths of a core: the figure of js_host_cpu_booked_max_millicores.";
    family(out, name, "gauge", help);
    for (host, peak) in &view.host_peaks {
        let _ = writeln!(out, "{name}{{host=\"{}\"}} {peak}", label(host.as_str()));
    }
}

/// The family of what each curve host's running jobs' CPU terms add up to by the history each is
/// read from (`js_host_cpu_terms_millicores`), now and 60 s ahead: a line for each host, source
/// a job is read from and offset.
fn host_terms(out: &mut String, terms: &BTreeMap<HostId, TermTotals>) {
    let name = "js_host_cpu_terms_millicores";
    let help = "What each curve host's running jobs' CPU terms added up to as the last placement walk began, in thousandths of a core, each term held to the host's cores, before what the scheduler holds beyond the jobs and the reading's correction: by source, the history each job is read from (class, its own class's curve; target, its target class's, its sibling actions'; kind, its kind's; flat, its flat figure for 62 s; named, its flat booking for its life), offset_seconds ahead (0 or 60). A source no job is read from has no line; under `shadow` no host has one.";
    family(out, name, "gauge", help);
    for (host, totals) in terms {
        let host = label(host.as_str());
        for (source, at) in totals {
            for (offset, total) in TERM_OFFSETS_MS.iter().zip(at) {
                let source = source.label();
                let seconds = offset / 1000;
                let labels =
                    format!("host=\"{host}\",source=\"{source}\",offset_seconds=\"{seconds}\"");
                let _ = writeln!(out, "{name}{{{labels}}} {total}");
            }
        }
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
