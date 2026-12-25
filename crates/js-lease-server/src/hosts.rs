//! `GET /v1/hosts`: the hosts the server lists, whichever source they come from.
//!
//! [`listing_with_rows`] reads them once for both the JSON route and the job service's `ListHosts`:
//! the route writes the [`HostList`] as its body, and the job service maps the same entries
//! to its own messages.

use std::collections::{BTreeMap, BTreeSet};

use js_agent_wire::Taint;
use js_caps::{
    COMPRESSOR, FULL_DISK_ACCESS, LOCAL_MOUNTS, MEMORY_CAP_BYTES, SWAP_BYTES, UNIX_SOCKETS,
    VM_MOUNTS, ZSWAP,
};
use js_jobs::{HOST_JOB_TAINT, NodeRecord, ScaleMark};
use js_registry::{HostMark, HostState, HostView, LoadSeconds};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, MemoryHeadroom, Shape};

use crate::api::Shared;
use crate::node_rows::{self, Seen};
use crate::sched::map::lease_text as sched_lease_text;
use crate::util::blocking;
use serde::{Serialize, Serializer};
use tracing::warn;

/// The body of `GET /v1/hosts`.
#[derive(Debug, Serialize)]
pub(crate) struct HostList {
    pub(crate) hosts: Vec<HostEntry>,
}

/// The shape of a host: what a lease on it holds.
#[derive(Debug, Serialize)]
pub(crate) struct ShapeView {
    pub(crate) cpu_millis: u64,
    pub(crate) memory_bytes: u64,
    pub(crate) gpus: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) gpu_class: Option<String>,
    /// Bytes of scratch disk the host books; left out when it books none, so a body for
    /// a host without disk reads as before.
    #[serde(skip_serializing_if = "is_zero")]
    pub(crate) disk_bytes: u64,
}

fn is_zero(value: &u64) -> bool {
    *value == 0
}

/// The memory of a host, or of a pool's floor, as an operator reads it: what was
/// configured, the percent of it that may be booked, and what that comes to (the
/// `memory_bytes` of a host's `shape`; the placement engine books no more than this).
#[derive(Debug, Serialize)]
pub(crate) struct MemoryView {
    pub(crate) configured_bytes: u64,
    pub(crate) schedulable_percent: u8,
    pub(crate) bookable_bytes: u64,
}

impl MemoryView {
    pub(crate) fn of(memory: MemoryHeadroom) -> Self {
        Self {
            configured_bytes: memory.configured_bytes(),
            schedulable_percent: memory.percent().get(),
            bookable_bytes: memory.bookable_bytes(),
        }
    }
}

/// Where a host comes from, written `registered`: every host the server lists said hello.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Source {
    /// A host that said hello.
    Registered,
}

/// One host. `source` says where it comes from (`registered`: a host that said hello). The
/// remaining fields are what the registry knows of its session. The id, the source, the state and the mark
/// are held typed and written as text, so a reader other than the body reads them as they
/// are.
#[derive(Debug, Serialize)]
pub(crate) struct HostEntry {
    #[serde(serialize_with = "id_text")]
    pub(crate) id: HostId,
    pub(crate) source: Source,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "state_named"
    )]
    pub(crate) state: Option<HostState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    lost: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    phase: Option<String>,
    pub(crate) shape: ShapeView,
    pub(crate) memory: MemoryView,
    pub(crate) capabilities: BTreeMap<String, String>,
    pub(crate) labels: BTreeMap<String, String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) agent_version: Option<String>,
    /// The host's swap size in bytes, as the hello of its session or a heartbeat since reported
    /// it; not written for a host whose agent reported none. Swap is never room: nothing books it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) swap_bytes: Option<u64>,
    /// When the agent program of the host's session started, in whole seconds since the Unix
    /// epoch, as its hello reported it; not written for a host whose agent reported none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) agent_start_secs: Option<u64>,
    /// Set for a registered host: it has work to finish, so it takes no new work yet.
    #[serde(skip_serializing_if = "Option::is_none")]
    releasing: Option<bool>,
    /// Set for a registered host that reported a taint: `{reason, run_id?, check?}`. It
    /// is sent no start and takes no new run.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) taint: Option<Taint>,
    /// Set for a registered host that is set aside: `reserved` for a waiting whole-node
    /// request, `held` while a whole-node request is committed on it, `draining` and
    /// `releasing` while it is being scaled away.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "mark_named")]
    pub(crate) mark: Option<HostMark>,
    /// The request a reserved host is set aside for.
    #[serde(skip_serializing_if = "Option::is_none")]
    reserved_for: Option<String>,
    /// When the host a reservation is draining is expected to be drained at the latest, in
    /// milliseconds. Reaching it gives nothing up: the mark stays until its request is placed
    /// or cancelled, or the host goes.
    #[serde(skip_serializing_if = "Option::is_none")]
    drain_deadline_ms: Option<u64>,
    /// Set for a registered host that is cordoned: when the cordon lapses, and its holder when
    /// it has one. A host's own cordon (its agent's update, or `js-agent cordon`) lapses by
    /// itself within the last `lease_secs` it asked for (at most 3600 s from its last
    /// extension) once its requester is gone; an operator's lasts the length it was set for
    /// (at most seven days). The host's own `:uncordon`, or the operator's `UncordonHost`,
    /// lifts it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) cordon: Option<CordonListed>,
    /// How many jobs the host lists that the job store holds no record of (its orphans,
    /// [`crate::orphans`]): while it lists one the host takes no new job. Not written when
    /// it is 0.
    #[serde(skip_serializing_if = "no_orphans")]
    pub(crate) orphans: u32,
    /// Set for a registered host whose latest heartbeat carried a load: the reading of
    /// its actions control group.
    #[serde(skip_serializing_if = "Option::is_none")]
    load: Option<LoadView>,
    /// The host's cumulative CPU pressure (some) time in microseconds, from the same load: 0
    /// when its agent does not measure it. `/metrics` reads it; the body does not list it.
    #[serde(skip)]
    pub(crate) cpu_pressure_some_usec: Option<u64>,
    /// How many times the OOM killer ran for the limit of the host's actions control group,
    /// as of the same load. `/metrics` reads it; the body does not list it.
    #[serde(skip)]
    pub(crate) actions_oom_events: Option<u64>,
    /// The host's swap in use, in bytes, as of the same load. `/metrics` reads it; the body
    /// does not list it.
    #[serde(skip)]
    pub(crate) host_swap_used_bytes: Option<u64>,
    /// The agent process's own resident memory, in bytes, as of the same load. `/metrics` reads
    /// it; the body does not list it.
    #[serde(skip)]
    pub(crate) agent_rss_bytes: Option<u64>,
}

