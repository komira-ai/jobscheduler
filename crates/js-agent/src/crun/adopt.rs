//! What a runtime does with the leases an earlier process of the same agent left: it takes
//! over the runs that still run, and removes the rest.
//!
//! A run's `crun run` is run by a supervisor process, not by the agent, so a lease outlives
//! the agent that made it. At [`CrunRuntime::open`] the ledger's sidecars of this agent are
//! read, and a lease is **adopted** only when everything its sidecar says holds, each part
//! read from the host and none assumed:
//!
//! - the sidecar is of version 2 and in the state running, with every field present;
//! - its labels agree with its fields (run, lease, agent, wall-time limit, booking, slot);
//! - the lease's directory, cgroup and exit record are the ones this runtime would name for
//!   it, its scratch directory is the run's own (beside the runs when the leases are), and
//!   the directories are directories, not links. The cgroup may also be a lease cgroup of an
//!   earlier layout of the unit: a directory under the cgroup mount, named for the lease, in
//!   a cgroup that is named like the one the leases' cgroups are made in (`actions`) but is
//!   not that one. A restart onto a unit whose `Slice=` (or another setting that moves the
//!   unit's cgroup) changed has its runs left in the old tree (`KillMode=process`), while
//!   systemd starts the new agent in the new one, so a run left by the earlier agent records
//!   a cgroup this agent would not name. Such a run is adopted in the cgroup it is in, and
//!   measured, stopped and removed there; a lease that is torn down has that cgroup ended
//!   and removed. Any other cgroup is refused;
//! - and either the supervisor left an exit record that can be read (the run ended while no
//!   agent ran, and is reported from the record), or the supervisor named by the sidecar is
//!   the live process it was and, when `crun state` names the container's init, that
//!   process is in the lease's cgroup (or one below it). A live supervisor with no record
//!   and no init named is a run that is ending, or not yet created (`crun` deletes the
//!   container when the job exits, and the supervisor drains the streams before it writes
//!   its record): it is adopted, and its handle gives the end once the record is there.
//!   A run whose record is there has ended and has no network left: its result is taken over
//!   whatever the egress.
//! - and, for one that may still run, its network is taken over as the labels the start wrote
//!   record it ([`label::NETWORK`], [`label::NETWORK_PORTS`]): a `none` run has nothing to take
//!   over; a wired one (`allow-list` or `open`) needs the runtime's egress to take over the
//!   wiring the earlier process made for its container, unchanged ([`crate::crun::EgressPort::adopt`]:
//!   the egress store's record of the run, written when the wiring was made, must name the
//!   level and the ports the job declared; the kernel's rules stayed in place meanwhile, and
//!   the next process's start put the run's set member and forwards back from that record).
//!   A runtime with an egress removes a run whose sidecar records no network (an agent that
//!   did not record it started it, so its wiring cannot be told), and a runtime without one
//!   removes a wired run (its ceiling is none now). A run whose record the store does not hold,
//!   or holds with another level or ports, cannot be taken over and is removed; a run whose
//!   `crun state` fails is taken over from its record like any other.
//!
//! Once the runs are adopted the egress removes what an earlier process left and no run took
//! over ([`crate::crun::EgressPort::settle`]); a failure there fails the open.
//!
//! An adopted run that still stands is offered its host ports again, from the label the start
//! recorded them in (one that is not a list of host ports fails the checks); if they cannot be
//! (the job took one of its ports itself meanwhile, or `crun state` failed), it is adopted all
//! the same and marked as one that lost them, which the lifecycle stops. A container whose
//! state `crun` read and that names no usable pid is ending: nothing is offered.
//!
//! An adopted run holds the container user of its slot: a start of another run in that slot
//! is refused while it stands. A run an earlier release started runs as slot 0's id whatever
//! its slot (that release ran every job as it), but holds its own slot's user all the same:
//! held as slot 0's, it would refuse every start the lifecycle gives slot 0 until it ended.
//! Until the runs of that release have ended, a job of slot 0 shares its host id with them.
//!
//! An adopted run stands as a run this process started, with the start time the sidecar
//! recorded (wall clock), so the lifecycle reads how long it has run and holds it to the rest
//! of its wall-time limit. The wall limit is enforced only while an agent runs: the time a
//! job ran with no agent counts against it, and a job whose limit passed meanwhile is
//! stopped at the first step after the adoption.
//!
//! A run whose lease directory holds the progress record of its live logs
//! (`logs-upload.json`, [`crate::logs`]) gets an uploader made from it when the runtime is given
//! its live logs ([`CrunRuntime::with_live_logs`]): a regular file of the agent's user, of a
//! known version, whose prefix is the job's. One that ended while no agent ran is finishing at
//! once, with the totals of its exit record. A record that fails a check is ignored with one
//! warning, and the run is adopted as it would be without one: it uploads nothing.
//!
//! Every other lease of this agent is torn down and reported with its [`Reason`]: a sidecar of
//! version 1, one whose container never started, one that failed a check, and a lease of this
//! agent's name that has no sidecar at all, or whose sidecar a host's stop left torn (empty, zeroes
//! or JSON cut short: the ledger's Durability). The sidecars and leases of other agents are left
//! alone, as they always were. A sidecar this agent cannot read (a form it does not know, or
//! another broken file) is left alone too, with its lease, and reported in a line of its own: its
//! job, if it still runs, is neither taken over nor stopped. When the sidecar's name is a lease
//! name of this agent, the runtime gives the lease to the lifecycle as one it left alone
//! ([`crate::lifecycle::Runtime::unread_leases`], with the version the file says), which keeps the
//! lease's provider sources and its run's directory and reports it.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs;
use std::path::{Component, Path};

