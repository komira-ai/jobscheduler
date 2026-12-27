# =============================================================================
# admission/horizon.mojo: the predicate over the horizon: the flat rule's two
# inequalities evaluated at each minute ahead, on the worker's predicted load
# curve.
#
# The port of crates/js-sched/src/admission/horizon.rs. `cpu_left`,
# `mem_left`, `new_charge`, `refusal` and `flat_memory_refusal`,
# crate-private in Rust, are public here: Mojo has no crate privacy.
#
# Departures from Rust, none of them in behaviour:
#   - The tuples of the signatures are named arguments: `(measured, before)`
#     are two numbers and `(cpu_judged, memory_judged)` two flags; the pair a
#     charge is returned as is a `Charge`.
#   - `Option<&Profile>` is an `Optional[Profile]` passed as is (the profile
#     is not copied), and `Result` of the refusal is an `Optional[Refusal]`
#     (empty: the lease fits).
#
# For `tau` in `0..=HORIZON`, and once more at the `H+` slot, with `F` the
# covered leases' charge and `U` the uncovered leases' charge at that slot:
#
#     CPU:    F(tau) + U(tau) + V_cpu + c_new(tau)             <= C_cpu * (1 + s_cpu)
#             F(0) + U(0) = max(measured, max(before, F_c) + U_seen(0)) + U_unseen(0)
#             F_c = f * sum p(covered flat) + sum c(covered by curve)
#     memory: max(sum R(tau, all), working_set + sum R(tau, uncovered)) + V_mem + R_new(tau)
#                                                              <= C_mem * (1 + s_mem)
#
# Memory is checked at `tau = 0` alone: every term of its left side falls (or
# stays) as `tau` grows, since a lease is charged the remaining maximum of its
# curve, which never rises with the minute, or a flat figure, or nothing after
# its expected life.
#
# `U_seen` is the charge of the uncovered leases that were on the ledger when
# the newest reading was taken in: they ran for part of its window at most, so
# some of what they used is in the measurement. They are added in full to
# `before`, the cores of the window ahead of the newest, which holds none of
# it, and the result is raised to the measurement rather than added to it.
# `U_unseen` is the charge of the leases placed after that reading, which no
# reading holds any of.
#
# The measurement enters at `tau = 0` only, and only raises the figure. At
# every later slot only the curves count. With no lease charged over time the
# slot-0 inequalities are the flat rule's, and every later slot reads the same
# figures or less, so the result is the flat rule's.
#
# On a worker whose CPU the caller judges the CPU inequality is not evaluated
# at any slot; memory is. On a worker whose memory the caller judges the
# memory inequality at minute 0 is not evaluated either (nor is the flat
# guard in the ledger's admission).
#
# One further guard, on by default (`d` = 0, see `flat_memory_refusal`): the
# sum of the *flat* memory costs of every lease on the worker (cold and
# demoted ones included), with the new lease's, must stay within
# `(1 + d) * C_mem`, whatever way the new lease is charged. It bounds what a
# memory misfit shared by many keys can do, which the curves cannot see, and
# what a lease charged flat (a retry up the memory ladder, a cold key) adds
# beside leases charged by curve.
# =============================================================================

from js_types.sched import Resources
from js_types.sched.usage import LeaseCost

from ..load import Charge
from ..refusal import Refusal, RefusalKind
from .config import LoadConfig, scale
from .profile import PROFILE_SLOTS, Profile
from .totals import Left, Totals


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b <= UInt64.MAX - a:
        return a + b
    return UInt64.MAX


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    if a >= b:
        return a - b
    return 0


def cpu_left(
    t: Totals, slot: Int, measured: UInt64, before: UInt64, cfg: LoadConfig
) -> UInt64:
    """The CPU a worker is charged `slot` minutes ahead, before a new lease:
    the covered leases, the uncovered, and the VMs' booked cores. `measured`
    and `before` are the measurement and the window before the newest
    (`Left.before`).

    At slot 0 the covered leases are raised to the measurement. The uncovered
    leases the newest reading has seen (placed before it was taken in) ran
    part of its window at most, so some of their use is in the measurement and
    none is in the window before: they are added in full to the larger of that
    window and the covered charge, and the result is raised to the
    measurement. Only the leases placed after the newest reading are added to
    the measurement itself. So a rise in the newest window is taken to be the
    seen leases' own use, up to their predictions, and is not counted a second
    time.
    """
    var covered = t.cpu_covered_at(slot, cfg)
    var uncovered = t.cpu_uncovered_at(slot)
    var charged: UInt64
    if slot == 0:
        var unseen = t.cpu_unseen_at(slot)
        var seen = _sat_sub(uncovered, unseen)
        charged = _sat_add(
            max(_sat_add(max(covered, before), seen), measured), unseen
        )
    else:
        charged = _sat_add(covered, uncovered)
    return _sat_add(charged, t.vm_cpu)