/// The cordon of a listed host: when it lapses, and who holds it when a holder placed or took
/// it.
#[derive(Debug, Serialize)]
pub(crate) struct CordonListed {
    pub(crate) expires_at_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) holder: Option<String>,
}

/// The latest load of a host, in the units its field names state. It is what the agent
/// measured and sent, not an estimate: CPU time is a counter, so a rate is the difference
/// of two readings over the difference of their `mono_usec`.
#[derive(Debug, Serialize)]
struct LoadView {
    /// The reading's number within the agent's process.
    seq: u64,
    /// The agent's monotonic clock at the reading, in microseconds.
    mono_usec: u64,
    /// Cumulative CPU busy time of the whole host, in microseconds (the actions cgroup's
    /// CPU time from an agent of an earlier release, which sends no host counter).
    cpu_usage_usec: u64,
    /// Memory in use by the actions, in bytes.
    memory_working_set_bytes: u64,
    /// Active file cache, in bytes.
    memory_active_file_bytes: u64,
    /// Whether the actions cgroup has a CPU limit.
    actions_cpu_limited: bool,
    /// Leases (`term-seq`) that ran the whole window since the previous reading.
    covered: Vec<String>,
    /// When each running lease started, in microseconds on the agent's clock.
    lease_clocks: Vec<LeaseClockView>,
    /// Closed lease-minutes.
    minutes: Vec<LeaseMinuteView>,
    /// Busy CPU of the whole host for each second the agent sampled, in thousandths of a
    /// core, oldest first; left out when the agent sent none (`--host-second-samples` is not
    /// given). Telemetry: nothing places or sizes by it.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    second_cpu_millis: Vec<u32>,
    /// The share of each of those seconds in which some task of the host waited for a CPU,
    /// in thousandths, oldest first; left out when the host has no pressure files or the
    /// agent sent none. It pairs with `second_cpu_millis` by position only when the two lists
    /// have the same length.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    second_cpu_pressure_some_permille: Vec<u16>,
}

#[derive(Debug, Serialize)]
struct LeaseClockView {
    lease: String,
    started_mono_usec: u64,
}

#[derive(Debug, Serialize)]
struct LeaseMinuteView {
    lease: String,
    minute: u32,
    /// Mean CPU over the observed span, in thousandths of a core.
    cpu_mean_millis: u32,
    /// The highest CPU rate of any window in the minute, in thousandths of a core.
    cpu_peak_window_millis: u32,
    /// The largest working set seen in the minute, in bytes.
    ws_max_bytes: u64,
}