use js_agent_wire::HostPort;
use js_contain::ActionUser;
use js_contain::cgroup::LeaseCgroup;
use js_contain::oci::{
    ExitRecord, end_supervisor, exit_record_path, read_exit_record, recorded_supervisor,
    stderr_path, stdout_path,
};
use js_types::{JobNetwork, PortMap};

use super::dirs::cgroup_dir;
use super::ledger::{
    Booked, Entry, Failed, Ledger, Left, Phase, Read, Reason, Removed, Supervisor, SweepReport,
    VERSION,
};
use super::spec::{adopted_spec, concluded};
use super::{CrunError, CrunRuntime, Fault, Run, State, legacy_lease, net};
use crate::cli_runtime::{NAME_PREFIX, agent_tag, container_name};
use crate::lifecycle::{RunSpec, RuntimeError, UnreadLease, label};
use crate::logs::{LiveLogs, RunLogs};

/// The version 2 fields of a sidecar in the state running, all present.
#[derive(Debug)]
pub(super) struct Fields<'a> {
    allocation: &'a str,
    booked: &'a Booked,
    started_wall_ms: u64,
    wall_ms: u64,
    lease_dir: &'a Path,
    cgroup: &'a Path,
    scratch: &'a Path,
    exit_record: &'a Path,
    image_digest: &'a str,
    supervisor: Supervisor,
}

/// The version 2 fields of `entry`.
///
/// # Errors
/// The first that is missing.
pub(super) fn fields_of(entry: &Entry) -> Result<Fields<'_>, String> {
    let missing = first_wrong(&[
        ("lease id", entry.allocation.is_some()),
        ("booking", entry.booked.is_some()),
        ("start", entry.started_wall_ms.is_some()),
        ("wall-time limit", entry.wall_ms.is_some()),
        ("lease directory", entry.lease_dir.is_some()),
        ("cgroup", entry.cgroup.is_some()),
        ("scratch directory", entry.scratch.is_some()),
        ("exit record", entry.exit_record.is_some()),
        ("image", entry.image_digest.is_some()),
        ("supervisor", entry.supervisor.is_some()),
    ]);
    match (
        (entry.allocation.as_deref(), entry.booked.as_ref()),
        (entry.started_wall_ms, entry.wall_ms),
        (entry.lease_dir.as_deref(), entry.cgroup.as_deref()),
        (entry.scratch.as_deref(), entry.exit_record.as_deref()),
        (entry.image_digest.as_deref(), entry.supervisor),
    ) {
        (
            (Some(allocation), Some(booked)),
            (Some(started_wall_ms), Some(wall_ms)),
            (Some(lease_dir), Some(cgroup)),
            (Some(scratch), Some(exit_record)),
            (Some(image_digest), Some(supervisor)),
        ) => Ok(Fields {
            allocation,
            booked,
            started_wall_ms,
            wall_ms,
            lease_dir,
            cgroup,
            scratch,
            exit_record,
            image_digest,
            supervisor,
        }),
        _ => Err(format!(
            "its {} is not recorded",
            missing.unwrap_or_default()
        )),
    }
}

/// The label `key` of `labels` as a number, when it is one.
fn number(labels: &BTreeMap<String, String>, key: &str) -> Option<u64> {
    labels.get(key)?.parse().ok()
}

