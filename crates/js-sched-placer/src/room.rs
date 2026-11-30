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
//! its CPU ([`Room::fits_without_cpu`]): the engine judges that one slot by slot
//! ([`crate::engine`]). The memory shadow reads the room too: every axis but memory
//! ([`Room::fits_without_memory`]), the memory a host can book ([`Room::memory_capacity`]) and
//! whether its flat bookings refuse a job ([`Room::booked_memory_refusal`]).
//!
//! A host whose memory the walk judges by its jobs' remaining maximum
//! (`docs/design/memory-over-time.md`, section 5) is held to a memory capacity of
//! `(schedulable memory + F).saturating_sub(H)` instead ([`Room::judge_memory`]): `F` the flat
//! bookings its line held when judged, `H` its memory charge. Its line's sum of flat bookings,
//! with the walk's placements added at their flat booking, is held to that capacity, which is the
//! store's own test of the same capacity ([`Room::capacity`]): `H` plus the walk's placements plus
//! the new booking within the schedulable memory.
//!
//! Each placement also carries the live allocations of its host the pass decided on
//! (`Pictured`), and the store refuses it when the host holds another: another server placed
//! there since the pass read the job tables (an update runs two servers at once), so a room
//! judged by this server alone, the CPU of a host booked by curve among it, is never booked
//! twice.

use std::collections::{BTreeMap, BTreeSet};

use js_agent_wire::NetworkCeiling;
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
}

/// What a job of `booked` books on a host whose agent books `quota_disk_bytes` for a job that
/// names no disk: a share with no disk named books that quota (when the host has one); a share
/// that names its disk, a share on a host with no quota, and a whole host book as they are.
pub fn on_host(booked: Booked, quota_disk_bytes: Option<u64>) -> Booked {
    match booked {
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes: 0,
            accelerators,
        } => Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes: quota_disk_bytes.unwrap_or(0),
            accelerators,
        },
        other => other,
    }
}

/// What `booked` books on `host` of `open` ([`on_host`] with the host's quota); `booked` itself
/// for a host `open` does not list.
pub fn booked_on(open: &BTreeMap<HostId, OpenHost>, host: &HostId, booked: Booked) -> Booked {
    let quota = open.get(host).and_then(|offer| offer.quota_disk_bytes);
    on_host(booked, quota)
}

/// One host's line of the ledger.
#[derive(Debug, Clone)]
struct Line {
    capacity: Capacity,
    quota_disk_bytes: Option<u64>,
    /// What its live allocations book, and what the pass's placements on it have added.
    booking: HostBooking,
    /// When the walk judges the host's memory by its jobs' remaining maximum: its memory charge
    /// and the flat memory its line booked when it was judged.
    judged: Option<Judged>,
}

/// A host whose memory the walk judges by its jobs' remaining maximum.
#[derive(Debug, Clone, Copy)]
struct Judged {
    /// `H`: the host's memory charge, in bytes.
    charge: u64,
    /// `F`: the flat memory its line booked when judged, in bytes.
    flat: u64,
}