impl LoadView {
    fn of(load: NodeLoad, seconds: LoadSeconds) -> Self {
        Self {
            second_cpu_millis: seconds.cpu_millis,
            second_cpu_pressure_some_permille: seconds.cpu_pressure_some_permille,
            seq: load.seq,
            mono_usec: load.mono_usec,
            cpu_usage_usec: load.cpu_usage_usec,
            memory_working_set_bytes: load.memory_working_set_bytes,
            memory_active_file_bytes: load.memory_active_file_bytes,
            actions_cpu_limited: load.actions_cpu_limited,
            covered: load.covered.into_iter().map(sched_lease_text).collect(),
            lease_clocks: load
                .lease_clocks
                .into_iter()
                .map(|clock| LeaseClockView {
                    lease: sched_lease_text(clock.lease),
                    started_mono_usec: clock.started_mono_usec,
                })
                .collect(),
            minutes: load
                .minutes
                .into_iter()
                .map(|minute| LeaseMinuteView {
                    lease: sched_lease_text(minute.lease),
                    minute: minute.minute,
                    cpu_mean_millis: minute.cpu_mean_millis,
                    cpu_peak_window_millis: minute.cpu_peak_window_millis,
                    ws_max_bytes: minute.ws_max_bytes,
                })
                .collect(),
        }
    }
}

fn shape_view(shape: &Shape) -> ShapeView {
    let resources = shape.resources();
    ShapeView {
        cpu_millis: resources.cpu_millis(),
        memory_bytes: resources.memory_bytes(),
        gpus: resources.gpus(),
        gpu_class: resources.gpu_class().map(str::to_string),
        disk_bytes: resources.disk_bytes(),
    }
}

/// How a session is told in an answer: `awaiting`, `live` or `lost`.
pub(crate) fn state_text(state: HostState) -> &'static str {
    match state {
        HostState::Awaiting => "awaiting",
        HostState::Live => "live",
        HostState::Lost => "lost",
    }
}

/// How a set-aside host is told in an answer: `reserved`, `held`, `draining` or `releasing`.
pub(crate) fn mark_text(mark: HostMark) -> &'static str {
    match mark {
        HostMark::Reserved => "reserved",
        HostMark::Held => "held",
        HostMark::Draining => "draining",
        HostMark::Releasing => "releasing",
    }
}

/// The capabilities a registered host is listed with: those of the shape the pool books it on,
/// and the agent's own answer of whether it holds Full Disk Access ([`FULL_DISK_ACCESS`], as its
/// last hello reported it) where that shape does not name it, so that an operator reads in the
/// listing which Macs lack the grant in a pool that places by its own shape too. The answer
/// places nothing (a request cannot name it), so only the listing carries it. The memory cap on
/// the host's jobs ([`MEMORY_CAP_BYTES`]) is listed as the host is placed by it: the one its last
/// hello reported, or none, whatever the pool's shape names, so an operator reads which hosts the
/// placer may judge by memory curve. So are the swap size ([`SWAP_BYTES`]), zswap ([`ZSWAP`]) and
/// compressor ([`COMPRESSOR`]) its hello reported. So are the Unix sockets ([`UNIX_SOCKETS`]) and mounts
/// ([`LOCAL_MOUNTS`]) its agent gives a native job, so an operator reads which Macs take a job
/// that asks for them. So are the VM slots (`vm.slots`), the guest image (`vm.image`) and
/// whether it makes a VM job's mounts ([`VM_MOUNTS`]), by which the placer sends a host VM jobs,
/// so an operator reads which hosts run them: the pool's shape never names them.
fn listed_capabilities(host: &HostView) -> BTreeMap<String, String> {
    let mut listed = host.shape.capabilities().clone();
    let claimed = host.claim.as_ref().map(Shape::capabilities);
    let reported = claimed.and_then(|claim| claim.get(FULL_DISK_ACCESS));
    if let Some(state) = reported {
        listed
            .entry(FULL_DISK_ACCESS.to_owned())
            .or_insert_with(|| state.clone());
    }
    for key in [
        MEMORY_CAP_BYTES,
        SWAP_BYTES,
        ZSWAP,
        COMPRESSOR,
        UNIX_SOCKETS,
        LOCAL_MOUNTS,
        VM_MOUNTS,
        "vm.image",
        "vm.slots",
    ] {
        listed.remove(key);
        let value = claimed.and_then(|claim| claim.get(key));
        listed.extend(value.map(|value| (key.to_owned(), value.clone())));
    }
    listed
}

impl HostEntry {
    fn registered(host: HostView) -> Self {
        let capabilities = listed_capabilities(&host);
        let pressure = host
            .load
            .as_ref()
            .map(|load| load.cpu_pressure_some_total_usec);
        Self {
            id: host.id,
            source: Source::Registered,
            state: Some(host.state),
            lost: Some(host.state == HostState::Lost),
            phase: Some(String::from(host.phase)),
            shape: shape_view(&host.shape),
            memory: MemoryView::of(host.memory),
            capabilities,
            labels: host.labels,
            agent_version: host.agent_version,
            swap_bytes: host.swap_bytes,
            agent_start_secs: host.agent_start_secs,
            releasing: Some(host.releasing),
            taint: host.taint,
            mark: host.mark,
            reserved_for: host.reserved_for.map(|id| id.to_string()),
            drain_deadline_ms: host.drain_deadline.map(|at| at.millis()),
            cordon: host.cordon_until.map(|at| CordonListed {
                expires_at_ms: at.millis(),
                holder: host.cordon_holder.map(|holder| holder.to_string()),
            }),
            orphans: 0,
            load: host.load.map(|load| LoadView::of(load, host.load_seconds)),
            cpu_pressure_some_usec: pressure,
            actions_oom_events: host.actions_oom_events,
            host_swap_used_bytes: host.host_swap_used_bytes,
            agent_rss_bytes: host.agent_rss_bytes,
        }
    }
}