/// The first of `checks` that does not hold, by its name.
fn first_wrong<'a>(checks: &[(&'a str, bool)]) -> Option<&'a str> {
    checks
        .iter()
        .find(|(_, holds)| !holds)
        .map(|(what, _)| *what)
}

/// Whether the labels of `entry` say what its fields say: the run, the lease, the agent,
/// the wall-time limit and the booking.
///
/// # Errors
/// The first label that differs.
pub(super) fn agree(entry: &Entry, fields: &Fields<'_>) -> Result<(), String> {
    let booked = fields.booked;
    let gpus: Vec<String> = booked.gpus.iter().map(u32::to_string).collect();
    let expected = [
        (label::RUN, Some(entry.run_id.clone())),
        (label::LEASE, Some(fields.allocation.to_owned())),
        (label::AGENT, Some(entry.agent.clone())),
        (label::WALL_MS, Some(fields.wall_ms.to_string())),
        (label::CPU_MILLIS, Some(booked.cpu_millis.to_string())),
        (label::MEMORY_BYTES, Some(booked.memory_bytes.to_string())),
        (
            label::DISK_BYTES,
            booked.disk_bytes.map(|bytes| bytes.to_string()),
        ),
        (label::GPUS, Some(gpus.join(","))),
        (label::SLOT, Some(booked.slot.to_string())),
    ];
    let differs = expected
        .into_iter()
        .find(|(key, value)| entry.labels.get(*key) != value.as_ref());
    match differs {
        Some((key, _)) => Err(format!("the label {key} disagrees with the record")),
        None => Ok(()),
    }
}

/// Whether `scratch` is the scratch directory of the run `run_id`: named for it, and, when
/// the leases are made beside the runs' directories in `beside`, in that directory.
pub(super) fn scratch_fits(scratch: &Path, run_id: &str, beside: Option<&Path>) -> bool {
    scratch.file_name() == Some(OsStr::new(run_id))
        && beside.is_none_or(|root| scratch.parent() == Some(root))
}

/// Whether `dir` is a directory and not a link.
pub(super) fn is_dir(dir: &Path) -> bool {
    fs::symlink_metadata(dir).is_ok_and(|meta| meta.is_dir())
}

/// Whether the process `pid` is in the `cgroup.procs` of the cgroup `dir`, or of a cgroup
/// below it. What cannot be read lists nothing.
pub(super) fn in_cgroup(dir: &Path, pid: u32) -> bool {
    let listed = fs::read_to_string(dir.join("cgroup.procs"))
        .is_ok_and(|procs| procs.lines().any(|line| line.trim() == pid.to_string()));
    listed
        || fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|child| child.file_type().is_ok_and(|kind| kind.is_dir()))
            .any(|child| in_cgroup(&child.path(), pid))
}

/// The run ids of the leases that have an entry in `dir` named `<marker><run id>`.
pub(super) fn named_in(dir: &Path, marker: &str) -> BTreeSet<String> {
    fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let rest = name.to_str()?.strip_prefix(marker)?;
            Some(rest.to_owned())
        })
        .collect()
}

/// One line for each run a runtime took over, each lease it removed and each it could not
/// remove, when it opened. The lines are for the operator and name no host path.
pub(super) fn report_lines(report: &SweepReport) -> Vec<String> {
    let adopted = report
        .adopted
        .iter()
        .map(|run| format!("crun: adopted job {run}"));
    let removed = report.removed.iter().map(|lease| {
        format!(
            "crun: removed the lease of job {}: {}",
            lease.run_id, lease.reason
        )
    });
    let failed = report.failed.iter().map(|lease| {
        format!(
            "crun: could not remove the lease of job {}: {}",
            lease.run_id, lease.why
        )
    });
    // A sidecar this process cannot read (a form it does not know, as one a later agent wrote
    // would be, or a broken file) names a lease it neither takes over nor removes: its job, if
    // it still runs, goes on with no agent to bound it, and the server finds it lost. That is
    // said, never left silent. Another agent's sidecar is that agent's.
    let left = report.left.iter().filter_map(|left| match left {
        Left::Malformed { path, why } => Some(format!(
            "crun: left the lease {} alone: its sidecar cannot be read ({why}), so its job, if it \
             still runs, is neither taken over nor stopped",
            path.file_stem().unwrap_or_default().to_string_lossy()
        )),
        Left::Foreign { .. } => None,
    });
    adopted.chain(removed).chain(failed).chain(left).collect()
}

