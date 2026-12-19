//! What each open host has room for in a pass, held to the rule the store holds a placement to
//! ([`js_jobs::JobStore::place_claimed`]): the engine never chooses a host whose capacity the
//! store would find full, which would leave the job queued and the same host chosen again on
//! every pass while another host has room.
//!
//! A host's capacity is the bound its agent enforces (the summed bookings of its jobs against
//! what its hello offers) or, for a host that reports load admission, the slacked capacity the
//! store holds it to. A job that names no disk books the disk its host's agent books for it,
//! the scratch quota's default ([`OpenHost::quota_disk_bytes`]), so the allocation the store
//! records books what the agent books. A host that books by CPU curve is held to every axis but
//! its CPU ([`Room::fits_without_cpu`]): the engine judges that one against the host's sum over
//! time ([`crate::engine`]). The memory shadow reads the room too: every axis but memory
//! ([`Room::fits_without_memory`]), the memory a host can book ([`Room::memory_capacity`]) and
//! whether its flat bookings refuse a job ([`Room::booked_memory_refusal`]).
//!
//! A host that reports an open-file table ([`OpenHost::open_files`], a Mac) books each job a
//! charge of it, as memory is booked: the job's own ask, else its class's learned peak, else the
//! host's default ([`js_caps::HostOpenFiles::charge`], [`on_host`]); the charges of its live
//! allocations and the pass's placements together are held to its open-file budget
//! ([`js_jobs::Capacity::open_files`]), and a host they fill is refused as `booked-open-files`
//! ([`Room::open_files_refusal`]). A job charged more than one job may be there is never placed
//! there ([`OpenHost::takes_open_files`]). A host with no table books no open files.
//!
//! A host whose memory the walk judges by the sum of its jobs' memory curves, point by point
//! (`docs/design/memory-over-time.md`, section 5) is held to every axis but its memory
//! ([`Room::judge_memory`]), as a host booked by CPU curve is held to every axis but its CPU: the
//! engine judges its memory by that sum (`crate::engine`'s `memory_room`), and the store is
//! handed its capacity with the memory lifted ([`Room::capacity`]).
//!
//! Each placement also carries the live allocations of its host the pass decided on
//! (`Pictured`), and the store refuses it when the host holds another: another server placed
//! there since the pass read the job tables (an update runs two servers at once), so a room
//! judged by this server alone, the CPU of a host booked by curve among it, is never booked
//! twice.

use std::collections::{BTreeMap, BTreeSet};

use js_agent_wire::NetworkCeiling;
use js_caps::HostOpenFiles;
use js_jobs::{
    AllocationId, AllocationRecord, AllocationStep, Booked, Capacity, HostBooking, Needs,
};
use js_sched::{ProviderRank, Refusal, RefusalKind};
use js_types::HostId;