impl HostEntry {
    /// A host this server's registry does not hold, known by its `node/` row alone: its state
    /// from when it was last heard (live, or lost past the longest grace), the phase it
    /// announced, the shape it is placed on, the capabilities of its claim (the booked shape's
    /// without one), its labels, the mark of its `hostmark/<host>` row and the taint of its
    /// `taint/<host>` row, and the agent version, swap size and start time its hello gave. Its session,
    /// cordon and load are the registry's of the server that took its hello, and are not listed.
    fn by_row(seen: Seen) -> Self {
        let record = seen.row.record;
        let state = match seen.lost {
            true => HostState::Lost,
            false => HostState::Live,
        };
        let mark = seen.mark.map(|mark| match mark {
            ScaleMark::Draining => HostMark::Draining,
            ScaleMark::Releasing => HostMark::Releasing,
        });
        let memory = MemoryHeadroom::full(seen.placed.resources().memory_bytes());
        let orphans = orphans_of(&record);
        let claimed = record.claim.as_ref().unwrap_or(&seen.placed);
        Self {
            id: record.host,
            source: Source::Registered,
            state: Some(state),
            lost: Some(seen.lost),
            phase: Some(String::from(record.state.phase)),
            shape: shape_view(&seen.placed),
            memory: MemoryView::of(memory),
            capabilities: claimed.capabilities().clone(),
            labels: record.labels,
            agent_version: record.agent_version,
            swap_bytes: record.swap_bytes,
            agent_start_secs: record.agent_start_secs,
            releasing: Some(mark == Some(HostMark::Releasing)),
            taint: seen.taint.map(|taint| Taint {
                reason: HOST_JOB_TAINT.to_owned(),
                run_id: Some(taint.job.to_string()),
                check: None,
            }),
            mark,
            reserved_for: None,
            drain_deadline_ms: None,
            cordon: None,
            orphans,
            load: None,
            cpu_pressure_some_usec: None,
            actions_oom_events: None,
            host_swap_used_bytes: None,
            agent_rss_bytes: None,
        }
    }
}

/// How many orphans the row `record` holds, saturated at `u32::MAX`.
fn orphans_of(record: &NodeRecord) -> u32 {
    u32::try_from(record.state.orphans.len()).unwrap_or(u32::MAX)
}

/// Whether `count` of orphans is 0: the body leaves the field out then.
fn no_orphans(count: &u32) -> bool {
    *count == 0
}

impl HostList {
    /// Every registered host, in id order, from the registry's own view, which knows their
    /// session.
    pub(crate) fn of(registered: Vec<HostView>) -> Self {
        Self::with_rows(registered, Vec::new())
    }

    /// The `registered` hosts and the hosts of `rows` that are not among them, in id order: a
    /// host in both is listed once, as the registry that holds it sees it.
    pub(crate) fn with_rows(registered: Vec<HostView>, rows: Vec<Seen>) -> Self {
        let held: BTreeSet<HostId> = registered.iter().map(|host| host.id.clone()).collect();
        // A host's orphans are its row's, whichever server holds its session.
        let orphans: BTreeMap<HostId, u32> = rows
            .iter()
            .map(|seen| (seen.host().clone(), orphans_of(&seen.row.record)))
            .collect();
        let by_row = rows
            .into_iter()
            .filter(|seen| !held.contains(seen.host()))
            .map(HostEntry::by_row);
        let registered = registered.into_iter().map(|host| {
            let count = orphans.get(&host.id).copied().unwrap_or(0);
            HostEntry {
                orphans: count,
                ..HostEntry::registered(host)
            }
        });
        let mut hosts: Vec<HostEntry> = registered.collect();
        hosts.extend(by_row);
        hosts.sort_by(|a, b| a.id.cmp(&b.id));
        Self { hosts }
    }
}

/// Every host the server lists, the registered ones: what `GET /v1/hosts` and the job
/// service's `ListHosts` both read. They come from the registry, so a host shows its
/// session. It books, cordons and counts nothing.
pub(crate) fn listing(shared: &Shared) -> HostList {
    HostList::of(shared.agents().registry.hosts())
}