/// The leases of this agent among the files of the ledger left alone (`left`): each sidecar
/// that cannot be read whose file is named `<lease>.json`, the lease being a name this agent
/// (`host_id`) gives a run, with the version the file says. Another agent's sidecar, and a
/// file whose name is no lease name of this agent, is not one.
pub(super) fn unread_leases(left: &[Left], host_id: &str) -> Vec<UnreadLease> {
    let prefix = format!("{NAME_PREFIX}{}-", agent_tag(host_id));
    left.iter()
        .filter_map(|left| match left {
            Left::Malformed { path, why } => {
                let lease = path
                    .file_name()?
                    .to_str()?
                    .strip_suffix(".json")?
                    .to_owned();
                let run_id = lease.strip_prefix(&prefix)?.to_owned();
                container_name(host_id, &run_id).ok()?;
                Some(UnreadLease {
                    run_id,
                    lease,
                    version: Ledger::version_of(path),
                    why: why.clone(),
                })
            }
            Left::Foreign { .. } => None,
        })
        .collect()
}

impl CrunRuntime {
    /// The start-up pass: adopts the runs of this agent that still stand, removes the rest
    /// of its leases, and removes the leases of its name that no sidecar records.
    pub(super) fn recover(&mut self) -> Result<SweepReport, CrunError> {
        let swept = self
            .ledger
            .sweep(|entry| self.judge(entry), |entry| self.tear_down(entry));
        // On a line of its own: the line of the call above holds the closures, and its only
        // region of this function would be the error's, which no start takes.
        let swept = swept?;
        let mut report = swept.report;
        for (name, run) in swept.adopted {
            self.images.lease(&name, &run.spec.image_digest);
            self.runs.insert(name, run);
        }
        if let Some(egress) = &self.egress {
            egress.settle()?;
        }
        self.remove_unrecorded(&mut report);
        self.sweep_mounts(&mut report);
        self.sweep_store_leases();
        Ok(report)
    }

    /// The start of the name of every lease of this agent: `js-<agent tag>-`.
    pub(super) fn lease_prefix(&self) -> String {
        format!("{NAME_PREFIX}{}-", agent_tag(&self.host_id))
    }

    /// The sidecar of the lease `name` of the run `spec`, in the state starting, with all
    /// a successor needs to adopt it once it runs (the start and the supervisor are filled
    /// in when the container started: [`Entry::running`]).
    pub(super) fn entry_for(
        &self,
        spec: &RunSpec,
        name: &str,
        (labels, image_digest): (&BTreeMap<String, String>, &str),
    ) -> Entry {
        let lease = self.oci.lease_dirs(name).dir;
        let cgroup = LeaseCgroup::at(&self.cgroups.mount, &self.cgroups.actions, name);
        let mut entry = Entry::new(&self.host_id, &spec.run_id, name, labels);
        entry.allocation = spec.labels.get(label::LEASE).cloned();
        entry.booked = Some(Booked {
            cpu_millis: spec.cpu_millis,
            memory_bytes: spec.memory_bytes,
            disk_bytes: number(&spec.labels, label::DISK_BYTES),
            gpus: spec.gpu_indices.clone(),
            slot: spec.slot,
        });
        entry.wall_ms = number(&spec.labels, label::WALL_MS);
        entry.cgroup = Some(cgroup.dir().to_owned());
        entry.scratch = Some(spec.scratch.clone());
        entry.exit_record = Some(exit_record_path(&lease));
        entry.lease_dir = Some(lease);
        entry.image_digest = Some(image_digest.to_owned());
        entry
    }

    /// Whether the sidecar `entry` can be taken over, and the run it makes if so.
    ///
    /// # Errors
    /// Why not.
    fn judge(&self, entry: &Entry) -> Result<(String, Run), Reason> {
        if entry.version < VERSION {
            return Err(Reason::OldForm);
        }
        if entry.state != Some(Phase::Running) {
            return Err(Reason::NeverRan);
        }
        let fields = fields_of(entry).map_err(Reason::Inconsistent)?;
        agree(entry, &fields).map_err(Reason::Inconsistent)?;
        let cgroup = self.places(entry, &fields).map_err(Reason::Inconsistent)?;
        let run = self.adopted(entry, &fields, cgroup)?;
        Ok((entry.name.clone(), run))
    }