/// A host a pass may place on: the network ceiling its hello advertises, whether it reported
/// that it runs host jobs, and the machine provider it is of.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OpenHost {
    /// The most network the host's agent gives a job.
    pub ceiling: NetworkCeiling,
    /// Whether the host's hello reported `host-jobs`.
    pub host_jobs: bool,
    /// Whether the host's hello reported `load-admission`
    /// ([`js_agent_wire::LOAD_ADMISSION_CAPABILITY`]). `false`, the default: the host is packed
    /// by the summed bookings of its jobs, as its agent counts them.
    pub load_admission: bool,
    /// The machine provider the host is of, and where the Default platform lists it (design
    /// section 5.6, step 4): a job goes to a free host of the first provider in that order
    /// that has one. `None`: of no provider the platform lists, ranked after every host that
    /// is (the server offers no such host).
    pub rank: Option<ProviderRank>,
    /// What the host can book, which a placement is held to in its own transaction against the
    /// allocations the store holds ([`js_jobs::JobStore::place_claimed`]), and the walk holds
    /// its choice of host to ([`Room`]); `None`: the engine's picture alone decides.
    pub capacity: Option<Capacity>,
    /// The disk the host's agent books for a job that names none: its scratch quota's default.
    /// `None`: the host has no such default, and such a job books no disk there.
    pub quota_disk_bytes: Option<u64>,
    /// Whether the host's hello reported `start-fence`
    /// ([`js_agent_wire::START_FENCE_CAPABILITY`]): its agent tells two placements of one job
    /// apart, so it may take a later attempt of a job it held an earlier one of. `false`, the
    /// default: such a job is kept off it ([`crate::engine`]'s `jobs_retry`).
    pub start_fence: bool,
    /// The mount providers the host's agent reports down
    /// ([`js_agent_wire::Heartbeat::providers_down`]): a job that books a share of a host and
    /// whose layers or mounts name one (its `mount-provider.<name>` capability) is not placed
    /// on the host; a job that books the whole host is not held to it. Empty, the default:
    /// every provider its hello reports serves.
    pub providers_down: BTreeSet<String>,
    /// The most jobs a pass may place on the host: a host its server holds back for its
    /// refused starts is offered for one, its probe. `None`, the default: as many as its room
    /// takes.
    pub start_limit: Option<u32>,
    /// The open-file table the host's agent reports (a Mac): what each job placed there is
    /// charged of it and the most one job may be. `None`, the default: the host books no open
    /// files.
    pub open_files: Option<HostOpenFiles>,
}

impl OpenHost {
    /// Whether one job that books `booked` can ever run here by its open files: a host with no
    /// open-file table, a whole host and a share whose charge here is at most the most one job
    /// may be charged ([`HostOpenFiles::takes`]).
    #[must_use]
    pub fn takes_open_files(&self, booked: Booked) -> bool {
        let charge = on_host(booked, None, self.open_files);
        match (self.open_files, charge) {
            (Some(table), Booked::Shape { open_files, .. }) => table.takes(open_files),
            _ => true,
        }
    }
}

/// What a job of `booked` books on a host whose agent books `quota_disk_bytes` for a job that
/// names no disk and reports the open-file table `open_files`: a share with no disk named books
/// that quota (when the host has one), and a share books its charge of the table
/// ([`HostOpenFiles::charge`] of the open files it asks for, zero for none) on a host with one
/// and no open files on a host without; a share that names its disk keeps it, and a whole host
/// books as it is. Booking a booking again on the same host books the same.
pub fn on_host(
    booked: Booked,
    quota_disk_bytes: Option<u64>,
    open_files: Option<HostOpenFiles>,
) -> Booked {
    match booked {
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators,
            open_files: asked,
        } => Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes: match disk_bytes {
                0 => quota_disk_bytes.unwrap_or(0),
                named => named,
            },
            accelerators,
            open_files: open_files.map_or(0, |table| table.charge(asked)),
        },
        Booked::WholeHost => Booked::WholeHost,
    }
}

/// What `booked` books on `host` of `open` ([`on_host`] with the host's quota and open-file
/// table); `booked` itself for a host `open` does not list.
pub fn booked_on(open: &BTreeMap<HostId, OpenHost>, host: &HostId, booked: Booked) -> Booked {
    match open.get(host) {
        Some(offer) => on_host(booked, offer.quota_disk_bytes, offer.open_files),
        None => booked,
    }
}

/// One host's line of the ledger.
#[derive(Debug, Clone)]
struct Line {
    capacity: Capacity,
    quota_disk_bytes: Option<u64>,
    open_files: Option<HostOpenFiles>,
    /// What its live allocations book, and what the pass's placements on it have added.
    booking: HostBooking,
    /// Whether the walk judges the host's memory itself, by the sum of its jobs' memory curves.
    judged: bool,
}

impl Line {
    /// What `booked` books on this line's host ([`on_host`]).
    fn booked(&self, booked: Booked) -> Booked {
        on_host(booked, self.quota_disk_bytes, self.open_files)
    }