/// [`listing`] and the hosts of the job store's `node/` rows that this server's registry does
/// not hold, whichever server took their hello: what `GET /v1/hosts` and the job service's
/// `ListHosts` list. The rows are read on the pool for blocking calls. When they cannot be read
/// the registry's hosts are listed alone and the failure is logged: a listing is no decision.
pub(crate) async fn listing_with_rows(shared: &Shared) -> HostList {
    let agents = shared.agents();
    let registered = agents.registry.hosts();
    let Some(jobs) = agents.jobs.clone() else {
        return HostList::of(registered);
    };
    let registry = agents.registry.clone();
    match blocking(move || node_rows::read(&registry, &jobs)).await {
        Ok(rows) => HostList::with_rows(registered, rows),
        Err(error) => {
            warn!(%error, "the hosts' rows could not be read: only this server's hosts are listed");
            HostList::of(registered)
        }
    }
}

/// A host id as the body writes it: its text.
fn id_text<S: Serializer>(id: &HostId, out: S) -> Result<S::Ok, S::Error> {
    out.serialize_str(id.as_str())
}

/// A session's state as the body writes it ([`state_text`]); only called for a host that
/// has one.
fn state_named<S: Serializer>(state: &Option<HostState>, out: S) -> Result<S::Ok, S::Error> {
    out.serialize_str(state.map_or("", state_text))
}

/// A mark as the body writes it ([`mark_text`]); only called for a host that has one.
fn mark_named<S: Serializer>(mark: &Option<HostMark>, out: S) -> Result<S::Ok, S::Error> {
    out.serialize_str(mark.map_or("", mark_text))
}

#[cfg(test)]
mod tests {
    use super::*;
    use js_agent_wire::Phase;
    use js_types::Resources;

    fn view(mark: Option<HostMark>) -> HostView {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        HostView {
            id: HostId::new("a").unwrap(),
            state: HostState::Live,
            phase: Phase::Serving,
            lease: None,
            leases: Vec::new(),
            shape: Shape::new(resources, BTreeMap::new()),
            memory: MemoryHeadroom::full(1 << 20),
            claim: None,
            by_hello: false,
            labels: BTreeMap::new(),
            agent_version: None,
            epoch: 1,
            heard_since_hello: true,
            releasing: false,
            taint: None,
            mark,
            reserved_for: None,
            drain_deadline: None,
            cordon_until: None,
            cordon_holder: None,
            load: None,
            load_seconds: Default::default(),
            actions_oom_events: None,
            host_swap_used_bytes: None,
            agent_rss_bytes: None,
            swap_bytes: None,
            agent_start_secs: None,
        }
    }

