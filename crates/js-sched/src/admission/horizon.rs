//! The predicate over the horizon: the flat rule's two inequalities evaluated at each
//! minute ahead, on the worker's predicted load curve.
//!
//! For `tau` in `0..=HORIZON`, and once more at the `H+` slot, with `F` the covered
//! leases' charge and `U` the uncovered leases' charge at that slot:
//!
//! ```text
//! CPU:    F(tau) + U(tau) + V_cpu + c_new(tau)                           <= C_cpu * (1 + s_cpu)
//!         F(0) + U(0) = max(measured, max(before, F_c) + U_seen(0)) + U_unseen(0)
//!         F_c = f * sum p(covered flat) + sum c(covered by curve)
//! memory: max(sum R(tau, all), working_set + sum R(tau, uncovered)) + V_mem + R_new(tau)
//!                                                                         <= C_mem * (1 + s_mem)
//! ```
//!
//! Memory is checked at `tau = 0` alone: every term of its left side falls (or stays) as
//! `tau` grows, since a lease is charged the remaining maximum of its curve, which never
//! rises with the minute, or a flat figure, or nothing after its expected life.
//!
//! `U_seen` is the charge of the uncovered leases that were on the ledger when the newest
//! reading was taken in: they ran for part of its window at most, so some of what they
//! used is in the measurement. They are added in full to `before`, the cores of the window
//! ahead of the newest, which holds none of it, and the result is raised to the
//! measurement rather than added to it. `U_unseen` is the charge of the leases placed
//! after that reading, which no reading holds any of.
//!
//! The measurement enters at `tau = 0` only, and only raises the figure. At every later
//! slot only the curves count. With no lease charged over time the slot-0 inequalities are
//! the flat rule's, and every later slot reads the same figures or less, so the result is
//! the flat rule's.
//!
//! On a worker whose CPU the caller judges ([`crate::Scheduler::set_cpu_judged`]) the CPU
//! inequality is not evaluated at any slot; memory is. On a worker whose memory the caller
//! judges ([`crate::Scheduler::set_memory_judged`]) the memory inequality at minute 0 is
//! not evaluated either (nor is the flat guard, in [`crate::Scheduler`]'s admission).
//!
//! One further guard, on by default (`d` = 0, see [`flat_memory_refusal`]): the sum of
//! the *flat* memory costs of every lease on the worker (cold and demoted ones included),
//! with the new lease's, must stay within `(1 + d) * C_mem`, whatever way the new lease
//! is charged. It bounds what a memory misfit shared by many keys can do, which the
//! curves cannot see, and what a lease charged flat (a retry up the memory ladder, a cold
//! key) adds beside leases charged by curve.

use js_types::sched::Resources;
use js_types::sched::usage::LeaseCost;

use super::LoadConfig;
use super::ledger::{Left, Totals};
use super::profile::{Profile, SLOTS};
use crate::refusal::{Refusal, RefusalKind};

/// The CPU a worker is charged `slot` minutes ahead, before a new lease: the covered
/// leases, the uncovered, and the VMs' booked cores. `(measured, before)` are the
/// measurement and the window before the newest ([`Left::before`]).
///
/// At slot 0 the covered leases are raised to the measurement. The uncovered leases the
/// newest reading has seen (placed before it was taken in) ran part of its window at
/// most, so some of their use is in the measurement and none is in the window before:
/// they are added in full to the larger of that window and the covered charge, and the
/// result is raised to the measurement. Only the leases placed after the newest reading
/// are added to the measurement itself. So a rise in the newest window is taken to be the
/// seen leases' own use, up to their predictions, and is not counted a second time.
pub(crate) fn cpu_left(
    t: &Totals,
    slot: usize,
    (measured, before): (u64, u64),
    cfg: &LoadConfig,
) -> u64 {
    let covered = t.cpu_covered_at(slot, cfg);
    let uncovered = t.cpu_uncovered_at(slot);
    let charged = if slot == 0 {
        let unseen = t.cpu_unseen_at(slot);
        let seen = uncovered.saturating_sub(unseen);
        covered
            .max(before)
            .saturating_add(seen)
            .max(measured)
            .saturating_add(unseen)
    } else {
        covered.saturating_add(uncovered)
    };
    charged.saturating_add(t.vm_cpu)
}

/// The memory a worker is charged `slot` minutes ahead, before a new lease.
pub(crate) fn mem_left(t: &Totals, slot: usize, working_set: u64) -> u64 {
    t.mem_all_at(slot)
        .max(working_set.saturating_add(t.mem_uncovered_at(slot)))
        .saturating_add(t.vm_mem)
}