    /// The capacity the line holds a placement to: its own, with the memory of a judged host
    /// lifted (the walk judges it).
    fn held_to(&self) -> Capacity {
        let memory_bytes = if self.judged {
            u64::MAX
        } else {
            self.capacity.memory_bytes
        };
        Capacity {
            memory_bytes,
            ..self.capacity
        }
    }
}

/// The ledger of a pass: for each open host that has a capacity, that capacity, its quota
/// default and the sum of what it books, which each placement of the walk adds to.
#[derive(Debug, Clone, Default)]
pub struct Room {
    lines: BTreeMap<HostId, Line>,
    /// For each open host offered with a start limit ([`OpenHost::start_limit`]), the jobs the
    /// pass may still place on it.
    starts_left: BTreeMap<HostId, u32>,
}

impl Room {
    /// The ledger of the hosts `open`, each with the sum of the allocations of `live` that book
    /// on it (those whose step is booked or releasing, as the store sums them), and the jobs a
    /// host offered with a start limit may take.
    pub fn of(open: &BTreeMap<HostId, OpenHost>, live: &[AllocationRecord]) -> Self {
        let starts_left = open
            .iter()
            .filter_map(|(host, offer)| Some((host.clone(), offer.start_limit?)))
            .collect();
        let mut lines: BTreeMap<HostId, Line> = open
            .iter()
            .filter_map(|(host, offer)| {
                let line = Line {
                    capacity: offer.capacity?,
                    quota_disk_bytes: offer.quota_disk_bytes,
                    open_files: offer.open_files,
                    booking: HostBooking::default(),
                    judged: false,
                };
                Some((host.clone(), line))
            })
            .collect();
        for allocation in live {
            if allocation.step == AllocationStep::Freed {
                continue;
            }
            if let Some(line) = lines.get_mut(&allocation.host) {
                line.booking = plus(line.booking, &allocation.booked);
            }
        }
        Self { lines, starts_left }
    }

    /// Whether the pass may place another job on `host` by its start limit: a host offered with
    /// none always may.
    fn may_start(&self, host: &HostId) -> bool {
        self.starts_left.get(host).is_none_or(|left| *left > 0)
    }

    /// Whether `host` has room for `booked`, as the store's capacity check reads it (with the
    /// memory capacity of a host whose memory the walk judges, [`Room::judge_memory`]), and may
    /// take another job by its start limit; a host with no capacity always has room.
    pub fn fits(&self, host: &HostId, booked: Booked) -> bool {
        self.may_start(host)
            & self.lines.get(host).is_none_or(|line| {
                let booked = line.booked(booked);
                line.held_to().has_room(&line.booking, &booked)
            })
    }

    /// Whether `host` has room for `booked` on every axis but its CPU, which the caller judges
    /// (a host that books by CPU curve), and may take another job by its start limit; a host
    /// with no capacity always has room.
    pub fn fits_without_cpu(&self, host: &HostId, booked: Booked) -> bool {
        self.may_start(host)
            & self.lines.get(host).is_none_or(|line| {
                let booked = line.booked(booked);
                let capacity = Capacity {
                    cpu_millis: u64::MAX,
                    ..line.held_to()
                };
                capacity.has_room(&line.booking, &booked)
            })
    }

    /// Leaves `host`'s memory to the walk for the rest of the pass, which judges it by the
    /// sum of its jobs' memory curves, point by point: from here no memory test of this ledger is
    /// made on it ([`Room::fits`], [`Room::capacity`], [`Room::memory_refusal`]). A host with no capacity
    /// is not judged.
    pub(crate) fn judge_memory(&mut self, host: &HostId) {
        if let Some(line) = self.lines.get_mut(host) {
            line.judged = true;
        }
    }

    /// The capacity the store holds a placement on `host` to, as this ledger holds it: the
    /// host's own, with the memory of a host the walk judges lifted ([`Room::judge_memory`]);
    /// `None` for a host with no capacity.
    pub(crate) fn capacity(&self, host: &HostId) -> Option<Capacity> {
        self.lines.get(host).map(Line::held_to)
    }