    /// The run the sidecar `entry`, whose `fields` were checked, stands for, with its state:
    /// ended, from the exit record its supervisor wrote, or still standing. The one place an
    /// adopted run and its state are made.
    ///
    /// # Errors
    /// The record cannot be read, or the run cannot stand (`standing`).
    fn adopted(
        &self,
        entry: &Entry,
        fields: &Fields<'_>,
        cgroup: LeaseCgroup,
    ) -> Result<Run, Reason> {
        let host_ports = net::recorded_host_ports(&entry.labels).map_err(Reason::Inconsistent)?;
        let network = net::recorded_network(&entry.labels).map_err(Reason::Inconsistent)?;
        let mut run = self.run_of(entry, fields, cgroup, host_ports, network.clone());
        // The supervisor is looked at before the record: one that is gone has written its
        // record already, so a record not there then is one that never will be.
        let alive = fields.supervisor.id().alive();
        let record = read_exit_record(fields.lease_dir)
            .map_err(|why| Reason::Inconsistent(format!("the exit record: {why}")))?;
        run.state = match record {
            // A container that ended has no network left to take over: its result is kept
            // whatever the egress, so it is reported. Its uploader, if it gets one, finishes
            // with the totals the supervisor counted.
            Some(record) => {
                let totals = (record.tail.stdout.total, record.tail.stderr.total);
                run.logs = RunLogs::adopted(Some(totals));
                self.ended_state(&run, &record)
            }
            // One that still stands keeps its network: its wiring is taken over, and it is
            // offered its host ports again, or marked as one that lost them, which the
            // lifecycle stops.
            None => {
                let (state, pid) = self
                    .standing(&run, fields, alive)
                    .map_err(Reason::Inconsistent)?;
                self.take_over(&mut run, network.as_ref())
                    .map_err(|why| Reason::Inconsistent(format!("its network: {why}")))?;
                run.net.offer_again(&self.host_ports.1, pid);
                state
            }
        };
        Ok(run)
    }

    /// Takes over the network of the adopted `run`, which may still run and whose labels
    /// record `network` (see the module documentation): by the runtime's egress for a wired
    /// run, from the run's record in the egress store.
    ///
    /// # Errors
    /// The run cannot keep its network under this runtime, or its wiring cannot be taken over.
    fn take_over(
        &self,
        run: &mut Run,
        network: Option<&(JobNetwork, Vec<PortMap>)>,
    ) -> Result<(), String> {
        let level = network.map(|(level, _)| *level);
        match (self.egress.as_deref(), level) {
            (_, Some(JobNetwork::None)) | (None, None) => Ok(()),
            (Some(_), None) => Err(format!(
                "no {} label records it, so its wiring cannot be told",
                label::NETWORK
            )),
            (None, Some(level)) => Err(format!(
                "it was wired at {level} and this agent's ceiling is none"
            )),
            (Some(egress), Some(_)) => run.net.adopt(egress, &run.spec.name),
        }
    }

    /// Gives each adopted run whose lease directory holds a progress record of this agent's
    /// user its uploader, with `logs` (see [`RunLogs::resume`]): one that ended is finishing
    /// at once. A run without a record, or with one that is ignored, has none.
    pub(super) fn resume_uploads(&mut self, logs: &LiveLogs) {
        let owner = rustix::process::geteuid().as_raw();
        for run in self.runs.values_mut() {
            let files = (stdout_path(&run.lease.dir), stderr_path(&run.lease.dir));
            let job = (run.entry.run_id.as_str(), owner);
            run.logs
                .resume(logs, (&files.0, &files.1), &run.lease.dir, job);
        }
    }

    /// The cgroup of the lease `name` that the sidecar records as `recorded`: the one this
    /// runtime names for the lease, or a lease cgroup of an earlier layout of the unit (see
    /// the module documentation): a directory, not a link, below the cgroup mount, whose
    /// last part is `name` and whose parent is named like the cgroup the leases' cgroups are
    /// made in. `None` for any other path.
    fn lease_cgroup(&self, name: &str, recorded: &Path) -> Option<LeaseCgroup> {
        let derived = LeaseCgroup::at(&self.cgroups.mount, &self.cgroups.actions, name);
        if recorded == derived.dir() {
            return Some(derived);
        }
        let relative = recorded.strip_prefix(&self.cgroups.mount).ok()?;
        let parent = relative.parent()?;
        let plain = relative
            .components()
            .all(|part| matches!(part, Component::Normal(_)));
        let fits = relative.file_name() == Some(OsStr::new(name))
            && parent.file_name() == Path::new(&self.cgroups.actions).file_name();
        (plain && fits && is_dir(recorded)).then(|| {
            let parent = format!("/{}", parent.to_string_lossy());
            LeaseCgroup::at(&self.cgroups.mount, &parent, name)
        })
    }

