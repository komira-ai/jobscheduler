//! A restart: taking over the containers the agent labelled, evicting the ones no job can
//! stand for, and trying again to remove the ones that could not be removed.

use std::cmp::Reverse;
use std::collections::BTreeMap;

use js_agent_wire::Taint;

use super::held::Records;
use super::job::{
    Booking, Job, Retired, Stuck, cleanup_taint, host_taint, host_taint_of, keyed_by_job, label_id,
    may_change_host, slot_label,
};
use super::provided::Attached;
use super::{Lifecycle, SLOTS, Slots};
use crate::lifecycle::quota::QuotaHealth;
use crate::lifecycle::runtime::{Found, Runtime, RuntimeError, Status, UnreadLease};
use crate::lifecycle::taint::TaintState;
use crate::lifecycle::{
    CheckHook, Clock, Config, DEFAULT_SETTLE, DEFAULT_TAINT_RECHECK, Event, Finding, Wake, code,
    label,
};

/// The `lease-unreadable` finding of the lease `lease`, which the runtime left alone: it names
/// the lease, its job and the version of its ledger file, and says what nothing does now.
fn unread_finding(lease: &UnreadLease) -> Event {
    let version = match lease.version {
        Some(version) => format!("of version {version}"),
        None => "of no version this agent can read".to_owned(),
    };
    Event::Finding(Finding {
        run_id: Some(lease.run_id.clone()),
        code: code::LEASE_UNREADABLE,
        message: format!(
            "the lease {} of job {} is left alone: its ledger file, {version}, cannot be read \
             ({}); its job, if it still runs, is neither taken over nor stopped, and its \
             provider sources and run directory are kept",
            lease.lease, lease.run_id, lease.why
        ),
    })
}