    /// Whether `host` has room for `booked` on every axis but its memory, which the memory shadow
    /// judges by its own projection, and may take another job by its start limit; a host with no
    /// capacity always has room.
    pub(crate) fn fits_without_memory(&self, host: &HostId, booked: Booked) -> bool {
        self.may_start(host)
            & self.lines.get(host).is_none_or(|line| {
                let booked = line.booked(booked);
                let capacity = Capacity {
                    memory_bytes: u64::MAX,
                    ..line.capacity
                };
                capacity.has_room(&line.booking, &booked)
            })
    }

    /// The memory `host` can book, which a placement on it is held to; `None` for a host with no
    /// capacity. A host whose memory the walk judges reads its own schedulable memory here.
    pub(crate) fn memory_capacity(&self, host: &HostId) -> Option<u64> {
        self.lines.get(host).map(|line| line.capacity.memory_bytes)
    }

    /// Why `host` has no room for `booked` by its flat memory bookings, when that is why: the
    /// memory its allocations book, the memory `booked` adds and the memory it can book, as a
    /// booked-memory refusal, whether or not the walk judges the host's memory. `None` when the
    /// host has no capacity, `booked` is a whole host or its memory fits.
    pub(crate) fn booked_memory_refusal(&self, host: &HostId, booked: Booked) -> Option<Refusal> {
        let line = self.lines.get(host)?;
        let Booked::Shape { memory_bytes, .. } = booked else {
            return None;
        };
        let (counted, limit) = (line.booking.memory_bytes, line.capacity.memory_bytes);
        over(RefusalKind::BookedMemory, counted, memory_bytes, limit)
    }

    /// Why `host` has no room for `booked` by memory, as this ledger holds it: the booked-memory
    /// refusal of [`Room::booked_memory_refusal`]. `None` when the host has no capacity,
    /// `booked` is a whole host, its memory fits, or the walk judges its memory
    /// ([`Room::judge_memory`]), which refuses it itself.
    pub(crate) fn memory_refusal(&self, host: &HostId, booked: Booked) -> Option<Refusal> {
        let line = self.lines.get(host)?;
        if line.judged {
            return None;
        }
        self.booked_memory_refusal(host, booked)
    }

    /// Why `host` has no room for `booked` by the open files its allocations are charged: the
    /// open files they are charged, the job's charge there and the host's open-file budget, as a
    /// booked-open-files refusal. `None` when the host has no capacity or no open-file budget,
    /// `booked` is a whole host or its charge fits.
    pub(crate) fn open_files_refusal(&self, host: &HostId, booked: Booked) -> Option<Refusal> {
        let line = self.lines.get(host)?;
        let limit = line.capacity.open_files?;
        let Booked::Shape { open_files, .. } = line.booked(booked) else {
            return None;
        };
        let counted = line.booking.open_files;
        over(RefusalKind::BookedOpenFiles, counted, open_files, limit)
    }

    /// Why `host` has no room for `booked`, as this ledger holds it, when the bookings it holds
    /// say why: by memory ([`Room::memory_refusal`]), else by open files
    /// ([`Room::open_files_refusal`]). `None` when neither does.
    pub(crate) fn full_refusal(&self, host: &HostId, booked: Booked) -> Option<Refusal> {
        let memory = self.memory_refusal(host, booked);
        memory.or_else(|| self.open_files_refusal(host, booked))
    }

    /// Whether a host of the ledger has room on its booked CPU for a job that needs `needs`, by
    /// the CPU alone: for a share, a host no allocation books whole whose bookings leave the
    /// CPU the share asks for; for the whole host, a host that books nothing. A host with no
    /// capacity is not in the ledger and never has.
    pub(crate) fn cpu_free_for(&self, needs: &Needs) -> bool {
        self.cpu_free_among(needs, |_| false)
    }