    /// Whether the paths `fields` records are the ones this runtime names for the lease of
    /// `entry` (its cgroup may be one of an earlier layout), and are directories. Returns the
    /// cgroup the lease is in.
    ///
    /// # Errors
    /// The first path that is not, or is gone or is a link.
    fn places(&self, entry: &Entry, fields: &Fields<'_>) -> Result<LeaseCgroup, String> {
        let lease = self.oci.lease_dirs(&entry.name);
        let Some(cgroup) = self.lease_cgroup(&entry.name, fields.cgroup) else {
            return Err("the cgroup is not the one this agent makes".to_owned());
        };
        let beside = self.leases_beside.then_some(lease.dir.parent()).flatten();
        let scratch = scratch_fits(fields.scratch, &entry.run_id, beside);
        let wrong = first_wrong(&[
            ("lease directory", fields.lease_dir == lease.dir),
            (
                "exit record",
                fields.exit_record == exit_record_path(&lease.dir),
            ),
            ("scratch directory", scratch),
        ]);
        if let Some(what) = wrong {
            return Err(format!("the {what} is not the one this agent makes"));
        }
        let gone = first_wrong(&[
            ("lease directory", is_dir(fields.lease_dir)),
            ("cgroup", is_dir(cgroup.dir())),
            ("scratch directory", is_dir(fields.scratch)),
        ]);
        gone.map_or(Ok(cgroup), |what| {
            Err(format!("the {what} is gone or is a link"))
        })
    }

    /// The run of the lease `entry` records, in its `cgroup`, not started or ended: the
    /// container, the lease's directories and cgroup, and the labels, as a start by this
    /// process makes them. The OOM account starts at the parent's count now.
    fn run_of(
        &self,
        entry: &Entry,
        fields: &Fields<'_>,
        cgroup: LeaseCgroup,
        host_ports: Vec<HostPort>,
        network: Option<(JobNetwork, Vec<PortMap>)>,
    ) -> Run {
        let lease = self.oci.lease_dirs(&entry.name);
        // The user of its slot (see the module docs). A lifecycle books no slot past the
        // last; one would read as slot 0's.
        let user = ActionUser::of_slot(fields.booked.slot).unwrap_or_default();
        Run {
            spec: adopted_spec(
                &entry.name,
                fields.image_digest,
                &lease,
                (cgroup.name(), user),
            ),
            labels: entry.labels.clone(),
            lease,
            backstop: cgroup.parent_ooms().ok(),
            cgroup,
            state: State::Created,
            // The network its labels record (none when they record none); its wiring is taken
            // over and its host ports offered again once it is known to stand (`adopted`). One
            // that ended has no wiring to release.
            net: {
                let (level, ports) = network.unwrap_or((JobNetwork::None, Vec::new()));
                net::Net::asked((level, net::class_of(&entry.labels)), ports, host_ports)
            },
            entry: entry.clone(),
            // Its uploader, if its lease holds a progress record, comes with the runtime's live
            // logs (`resume_uploads`); the sink came only in its start.
            logs: RunLogs::adopted(None),
            // What its file system cloned, from its list of mounts, for the check after it ends.
            fs: self.run_fs_of(&entry.name),
            // An adopted run was started by an earlier process: no step of its start is here.
            marks: Vec::new(),
            // Nor any lookup of its start.
            lookup: None,
            // Its peak counts from its first poll here: what it used before is not known.
            peak: super::peak::PeakWindow::default(),
            // Its series, if recorded, starts at its first poll too, and is partial.
            series: self
                .cpu_series
                .then(crate::series::cpu::SeriesRecorder::adopted),
            memory_series: self
                .memory_series
                .then(crate::series::memory::MemoryRecorder::adopted),
        }
    }

    /// The end of `run` as its supervisor recorded it: the exit and the tail, read as a
    /// run this process waited for.
    fn ended_state(&self, run: &Run, record: &ExitRecord) -> State {
        let ended = self
            .rt
            .block_on(self.oci.ended_as(&run.spec, record.end.clone()));
        let (exit, tail, host_memory) = concluded(ended, &record.tail, (&run.cgroup, run.backstop));
        State::Ended(exit, tail, host_memory)
    }