    /// Asserts the whole `GET /v1/hosts` body for a registered host that is reserved, has a
    /// drain deadline and is cordoned, by exact string equality: the keys, their order, and
    /// the absence of any lease key. It catches a field added, renamed or reordered in the
    /// hosts listing, and a lease field that comes back into it.
    #[test]
    fn the_hosts_body_is_pinned_byte_for_byte() {
        let mut reserved = view(Some(HostMark::Reserved));
        reserved.reserved_for = Some(js_types::RequestId::new("req-1").unwrap());
        reserved.drain_deadline = Some(js_types::Timestamp::from_millis(7000));
        reserved.cordon_until = Some(js_types::Timestamp::from_millis(9000));
        let list = HostList::of(vec![reserved]);
        let shape = r#"{"cpu_millis":1000,"memory_bytes":1048576,"gpus":0}"#;
        let memory =
            r#"{"configured_bytes":1048576,"schedulable_percent":100,"bookable_bytes":1048576}"#;
        let registered = format!(
            r#"{{"id":"a","source":"registered","state":"live","lost":false,"phase":"serving","shape":{shape},"memory":{memory},"capabilities":{{}},"labels":{{}},"releasing":false,"mark":"reserved","reserved_for":"req-1","drain_deadline_ms":7000,"cordon":{{"expires_at_ms":9000}}}}"#
        );
        assert_eq!(
            serde_json::to_string(&list).unwrap(),
            format!(r#"{{"hosts":[{registered}]}}"#)
        );
    }

    /// Each mark a registered host can carry is listed under its own name, and a host with
    /// none has no `mark` field at all. It catches a mark added to the registry that the
    /// listing maps to another name, and a field that appears as `null` for a plain host,
    /// which would change the body existing clients read.
    #[test]
    fn each_mark_is_listed_by_its_name() {
        let cases = [
            (None, None),
            (Some(HostMark::Reserved), Some("reserved")),
            (Some(HostMark::Held), Some("held")),
            (Some(HostMark::Draining), Some("draining")),
            (Some(HostMark::Releasing), Some("releasing")),
        ];
        for (mark, listed) in cases {
            let list = HostList::of(vec![view(mark)]);
            let body = serde_json::to_value(&list).unwrap();
            let host = &body["hosts"][0];
            assert_eq!(host["id"], "a");
            assert_eq!(host["source"], "registered");
            assert_eq!(host.get("mark").and_then(|m| m.as_str()), listed);
            assert_eq!(host.get("mark").is_none(), listed.is_none());
        }
    }

    /// Asserts that a registered host with a load carries its CPU pressure time, its OOM count,
    /// its swap in use and its agent's memory for `/metrics` (4.5 s of pressure, 3 events, 7 MiB
    /// of swap, 9 MiB of agent), that one with none carries none of them, and that the body
    /// lists none of their keys either way.
    /// It catches a figure read from the wrong field, one kept for a host with no load, and a key
    /// that leaks into `GET /v1/hosts`.
    #[test]
    fn a_host_with_a_load_carries_its_pressure_and_oom_count_for_the_metrics_only() {
        let mut loaded = view(None);
        loaded.load = Some(NodeLoad {
            cpu_pressure_some_total_usec: 4_500_000,
            ..NodeLoad::default()
        });
        loaded.actions_oom_events = Some(3);
        loaded.host_swap_used_bytes = Some(7 << 20);
        loaded.agent_rss_bytes = Some(9 << 20);
        let mut hosts = HostList::of(vec![loaded, view(None)]).hosts;
        let plain = hosts.pop().unwrap();
        let loaded = hosts.pop().unwrap();
        assert_eq!(loaded.cpu_pressure_some_usec, Some(4_500_000));
        assert_eq!(loaded.actions_oom_events, Some(3));
        assert_eq!(plain.cpu_pressure_some_usec, None);
        assert_eq!(plain.actions_oom_events, None);
        assert_eq!(loaded.host_swap_used_bytes, Some(7 << 20));
        assert_eq!(plain.host_swap_used_bytes, None);
        assert_eq!(loaded.agent_rss_bytes, Some(9 << 20));
        assert_eq!(plain.agent_rss_bytes, None);
        let body = serde_json::to_string(&loaded).unwrap();
        assert!(!body.contains("cpu_pressure_some_usec"), "{body}");
        assert!(!body.contains("actions_oom_events"), "{body}");
        assert!(!body.contains("swap_used"), "{body}");
        assert!(!body.contains("agent_rss"), "{body}");
    }

    /// Asserts that a host that books scratch disk lists it as `shape.disk_bytes`, that a
    /// host that books none has no such key (so the body is what it was before), and that
    /// the value is the host's booked shape's. It catches a view that drops the disk,
    /// and one that writes `0` for every host.
    #[test]
    fn the_shape_lists_booked_disk_only_when_there_is_some() {
        let mut with_disk = view(None);
        let resources = Resources::new(1000, 1 << 20, 0, None)
            .unwrap()
            .with_disk_bytes(5 << 30);
        with_disk.shape = Shape::new(resources, BTreeMap::new());
        let list = HostList::of(vec![with_disk, view(None)]);
        let body = serde_json::to_value(&list).unwrap();
        let shapes: Vec<_> = body["hosts"]
            .as_array()
            .unwrap()
            .iter()
            .map(|host| host["shape"].clone())
            .collect();
        assert_eq!(shapes.len(), 2);
        let sized = shapes
            .iter()
            .filter(|shape| shape.get("disk_bytes").is_some());
        assert_eq!(sized.count(), 1);
        let disk = shapes.iter().find_map(|shape| shape.get("disk_bytes"));
        assert_eq!(disk.and_then(|disk| disk.as_u64()), Some(5 << 30));
    }

    /// Asserts the capabilities a registered host is listed with, each map in full: the pool's
    /// booked shape's alone for a host with no claim and for one whose claim reports no Full
    /// Disk Access, and those with the claim's `full-disk-access` added for a host whose agent
    /// reported it (`not-granted`), while the claim's other capabilities (`runtime`) stay out
    /// and the pool's own value of a key the claim also names stays (`os`, and `full-disk-access`
    /// in a shape that names it). It catches a listing that
    /// shows the pool's capabilities alone, so an operator never sees which Macs lack the
    /// grant, and one that lists the whole claim.
    #[test]
    fn a_registered_host_lists_the_full_disk_access_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let pool = caps(&[("arch", "arm64"), ("os", "macos")]);
        let host = |claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), pool.clone());
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        assert_eq!(listed(host(None)), pool);
        assert_eq!(
            listed(host(Some(&[("os", "macos"), ("runtime", "sandbox-exec")]))),
            pool
        );
        assert_eq!(
            listed(host(Some(&[
                ("os", "linux"),
                ("runtime", "sandbox-exec"),
                ("full-disk-access", "not-granted"),
            ]))),
            caps(&[
                ("arch", "arm64"),
                ("full-disk-access", "not-granted"),
                ("os", "macos"),
            ])
        );
        let mut naming = host(Some(&[("full-disk-access", "not-granted")]));
        let granted = caps(&[("full-disk-access", "granted")]);
        naming.shape = Shape::new(resources.clone(), granted.clone());
        assert_eq!(listed(naming), granted);
    }

    /// Asserts the memory cap a registered host is listed with, each map in full: none for a host
    /// with no claim and for one whose claim reports none, though the pool's shape names one; the
    /// claim's for a host whose agent reported one (`251658240000`), in place of the pool's; and
    /// the pool's other capabilities kept. It catches a listing that never shows which hosts
    /// report a cap, and one that shows a cap the placer does not judge the host by.
    #[test]
    fn a_registered_host_lists_the_memory_cap_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let host = |pool: &[(&str, &str)], claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), caps(pool));
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        let plain = [("arch", "x86_64")];
        let naming = [("arch", "x86_64"), ("memory-cap-bytes", "1")];
        let capped = [("memory-cap-bytes", "251658240000"), ("os", "linux")];
        assert_eq!(listed(host(&plain, None)), caps(&plain));
        assert_eq!(listed(host(&naming, None)), caps(&plain));
        assert_eq!(
            listed(host(&naming, Some(&[("os", "linux")]))),
            caps(&plain)
        );
        let expected = caps(&[("arch", "x86_64"), ("memory-cap-bytes", "251658240000")]);
        assert_eq!(listed(host(&plain, Some(&capped))), expected);
        assert_eq!(listed(host(&naming, Some(&capped))), expected);
    }

    /// Asserts the VM keys a registered host is listed with, each map in full: the pool's
    /// `exec=container` alone for a host with no claim and for one whose agent reported no VM key;
    /// for a host whose agent reported `vm.slots` 7, a `vm.image` and `vm-mounts`, those three
    /// beside the pool's capabilities, and its `vm.max_cpus` (which places nothing) left out.
    /// It catches a listing that shows a VM host as one with no VM at all.
    #[test]
    fn a_registered_host_lists_the_vm_slots_image_and_mounts_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let host = |claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), caps(&[("exec", "container")]));
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        let pool = caps(&[("exec", "container")]);
        assert_eq!(listed(host(None)), pool);
        assert_eq!(listed(host(Some(&[("exec", "container")]))), pool);
        let image = "blackbox@sha256:0123";
        let reported = [
            ("exec", "container"),
            ("vm-mounts", "true"),
            ("vm.image", image),
            ("vm.max_cpus", "7"),
            ("vm.slots", "7"),
        ];
        assert_eq!(
            listed(host(Some(&reported))),
            caps(&[
                ("exec", "container"),
                ("vm-mounts", "true"),
                ("vm.image", image),
                ("vm.slots", "7"),
            ])
        );
    }

    /// Asserts the swap size and zswap a registered host is listed with, each map in full: none
    /// for a host with no claim and for one whose claim reports neither, though the pool's shape
    /// names them; the claim's (`68719476736`, `true`) in place of the pool's; the claim's size
    /// alone when it reports no zswap; and the pool's other capabilities kept. It catches a
    /// listing that never shows which hosts report swap facts, and one that shows a value the
    /// placer does not place the host by.
    #[test]
    fn a_registered_host_lists_the_swap_facts_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let host = |pool: &[(&str, &str)], claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), caps(pool));
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        let plain = [("arch", "x86_64")];
        let naming = [("arch", "x86_64"), ("swap-bytes", "1"), ("zswap", "true")];
        let swapping = [
            ("os", "linux"),
            ("swap-bytes", "68719476736"),
            ("zswap", "true"),
        ];
        let swap_only = [("os", "linux"), ("swap-bytes", "68719476736")];
        assert_eq!(listed(host(&naming, None)), caps(&plain));
        assert_eq!(
            listed(host(&naming, Some(&[("os", "linux")]))),
            caps(&plain)
        );
        let expected = caps(&[
            ("arch", "x86_64"),
            ("swap-bytes", "68719476736"),
            ("zswap", "true"),
        ]);
        assert_eq!(listed(host(&plain, Some(&swapping))), expected);
        assert_eq!(listed(host(&naming, Some(&swapping))), expected);
        let expected = caps(&[("arch", "x86_64"), ("swap-bytes", "68719476736")]);
        assert_eq!(listed(host(&naming, Some(&swap_only))), expected);
    }

    /// Asserts the compressor fact a registered host is listed with, each map in full: none for a
    /// host with no claim and for one whose claim reports none, though the pool's shape names it;
    /// the claim's `true` and its `false` in place of the pool's; and the pool's other
    /// capabilities kept. It catches a listing that never shows which Macs report the compressor,
    /// one that drops a reported `false` as if the Mac had reported nothing, and one that shows a
    /// value the placer does not place the host by.
    #[test]
    fn a_registered_host_lists_the_compressor_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let host = |pool: &[(&str, &str)], claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), caps(pool));
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        let plain = [("arch", "arm64")];
        let naming = [("arch", "arm64"), ("compressor", "true")];
        assert_eq!(listed(host(&naming, None)), caps(&plain));
        assert_eq!(
            listed(host(&naming, Some(&[("os", "macos")]))),
            caps(&plain)
        );
        for said in ["true", "false"] {
            let claim = [("os", "macos"), ("compressor", said)];
            let expected = caps(&[("arch", "arm64"), ("compressor", said)]);
            assert_eq!(listed(host(&plain, Some(&claim))), expected, "{said}");
            assert_eq!(listed(host(&naming, Some(&claim))), expected, "{said}");
        }
    }

    /// Asserts the Unix sockets and mounts a registered Mac is listed with, each map in full:
    /// the keys its claim reports (`unix-sockets` and `local-mounts`, or `local-mounts` alone),
    /// added to the pool's capabilities that name neither; none for a host with no claim or whose
    /// claim reports neither, though the pool's shape names one; and the claim's value in place
    /// of the pool's. It catches a listing in which an operator cannot see which Macs' agents
    /// give a job Unix sockets and mounts (and so where a job that asks for them is placed),
    /// and one that shows a key the placer does not place the host by.
    #[test]
    fn a_registered_host_lists_the_unix_sockets_and_mounts_its_agent_reported() {
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let caps = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect()
        };
        let host = |pool: &[(&str, &str)], claim: Option<&[(&str, &str)]>| {
            let mut host = view(None);
            host.shape = Shape::new(resources.clone(), caps(pool));
            host.claim = claim.map(|pairs| Shape::new(resources.clone(), caps(pairs)));
            host
        };
        let listed = |host: HostView| HostList::of(vec![host]).hosts.remove(0).capabilities;
        let plain = [("os", "macos")];
        let naming = [("local-mounts", "true"), ("os", "macos")];
        let both = [("local-mounts", "true"), ("unix-sockets", "true")];
        let expected = caps(&[
            ("local-mounts", "true"),
            ("os", "macos"),
            ("unix-sockets", "true"),
        ]);
        assert_eq!(listed(host(&plain, Some(&both))), expected);
        assert_eq!(listed(host(&naming, Some(&both))), expected);
        let mounts = [("local-mounts", "true"), ("runtime", "sandbox-exec")];
        assert_eq!(listed(host(&plain, Some(&mounts))), caps(&naming));
        assert_eq!(listed(host(&plain, None)), caps(&plain));
        assert_eq!(listed(host(&naming, None)), caps(&plain));
        let neither = [("runtime", "sandbox-exec")];
        assert_eq!(listed(host(&naming, Some(&neither))), caps(&plain));
        let odd = [("local-mounts", "false")];
        let shown = caps(&[("local-mounts", "false"), ("os", "macos")]);
        assert_eq!(listed(host(&naming, Some(&odd))), shown);
    }

    /// Asserts that the listing is the registry's hosts alone, in id order: hosts viewed `b`
    /// then `a` are listed `a` then `b`, and a server whose registry has admitted no host
    /// lists nothing. It catches a listing that keeps the order of the hellos, and one that
    /// lists a host no agent registered.
    #[test]
    fn the_listing_is_the_registered_hosts_in_id_order() {
        use js_types::{ManualClock, ProviderId, Timestamp};

        use crate::clock::SharedClock;
        use crate::config::parse_token;

        let mut b = view(None);
        b.id = HostId::new("b").unwrap();
        let list = HostList::of(vec![b, view(None)]);
        let ids: Vec<_> = list.hosts.iter().map(|host| host.id.to_string()).collect();
        assert_eq!(ids, ["a", "b"]);

        let clock = SharedClock::new(ManualClock::new(Timestamp::from_millis(1_000)));
        let dir = js_testkit::dir::TestDir::under(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/hosts_unit"),
            "listing",
        );
        let resources = Resources::new(1000, 1 << 20, 0, None).unwrap();
        let pool = js_registry::PoolConfig::new(
            ProviderId::new("burst").unwrap(),
            js_types::ResourceClass::gpu_host(),
            Shape::new(resources, BTreeMap::new()),
            4,
        );
        let registry = js_registry::Registry::with_sessions(
            pool,
            clock.clone(),
            js_registry::SequentialSessions::new(),
            std::sync::Arc::new(js_sched_placer::place::SchedPlacer::default()),
        );
        let agents = crate::agents::Agents::over(registry, &clock, dir.path());
        let token = parse_token(&[b'q'; 40]).unwrap();
        let shared = Shared::new(token, std::sync::Arc::new(agents));
        assert!(listing(&shared).hosts.is_empty());
    }
}

#[cfg(test)]
#[path = "hosts_rows_tests.rs"]
mod rows_tests;