    /// [`Room::cpu_free_for`] over the hosts of the ledger that `left_out` does not name.
    pub(crate) fn cpu_free_among(&self, needs: &Needs, left_out: impl Fn(&HostId) -> bool) -> bool {
        let lines = self.lines.iter().filter(|(host, _)| !left_out(host));
        lines.into_iter().any(|(_, line)| match needs {
            Needs::WholeHost => line.booking.allocations == 0,
            Needs::Shape(resources) => {
                let total = line.booking.cpu_millis.checked_add(resources.cpu_millis());
                !line.booking.whole_host && total.is_some_and(|t| t <= line.capacity.cpu_millis)
            }
        })
    }

    /// Adds a placement of `booked` on `host` to its sum, and takes one from its start limit.
    pub fn add(&mut self, host: &HostId, booked: Booked) {
        if let Some(left) = self.starts_left.get_mut(host) {
            *left = left.saturating_sub(1);
        }
        if let Some(line) = self.lines.get_mut(host) {
            let booked = line.booked(booked);
            line.booking = plus(line.booking, &booked);
        }
    }
}

/// A refusal of `kind` when `counted + new` is above `limit` (or overflows); `None` when it fits.
fn over(kind: RefusalKind, counted: u64, new: u64, limit: u64) -> Option<Refusal> {
    let fits = counted.checked_add(new).is_some_and(|total| total <= limit);
    (!fits).then_some(Refusal {
        kind,
        counted,
        new,
        limit,
        measured_cpu_millis: None,
        terms: None,
    })
}

/// The live allocations of each host as a pass decided from them: those of the job tables the
/// pass read, and each one its own commits added since. A placement carries its host's to the
/// store ([`js_jobs::Placement::seen`]), which refuses it as
/// [`js_jobs::JobStoreError::HostMoved`] when the host holds an allocation not among them.
#[derive(Debug, Default)]
pub(crate) struct Pictured {
    /// Each host's live allocations.
    hosts: BTreeMap<HostId, BTreeSet<AllocationId>>,
}

impl Pictured {
    /// The picture of `live`, the live allocations of the job tables a pass read.
    #[must_use]
    pub(crate) fn of(live: &[AllocationRecord]) -> Self {
        let mut pictured = Self::default();
        live.iter().for_each(|allocation| pictured.add(allocation));
        pictured
    }

    /// The live allocations of `host` in the picture: none for a host it holds none of.
    #[must_use]
    pub(crate) fn on(&self, host: &HostId) -> BTreeSet<AllocationId> {
        self.hosts.get(host).cloned().unwrap_or_default()
    }

    /// Adds `allocation`, which the pass committed, to its host's.
    pub(crate) fn add(&mut self, allocation: &AllocationRecord) {
        let held = self.hosts.entry(allocation.host.clone()).or_default();
        held.insert(allocation.allocation_id);
    }
}

/// `booking` with `booked` added (a count that would overflow stays at the top).
fn plus(booking: HostBooking, booked: &Booked) -> HostBooking {
    let allocations = booking.allocations.saturating_add(1);
    match *booked {
        Booked::WholeHost => HostBooking {
            whole_host: true,
            allocations,
            ..booking
        },
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators,
            open_files,
        } => HostBooking {
            cpu_millis: booking.cpu_millis.saturating_add(cpu_millis),
            memory_bytes: booking.memory_bytes.saturating_add(memory_bytes),
            disk_bytes: booking.disk_bytes.saturating_add(disk_bytes),
            accelerators: booking.accelerators.saturating_add(accelerators),
            open_files: booking.open_files.saturating_add(open_files),
            allocations,
            ..booking
        },
    }
}

#[cfg(test)]
#[path = "room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "room_judged_tests.rs"]
mod judged_tests;

#[cfg(test)]
#[path = "room_open_files_tests.rs"]
mod open_files_tests;