    /// The state of the run `run`, which left no exit record, if it still stands: its
    /// supervisor (`alive`, as looked at before the record was read) is the process the
    /// sidecar names, and, if `crun state` names an init, that init is in the lease's cgroup.
    /// No init named is not a reason to refuse: `crun` deletes the container when the job
    /// exits and the supervisor drains the streams before it writes its record, and the
    /// container does not exist yet between the supervisor's ready word and `crun`'s create.
    /// The handle gives the end once the record is written. With the state, what `crun state`
    /// said of the init's pid, which the run's host ports are offered again in.
    fn standing(
        &self,
        run: &Run,
        fields: &Fields<'_>,
        alive: bool,
    ) -> Result<(State, Result<u32, String>), String> {
        if !alive {
            return Err("the supervisor has ended and left no exit record".to_owned());
        }
        let pid = self.oci.container_pid(&run.spec);
        if let Ok(pid) = pid
            && !in_cgroup(fields.cgroup, pid)
        {
            return Err("the container's init is not in the lease's cgroup".to_owned());
        }
        let state = State::Running {
            run: self
                .oci
                .adopt_supervised(fields.lease_dir, fields.supervisor.id()),
            since_ms: fields.started_wall_ms,
        };
        Ok((state, pid))
    }

    /// Removes the leases of this agent's name that no sidecar records (a directory beside
    /// the runs, or a cgroup), reporting each.
    fn remove_unrecorded(&self, report: &mut SweepReport) {
        let prefix = self.lease_prefix();
        let probe = self.oci.lease_dirs(&prefix).dir;
        let marker = probe
            .file_name()
            .map(|leaf| leaf.to_string_lossy().into_owned())
            .unwrap_or_default();
        let root = probe.parent().map(Path::to_path_buf).unwrap_or_default();
        let mut runs = named_in(&root, &marker);
        runs.extend(named_in(
            &cgroup_dir(&self.cgroups.mount, &self.cgroups.actions),
            &prefix,
        ));
        for run_id in runs {
            let name = format!("{prefix}{run_id}");
            if self.ledger.read(&name).is_some() {
                continue;
            }
            match self.tear_down_named(&name, None) {
                Ok(()) => report.removed.push(Removed {
                    run_id,
                    name,
                    labels: BTreeMap::new(),
                    reason: Reason::NoRecord,
                }),
                Err(why) => report.failed.push(Failed { run_id, name, why }),
            }
        }
    }

    /// Removes what an earlier process of this agent left for the run `run_id` (the
    /// lease's container state, cgroup and directories, and its sidecar). Returns whether
    /// there was a lease to remove. A run this process holds is not an orphan: use
    /// [`Runtime::remove`](crate::lifecycle::Runtime::remove).
    ///
    /// # Errors
    /// The run is held by this process, its sidecar is another agent's or is not well
    /// formed (it is left alone), or the removal failed (the sidecar stays, and the call
    /// can be made again).
    pub fn remove_orphan(&mut self, run_id: &str) -> Result<bool, RuntimeError> {
        let name = container_name(&self.host_id, run_id)
            .map_err(|_| RuntimeError::new(Fault::Name(run_id.to_owned()).to_string()))?;
        if self.runs.contains_key(&name) {
            return Err(RuntimeError::new(format!("run {run_id} is not an orphan")));
        }
        self.remove_leftover(&name)
            .map_err(|why| RuntimeError::new(format!("remove the leftovers of {name}: {why}")))
    }

    /// Removes the leases of this agent that an agent from before the leases were beside the
    /// runs left in the store (`<store>/js-<tag>-<run id>`), whatever the ledger says: the
    /// sidecar may be gone with the directory still there. No run of this process that is in
    /// the store exists. One that cannot be removed stays for the next start.
    fn sweep_store_leases(&self) {
        if !self.leases_beside {
            return;
        }
        let prefix = self.lease_prefix();
        let left = fs::read_dir(&self.store).into_iter().flatten().flatten();
        for entry in left.filter(|entry| entry.file_name().to_string_lossy().starts_with(&prefix)) {
            let _ = js_contain::remove::remove_tree(&entry.path());
        }
    }