/// What a new lease of `cost` (already clamped to `capacity`), charged over time as
/// `profile` says, is charged `slot` minutes ahead on a worker charged as `left`, as
/// `(millicores, bytes)`: its curve's figure at the slot, clamped to the worker; the flat
/// charge at every slot where the lease is charged flat, and on a worker charged by
/// prediction alone, where the least cores a lease is charged there apply.
pub(crate) fn new_charge(
    cost: &LeaseCost,
    profile: Option<&Profile>,
    left: &Left,
    capacity: &Resources,
    slot: usize,
) -> (u64, u64) {
    match profile.filter(|_| !left.fallback) {
        Some(p) => (
            p.new_cpu(slot).min(capacity.cpu_millis),
            p.new_mem(slot).min(capacity.memory_bytes),
        ),
        None => (left.charged_cpu(cost), cost.memory_bytes),
    }
}

/// Why a lease of `cost`, charged over time as `profile` says (flat when `None`), does not
/// fit a worker of `capacity` charged as `left`, or `None` if it fits at every slot.
/// CPU is judged first (not at all when `cpu_judged`), then memory (not at all when
/// `memory_judged`), as the pair `(cpu_judged, memory_judged)` says. The flat-memory guard is [`flat_memory_refusal`].
pub(crate) fn refusal(
    t: &Totals,
    cost: &LeaseCost,
    profile: Option<&Profile>,
    left: &Left,
    capacity: &Resources,
    cfg: &LoadConfig,
    (cpu_judged, memory_judged): (bool, bool),
) -> Option<Refusal> {
    let cpu_limit = cfg.cpu_limit(capacity);
    let mem_limit = cfg.mem_limit(capacity);
    let new_cpu = |slot: usize| new_charge(cost, profile, left, capacity, slot).0;
    let new_mem = new_charge(cost, profile, left, capacity, 0).1;
    // On a worker whose CPU the caller judges ([`crate::Scheduler::set_cpu_judged`]) no slot
    // of the curve is tested here.
    for slot in 0..if cpu_judged { 0 } else { SLOTS } {
        let at = cpu_left(t, slot, (left.measured, left.before), cfg);
        let new = new_cpu(slot);
        if at.saturating_add(new) > cpu_limit {
            let refusal = Refusal::new(RefusalKind::Cpu, at, new, cpu_limit);
            // Only a host charged by measurement is judged over the horizon.
            return Some(refusal.measured(Some(left.measured)));
        }
    }
    // Memory is checked at minute 0 alone: a charge by curve is the remaining maximum
    // from the minute on, which never rises with the minute, a flat charge is the same at
    // every minute, and a charge that ends with the lease's life only falls, so the sum at
    // any later minute is no more than at minute 0 (the measurement enters at 0 too).
    // On a worker whose memory the caller judges it is not tested here.
    let at = mem_left(t, 0, left.working_set);
    if !memory_judged && at.saturating_add(new_mem) > mem_limit {
        return Some(Refusal::new(
            RefusalKind::PredictedMemory,
            at,
            new_mem,
            mem_limit,
        ));
    }
    None
}

/// Why the flat-memory guard refuses a lease of `cost` (already clamped to `capacity`):
/// the flat memory costs of every lease on the worker, cold and demoted ones included,
/// and the VMs' booked memory, with the new lease's, are above `(1 + d) * C_mem`. It
/// holds for every action lease, charged by curve or flat, on a worker charged by
/// measurement or by prediction alone; `None` when the guard is off. A VM is judged by
/// the same sum, with its booked memory as its cost, besides the booked-capacity rule
/// it keeps. Whole-machine leases are never judged, and an action or a VM at the whole
/// host's memory runs on a worker with no lease, so it passes on its own cost.
pub(crate) fn flat_memory_refusal(
    t: &Totals,
    cost: &LeaseCost,
    capacity: &Resources,
    cfg: &LoadConfig,
) -> Option<Refusal> {
    let d = cfg.flat_memory_slack_permille?;
    let held = t.mem_all().saturating_add(t.vm_mem);
    let limit = super::scale(capacity.memory_bytes, 1000 + u64::from(d), 1000);
    (held.saturating_add(cost.memory_bytes) > limit)
        .then(|| Refusal::new(RefusalKind::BookedMemory, held, cost.memory_bytes, limit))
}