impl Line {
    /// The capacity the line holds a placement to: its own, with the memory of a judged host
    /// `(capacity + F).saturating_sub(H)`.
    fn held_to(&self) -> Capacity {
        let memory_bytes = self.judged.map_or(self.capacity.memory_bytes, |judged| {
            let room = self.capacity.memory_bytes.saturating_add(judged.flat);
            room.saturating_sub(judged.charge)
        });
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
}

impl Room {
    /// The ledger of the hosts `open`, each with the sum of the allocations of `live` that book
    /// on it (those whose step is booked or releasing, as the store sums them).
    pub fn of(open: &BTreeMap<HostId, OpenHost>, live: &[AllocationRecord]) -> Self {
        let mut lines: BTreeMap<HostId, Line> = open
            .iter()
            .filter_map(|(host, offer)| {
                let line = Line {
                    capacity: offer.capacity?,
                    quota_disk_bytes: offer.quota_disk_bytes,
                    booking: HostBooking::default(),
                    judged: None,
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
        Self { lines }
    }

    /// Whether `host` has room for `booked`, as the store's capacity check reads it (with the
    /// memory capacity of a host whose memory the walk judges, [`Room::judge_memory`]); a host
    /// with no capacity always has.
    pub fn fits(&self, host: &HostId, booked: Booked) -> bool {
        self.lines.get(host).is_none_or(|line| {
            let booked = on_host(booked, line.quota_disk_bytes);
            line.held_to().has_room(&line.booking, &booked)
        })
    }

    /// Whether `host` has room for `booked` on every axis but its CPU, which the caller judges
    /// (a host that books by CPU curve); a host with no capacity always has.
    pub fn fits_without_cpu(&self, host: &HostId, booked: Booked) -> bool {
        self.lines.get(host).is_none_or(|line| {
            let booked = on_host(booked, line.quota_disk_bytes);
            let capacity = Capacity {
                cpu_millis: u64::MAX,
                ..line.held_to()
            };
            capacity.has_room(&line.booking, &booked)
        })
    }

    /// Holds `host`'s memory to its jobs' remaining maximum for the rest of the pass: `charge`
    /// is the host's memory charge `H`, and the flat memory its line books now is `F`. From
    /// here its memory capacity is `(capacity + F).saturating_sub(H)` ([`Room::fits`],
    /// [`Room::capacity`]), and a host it fills by memory is refused as
    /// [`RefusalKind::MemoryCurve`]. A host with no capacity is not judged; a second call
    /// replaces the first.
    pub(crate) fn judge_memory(&mut self, host: &HostId, charge: u64) {
        if let Some(line) = self.lines.get_mut(host) {
            let flat = line.booking.memory_bytes;
            line.judged = Some(Judged { charge, flat });
        }
    }

    /// The capacity the store holds a placement on `host` to, as this ledger holds it: the
    /// host's own, with the memory of a host the walk judges by remaining maximum
    /// ([`Room::judge_memory`]); `None` for a host with no capacity.
    pub(crate) fn capacity(&self, host: &HostId) -> Option<Capacity> {
        self.lines.get(host).map(Line::held_to)
    }

    /// Whether `host` has room for `booked` on every axis but its memory, which the memory shadow
    /// judges by its own projection; a host with no capacity always has.
    pub(crate) fn fits_without_memory(&self, host: &HostId, booked: Booked) -> bool {
        self.lines.get(host).is_none_or(|line| {
            let booked = on_host(booked, line.quota_disk_bytes);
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
    /// refusal of [`Room::booked_memory_refusal`], or, on a host whose memory the walk judges
    /// ([`Room::judge_memory`]), a [`RefusalKind::MemoryCurve`] refusal of `H` with the walk's
    /// placements on it (at their flat booking), the memory `booked` adds and the host's own
    /// schedulable memory. `None` when the host has no capacity, `booked` is a whole host or its
    /// memory fits.
    pub(crate) fn memory_refusal(&self, host: &HostId, booked: Booked) -> Option<Refusal> {
        let line = self.lines.get(host)?;
        let Some(judged) = line.judged else {
            return self.booked_memory_refusal(host, booked);
        };
        let Booked::Shape { memory_bytes, .. } = booked else {
            return None;
        };
        let placed = line.booking.memory_bytes.saturating_sub(judged.flat);
        let counted = judged.charge.saturating_add(placed);
        let limit = line.capacity.memory_bytes;
        over(RefusalKind::MemoryCurve, counted, memory_bytes, limit)
    }

    /// Whether a host of the ledger has room on its booked CPU for a job that needs `needs`, by
    /// the CPU alone: for a share, a host no allocation books whole whose bookings leave the
    /// CPU the share asks for; for the whole host, a host that books nothing. A host with no
    /// capacity is not in the ledger and never has.
    pub(crate) fn cpu_free_for(&self, needs: &Needs) -> bool {
        self.lines.values().any(|line| match needs {
            Needs::WholeHost => line.booking.allocations == 0,
            Needs::Shape(resources) => {
                let total = line.booking.cpu_millis.checked_add(resources.cpu_millis());
                !line.booking.whole_host && total.is_some_and(|t| t <= line.capacity.cpu_millis)
            }
        })
    }

    /// Adds a placement of `booked` on `host` to its sum.
    pub fn add(&mut self, host: &HostId, booked: Booked) {
        if let Some(line) = self.lines.get_mut(host) {
            let booked = on_host(booked, line.quota_disk_bytes);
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
        } => HostBooking {
            cpu_millis: booking.cpu_millis.saturating_add(cpu_millis),
            memory_bytes: booking.memory_bytes.saturating_add(memory_bytes),
            disk_bytes: booking.disk_bytes.saturating_add(disk_bytes),
            accelerators: booking.accelerators.saturating_add(accelerators),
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