def mem_left(t: Totals, slot: Int, working_set: UInt64) -> UInt64:
    """The memory a worker is charged `slot` minutes ahead, before a new
    lease."""
    return _sat_add(
        max(
            t.mem_all_at(slot),
            _sat_add(working_set, t.mem_uncovered_at(slot)),
        ),
        t.vm_mem,
    )


def new_charge(
    cost: LeaseCost,
    profile: Optional[Profile],
    left: Left,
    capacity: Resources,
    slot: Int,
) -> Charge:
    """What a new lease of `cost` (already clamped to `capacity`), charged
    over time as `profile` says, is charged `slot` minutes ahead on a worker
    charged as `left`, as millicores and bytes: its curve's figure at the
    slot, clamped to the worker; the flat charge at every slot where the lease
    is charged flat, and on a worker charged by prediction alone, where the
    least cores a lease is charged there apply."""
    if Bool(profile) and not left.fallback:
        return Charge(
            cpu_millis=min(profile.value().new_cpu(slot), capacity.cpu_millis),
            memory_bytes=min(
                profile.value().new_mem(slot), capacity.memory_bytes
            ),
        )
    return Charge(
        cpu_millis=left.charged_cpu(cost), memory_bytes=cost.memory_bytes
    )


def refusal(
    t: Totals,
    cost: LeaseCost,
    profile: Optional[Profile],
    left: Left,
    capacity: Resources,
    cfg: LoadConfig,
    cpu_judged: Bool,
    memory_judged: Bool,
) -> Optional[Refusal]:
    """Why a lease of `cost`, charged over time as `profile` says (flat when
    empty), does not fit a worker of `capacity` charged as `left`, or empty if
    it fits at every slot. CPU is judged first (not at all when `cpu_judged`),
    then memory (not at all when `memory_judged`). The flat-memory guard is
    `flat_memory_refusal`."""
    var cpu_limit = cfg.cpu_limit(capacity)
    var mem_limit = cfg.mem_limit(capacity)
    var new_mem = new_charge(cost, profile, left, capacity, 0).memory_bytes
    # On a worker whose CPU the caller judges no slot of the curve is tested
    # here.
    var slots = 0 if cpu_judged else PROFILE_SLOTS
    for slot in range(slots):
        var at = cpu_left(t, slot, left.measured, left.before, cfg)
        var new_cpu = new_charge(cost, profile, left, capacity, slot).cpu_millis
        if _sat_add(at, new_cpu) > cpu_limit:
            var r = Refusal.of(RefusalKind.Cpu, at, new_cpu, cpu_limit)
            # Only a host charged by measurement is judged over the horizon.
            return Optional[Refusal](
                r.measured(Optional[UInt64](left.measured))
            )
    # Memory is checked at minute 0 alone: a charge by curve is the remaining
    # maximum from the minute on, which never rises with the minute, a flat
    # charge is the same at every minute, and a charge that ends with the
    # lease's life only falls, so the sum at any later minute is no more than
    # at minute 0 (the measurement enters at 0 too). On a worker whose memory
    # the caller judges it is not tested here.
    var mem_at = mem_left(t, 0, left.working_set)
    if not memory_judged and _sat_add(mem_at, new_mem) > mem_limit:
        return Optional[Refusal](
            Refusal.of(RefusalKind.PredictedMemory, mem_at, new_mem, mem_limit)
        )
    return Optional[Refusal]()


def flat_memory_refusal(
    t: Totals, cost: LeaseCost, capacity: Resources, cfg: LoadConfig
) -> Optional[Refusal]:
    """Why the flat-memory guard refuses a lease of `cost` (already clamped to
    `capacity`): the flat memory costs of every lease on the worker, cold and
    demoted ones included, and the VMs' booked memory, with the new lease's,
    are above `(1 + d) * C_mem`. It holds for every action lease, charged by
    curve or flat, on a worker charged by measurement or by prediction alone;
    empty when the guard is off. A VM is judged by the same sum, with its
    booked memory as its cost, besides the booked-capacity rule it keeps.
    Whole-machine leases are never judged, and an action or a VM at the whole
    host's memory runs on a worker with no lease, so it passes on its own
    cost."""
    if not cfg.flat_memory_slack_permille:
        return Optional[Refusal]()
    var d = cfg.flat_memory_slack_permille.value()
    var held = _sat_add(t.mem_all(), t.vm_mem)
    var limit = scale(capacity.memory_bytes, 1000 + UInt64(d), 1000)
    if _sat_add(held, cost.memory_bytes) > limit:
        return Optional[Refusal](
            Refusal.of(RefusalKind.BookedMemory, held, cost.memory_bytes, limit)
        )
    return Optional[Refusal]()