impl Lifecycle {
    /// Starts the lifecycle of an agent that has just started, taking over the labelled
    /// containers it finds so that they are held, first, from the very first heartbeat. A
    /// container that no job can stand for is stopped and removed by its own id, and
    /// recorded as a finding: one that was created and never started, one that is not keyed
    /// by job, one whose labels do not say what it booked, one that repeats
    /// a run id or a slot, one on a GPU the machine does not offer or that a container taken
    /// over before it holds, and any beyond the number of runs a heartbeat can list. Its CPU,
    /// memory and disk never refuse it, whatever the bookings of the jobs taken over add up
    /// to: the job service packs a host by measured load, as `admit` says, and
    /// the running jobs it placed are kept. One that cannot be removed is not left
    /// unbooked: it holds what its labels say it booked (the whole offer when they do not
    /// say), and the stop and removal are tried again at every [`Lifecycle::step`] until
    /// the removal succeeds. It is not a held job, and it never costs a running job its
    /// place.
    ///
    /// The containers are taken over in the order of their age: those that have exited
    /// (their results are held) first, then the rest, the longest running first, whatever
    /// order the runtime lists them in. When two of them book the same GPU, or a GPU the
    /// offer no longer has, the job evicted is therefore the newer.
    ///
    /// The results the earlier process had not seen acknowledged, and the ids it had retired,
    /// are read back from the state root (see `held`) after the containers are taken over: a
    /// result of a run taken over is set on it, which then makes no second one when its
    /// container is seen to have exited, and any other is held by a job that owns nothing, so
    /// the next heartbeat lists it again. A file that cannot be read is dropped and reported.
    ///
    /// A lease the runtime left alone because it cannot read its ledger file
    /// ([`Runtime::unread_leases`]) is reported (`lease-unreadable`, naming the lease, its job
    /// and the file's version), and its run's directories are kept as an adopted run's are:
    /// its job may still run, and nothing of this agent bounds it.
    ///
    /// The records of checks an earlier process owed are read before any container is taken
    /// over, and the checks they record are run once the containers are taken over and the
    /// leftovers swept, with every container on the host live (see `owed`).
    ///
    /// What the runtime lists is the agent's own ([`Runtime::list_labelled`] is
    /// scoped by the agent label); the listing removes nothing, so a container that was
    /// created and never started is evicted here like one whose labels are unreadable.
    ///
    /// A restart while a whole-node lease was ready: when the first reply that names a lease
    /// names one that a run taken over here belongs to, the hold starts ready (see
    /// [`Lifecycle::exclusive`]), because that run could only have been started once the
    /// host was found quiet. With no such run the hold is prepared for as for any grant.
    ///
    /// # Errors
    ///
    /// The runtime cannot list its containers. The caller must not say hello with an
    /// empty held list then: it does not know what it holds.
    pub fn adopt(
        config: Config,
        mut runtime: Box<dyn Runtime>,
        checks: Box<dyn CheckHook>,
        clock: Box<dyn Clock>,
    ) -> Result<(Self, Vec<Event>), RuntimeError> {
        let mut found: Vec<(bool, Found)> = runtime
            .list_labelled()?
            .into_iter()
            .map(|container| {
                let exited = matches!(runtime.poll(&container.id), Ok(Status::Exited(_)));
                (exited, container)
            })
            .collect();
        found.sort_by_key(|(exited, container)| (!exited, Reverse(container.running_ms)));
        let records = Records::new(&config.state);
        let taint = TaintState::load(config.state.clone());
        let mut this = Self {
            config,
            runtime,
            checks,
            clock,
            jobs: Vec::new(),
            stuck: Vec::new(),
            retired: Retired::default(),
            records,
            slots: Slots::new(SLOTS),
            taint,
            exclusive: None,
            adopted_leases: Vec::new(),
            quota_health: QuotaHealth::default(),
            parked_reminded_ms: None,
            answered: Vec::new(),
            unknown_here: Vec::new(),
            silence: None,
            job_bound: super::job_bound::JobBound::default(),
            blind_wait: DEFAULT_SETTLE,
            taint_recheck: DEFAULT_TAINT_RECHECK,
            providers: Attached::none(),
            wake: Wake::default(),
            starting: BTreeMap::new(),
            sizing: BTreeMap::new(),
            run_dirs: super::run_dirs::RunDirs::default(),
        };
        let mut events = Vec::new();
        let now = this.clock.now_ms();
        this.quota_health = QuotaHealth::at_start(this.config.quota.as_ref(), now, &mut events);
        let owed = this.owed_at_start(&mut events);
        let mut stuck = Vec::new();
        for (_, container) in found {
            let now = this.clock.now_ms();
            match this.adoptable(&container, now) {
                Ok(mut job) => {
                    job.cgroup = this.runtime.cgroup(&container.id);
                    // A run that cannot be offered its host ports again is stopped.
                    if let Some(why) = this.runtime.host_port_lost(&container.id) {
                        job.lose_host_ports(why, &mut events);
                    }
                    // A host job that outlived the agent changed the host, and a marker
                    // written when it started may be all that was lost.
                    if job.host {
                        job.taint(&mut this.taint, host_taint(&job.run_id), &mut events);
                    }
                    events.push(Event::Adopted {
                        run_id: job.run_id.clone(),
                    });
                    // Its slot is held until its cleanup passes, as for a run started here.
                    if let Some(slot) = job.slot {
                        this.slots.hold(slot);
                    }
                    this.jobs.push(job);
                }
                Err(why) => stuck.extend(this.evict(&container, why, &mut events)),
            }
        }
        // Booked only now, so that a container that cannot be removed never makes a
        // container that runs look like one that does not fit.
        // A container that is still there may still run a process of its slot's uid, and no
        // cleanup check will run for it: the slot is not used again.
        for slot in stuck.iter().filter_map(|held: &Stuck| held.slot) {
            this.slots.quarantine(slot);
        }
        this.stuck = stuck;
        this.adopted_leases = this.jobs.iter().map(|job| job.lease_id.clone()).collect();
        // A container that could not be removed may still use its run's directory, and so
        // may the job of a lease the runtime left alone.
        let unread = this.runtime.unread_leases();
        for lease in &unread {
            events.push(unread_finding(lease));
        }
        let kept = this.jobs.iter().map(|job| job.run_id.as_str());
        let held = this.stuck.iter().filter_map(|held| held.run_id.as_deref());
        let left = unread.iter().map(|lease| lease.run_id.as_str());
        let owned: Vec<&str> = kept.chain(held).chain(left).collect();
        // Leftover directories carry the project ids of runs that no longer exist. Which
        // slots they sit on is read before the sweep, as usage, and their projects are
        // cleared after the trees are gone.
        let leftover = this.leftover_slots(&mut events);
        // A runtime that keeps directories of its own beside a run's (its lease, its job's
        // temporary directory) keeps them with the run's.
        let leases: Vec<String> = owned
            .iter()
            .flat_map(|run| [this.runtime.lease_dir(run), this.runtime.tmp_dir(run)])
            .flatten()
            .filter_map(|dir| {
                dir.file_name()
                    .map(|name| name.to_string_lossy().into_owned())
            })
            .collect();
        let kept = owned
            .iter()
            .copied()
            .chain(leases.iter().map(String::as_str));
        this.config.scratch.sweep(kept);
        if let Some(files) = &this.config.files {
            // A root that cannot be listed leaves earlier runs' secrets in place; say so.
            if let Err(why) = files.sweep(owned.iter().copied()) {
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::SCRATCH_FAILED,
                    message: format!("the run files root cannot be swept: {why}"),
                }));
            }
        }
        this.clear_leftovers(&leftover, &mut events);
        // The containers are taken over and the leftovers swept: what is live is known.
        this.check_owed(&owed, &mut events);
        this.restore_held(&mut events);
        Ok((this, events))
    }

    /// The slots, among those no run holds, whose project id holds usage: what a run of an
    /// earlier process left. Under a scratch quota only. A usage that cannot be read ends
    /// the look and is reported; the slots left unread are checked by the run that takes
    /// them.
    fn leftover_slots(&self, events: &mut Vec<Event>) -> Vec<u32> {
        // A quota found unusable at the start has nothing to read.
        let Some(quota) = self
            .config
            .quota
            .as_ref()
            .filter(|_| self.quota_health.why().is_none())
        else {
            return Vec::new();
        };
        let mut leftover = Vec::new();
        for slot in (0..SLOTS).filter(|slot| self.slots.is_free(*slot)) {
            match quota.usage(slot) {
                Ok(usage) if usage.is_zero() => {}
                Ok(_) => leftover.push(slot),
                Err(why) => {
                    events.push(Event::Finding(Finding {
                        run_id: None,
                        code: code::QUOTA_SLOT_BUSY,
                        message: format!(
                            "the usage of the scratch quota cannot be read ({why}): leftovers \
                             of an earlier process are not cleared"
                        ),
                    }));
                    break;
                }
            }
        }
        leftover
    }

    /// After the sweep removed the trees: takes the bound off the projects of `leftover`,
    /// and parks each slot whose project still holds usage (a tree that could not be
    /// removed) or cannot be cleared, so no run takes it; `step` reads it again.
    fn clear_leftovers(&mut self, leftover: &[u32], events: &mut Vec<Event>) {
        let Some(quota) = &self.config.quota else {
            return;
        };
        let gone = self.config.scratch.vanished();
        for slot in leftover {
            let clean = quota
                .clear(&gone, &gone, *slot)
                .and_then(|()| quota.claim(*slot).map(|_| ()));
            if let Err(why) = clean {
                self.slots.park(*slot);
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::QUOTA_SLOT_BUSY,
                    message: format!(
                        "slot {slot}: a run of an earlier process left its project in use ({why}); \
                         the slot is parked until it reads clean"
                    ),
                }));
            }
        }
    }

    /// Taints the host with `taint`, saying `detail` when there is one, and writes the
    /// marker; a marker that cannot be written is a finding that belongs to no run.
    pub(super) fn seal(&mut self, taint: Taint, detail: Option<String>, events: &mut Vec<Event>) {
        if let Err(why) = self.taint.seal(taint, detail, events) {
            events.push(Event::Finding(Finding {
                run_id: None,
                code: code::TAINT_WRITE_FAILED,
                message: why.to_string(),
            }));
        }
    }

    /// The job a labelled container stands for, or why it cannot be one: it never started,
    /// it is not keyed by job (its keying label is not `job`, as on a container of an older
    /// release's run start), its labels do not say what it booked, its run id is held
    /// already, its slot is held already, the agent holds as many runs as it
    /// may, or one of its GPUs is not offered or is held by a job taken over before it.
    ///
    /// Only its GPUs are fitted, as in `admit`: a GPU is a device one job
    /// holds alone. Its CPU and memory are the job service's to judge (it packs a host by
    /// measured load, so the bookings of the jobs it placed may add up past the offer), and
    /// its disk is left out because the offered disk is the scratch volume's free space
    /// read at start, which already excludes what the adopted runs have written. A running
    /// job is never evicted for any of the three.
    fn adoptable(&self, found: &Found, now: u64) -> Result<Job, &'static str> {
        if found.never_started {
            return Err("it was created and never started");
        }
        if !keyed_by_job(found) {
            return Err("it is not keyed by job: an older release's run start made it");
        }
        let job = Job::adopted(found, now).ok_or("its labels do not say what it booked")?;
        let used = self.booked();
        let refusals = [
            (
                self.jobs.iter().any(|held| held.run_id == job.run_id),
                "its run id is held already",
            ),
            (
                job.slot.is_some_and(|slot| !self.slots.is_free(slot)),
                "its slot is held already",
            ),
            (
                !self.listable(&job.run_id),
                "the agent holds as many runs as a heartbeat can list",
            ),
            (
                !job.booking.gpus_fit(&self.config.capacity, &used),
                "one of its GPUs is not offered or is held by a job taken over",
            ),
        ];
        match refusals.into_iter().find(|(refused, _)| *refused) {
            Some((_, why)) => Err(why),
            None => Ok(job),
        }
    }

    /// Stops and removes a container no job stands for, so that nothing runs on the host
    /// unbooked, and records it. A stop that fails does not keep the removal from being
    /// tried (removal takes a running container too); a removal that fails is the louder
    /// finding, because the container is then still there, and it is returned to be booked
    /// and tried again.
    fn evict(&mut self, found: &Found, why: &str, events: &mut Vec<Event>) -> Option<Stuck> {
        let id = &found.id;
        // A container that may be a host job's changed the host whatever becomes of it
        // now: its booking being wrong does not undo that, and it is not left to a
        // removal that may fail.
        if may_change_host(found) {
            let run = label_id(found, label::RUN);
            self.seal(host_taint_of(run), None, events);
        }
        let _ = self.runtime.stop(id, self.config.stop_grace);
        let (code, fate, stuck) = match self.runtime.remove(id) {
            Ok(()) => (code::UNADOPTABLE, "stopped and removed".to_owned(), None),
            Err(failed) => {
                // A container that stays on the host is a cleanup that failed.
                self.seal(cleanup_taint(None, code::UNADOPTABLE_KEPT), None, events);
                (
                    code::UNADOPTABLE_KEPT,
                    format!("not removed, still on the host and booked: {failed}"),
                    Some(Stuck {
                        run_id: label_id(found, label::RUN).map(str::to_owned),
                        slot: slot_label(found),
                        id: id.clone(),
                        booking: Booking::from_labels(found)
                            .unwrap_or_else(|| Booking::everything(&self.config.capacity)),
                    }),
                )
            }
        };
        events.push(Event::Finding(Finding {
            run_id: None,
            code,
            message: format!("container {}: {why}; {fate}", id.0),
        }));
        stuck
    }

    /// Tries again to stop and remove the containers that could not be removed; the
    /// booking of one that is gone is freed.
    pub(super) fn retry_stuck(&mut self, events: &mut Vec<Event>) {
        let Self {
            stuck,
            runtime,
            config,
            providers,
            clock,
            ..
        } = self;
        let now = clock.now_ms();
        stuck.retain(|held| {
            let _ = runtime.stop(&held.id, config.stop_grace);
            let gone = runtime.remove(&held.id).is_ok();
            if gone {
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::UNADOPTABLE,
                    message: format!("container {}: removed on a later attempt", held.id.0),
                }));
                // The run it stood for holds nothing now: its sources are released.
                held.run_id.iter().for_each(|run| providers.leave(run, now));
            }
            !gone
        });
    }
}