    /// Removes the lease `name` of an earlier process, if the ledger holds it as this
    /// agent's. Returns whether it did. Refused while a create of the name is under way (its
    /// lease is being made) or a removal of it is (a thread holds its run).
    pub(super) fn remove_leftover(&self, name: &str) -> Result<bool, String> {
        if self.creates.holds(name) {
            return Err("a create of it is under way".to_owned());
        }
        if self.removals.holds(name) {
            return Err("a removal of it is under way".to_owned());
        }
        match self.ledger.read(name) {
            None => Ok(false),
            Some(Read::Mine(entry) | Read::Torn(entry)) => {
                self.ledger.discard(&entry, |entry| self.tear_down(entry))?;
                Ok(true)
            }
            Some(Read::Foreign(entry)) => Err(format!("it belongs to agent {:?}", entry.agent)),
            Some(Read::Malformed(why)) => Err(format!("its sidecar is not well formed: {why}")),
        }
    }

    /// Removes everything the lease of `entry` made, the supervisor it names first (with its
    /// `crun run`, by force, unless it has written its exit record and is exiting) and then
    /// everything the lease made.
    ///
    /// The cgroup that is ended and removed is the one the sidecar records when that is a lease
    /// cgroup of an earlier layout of the unit (`lease_cgroup`), else the one this runtime
    /// names.
    pub(super) fn tear_down(&self, entry: &Entry) -> Result<(), String> {
        if let Some(supervisor) = &entry.supervisor {
            end_supervisor(supervisor.id(), &self.oci.lease_dirs(&entry.name).dir);
        }
        let recorded = entry
            .cgroup
            .as_deref()
            .and_then(|dir| self.lease_cgroup(&entry.name, dir));
        self.tear_down_named(&entry.name, recorded)
    }

    /// Removes everything the lease `name` made: its supervisor, what still runs in its cgroup
    /// (`recorded`, the cgroup of an earlier layout the sidecar records, else the one this
    /// runtime names), the container's state, the cgroup and the directories. What is not
    /// there is skipped.
    fn tear_down_named(&self, name: &str, recorded: Option<LeaseCgroup>) -> Result<(), String> {
        let cgroup = recorded
            .unwrap_or_else(|| LeaseCgroup::at(&self.cgroups.mount, &self.cgroups.actions, name));
        let lease = self.oci.lease_dirs(name);
        // The supervisor the lease's directory names, for a lease whose sidecar is gone: ended
        // first, or it would write the container's end into the directory being removed (one
        // that has written it already is left to exit). The
        // directory is the job user's (a host lease's is the agent's), so the file is trusted
        // only as far as it can be checked: the process must run as the user `crun` runs as
        // for the lease (`Oci::lease_user`) and be this lease's supervisor by its command line
        // (another lease's names its own lease), or it is left alone.
        let runs_as = self.oci.lease_user(&lease.dir);
        let named = recorded_supervisor(&lease.dir)
            .filter(|id| id.runs_as(runs_as) && id.supervises(&lease.dir));
        if let Some(id) = named {
            end_supervisor(id, &lease.dir);
        }
        // A lease an agent from before the leases were beside the runs left in the store.
        let legacy = self
            .leases_beside
            .then(|| legacy_lease(&self.store, name))
            .flatten();
        let (has_cgroup, has_dir) = (
            cgroup.dir().exists(),
            lease.dir.exists() || legacy.as_ref().is_some_and(|dir| dir.exists()),
        );
        if has_cgroup {
            // A process the supervisor's end did not reach; the removals below retry.
            let _ = cgroup.kill();
        }
        if has_dir {
            step("delete the container", self.oci.remove(name).err())?;
        }
        if has_cgroup {
            let removed = cgroup.remove();
            step(
                "remove the lease's cgroup",
                removed.as_ref().err().map(ToString::to_string),
            )?;
        }
        // After `crun delete` and before the lease directory, which holds the writable layers.
        step(
            "unmount the lease's file system",
            self.release_fs(name).err(),
        )?;
        if has_dir {
            for dir in [Some(&lease.dir), legacy.as_ref()].into_iter().flatten() {
                if dir.exists() {
                    let removed = js_contain::remove::remove_tree(dir);
                    step(
                        "remove the lease directory",
                        removed.as_ref().err().map(ToString::to_string),
                    )?;
                }
            }
        }
        let removed = super::dirs::remove_tmp_beside(&lease.dir, name);
        step(
            "remove the job's temporary directory",
            removed.as_ref().err().map(ToString::to_string),
        )?;
        // Last: the images may go only once nothing of the lease can use them.
        step("remove the image's pin", self.unpin_all(name).err())
    }
}

/// The failure `why` of the step `what`, if it failed, with the step named.
fn step(what: &str, why: Option<String>) -> Result<(), String> {
    why.map_or(Ok(()), |why| Err(format!("{what}: {why}")))
}
