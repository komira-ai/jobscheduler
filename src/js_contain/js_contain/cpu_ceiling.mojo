# =============================================================================
# cpu_ceiling.mojo: the `cpu.max` text of an operator's CPU ceiling.
#
# The port of `cpu_max` of `crates/js-contain/src/cpu_ceiling.rs`, and of the
# one line of `crates/js-agent/src/crun/make.rs` that turns the operator's
# `--cpu-ceiling` and a run's booked CPU into the thousandths of a core the
# lease is held to (`ceiling_millis`). The ceiling itself (`CpuCeiling`) is
# the port of `js_types` in `src/js_types`.
#
# A lease's CPU booking is what placement packs a host by and what the lease is
# guaranteed: its `cpu.weight` keeps that guarantee when the host is busier
# than planned, and nothing holds a job below what it needs. With no ceiling
# (the default) a job also uses every core no other job wants. A ceiling, when
# the operator sets one, is a `cpu.max` of the booking times the multiple.
#
# Differences from the Rust: `cpu_max_us` gives the quota as a number as well
# as the text, so the lease cgroup can write it through komira's typed
# `write_cpu_max`. The arithmetic is the same (a saturating multiply in
# `UInt64`).
# =============================================================================

from js_types import CpuCeiling

# The CFS period of `cpu.max`, in microseconds: the kernel's default.
comptime CPU_PERIOD: UInt64 = 100_000
# The least quota the kernel takes, in microseconds.
comptime CPU_QUOTA_FLOOR: UInt64 = 1000


def cpu_quota_us(cpu_millis: UInt64) -> Optional[UInt64]:
    """The quota, in microseconds per `CPU_PERIOD`, of a ceiling of
    `cpu_millis` thousandths of a core: the cores as a quota per 100 ms period
    (1.5 cores is 150000), never below the kernel's least quota. Nothing for
    0. A product that would pass `UInt64.MAX` is `UInt64.MAX`."""
    if cpu_millis == 0:
        return None
    var per_milli = CPU_PERIOD // 1000
    var quota = UInt64.MAX
    if cpu_millis <= UInt64.MAX // per_milli:
        quota = cpu_millis * per_milli
    if quota < CPU_QUOTA_FLOOR:
        quota = CPU_QUOTA_FLOOR
    return Optional[UInt64](quota)


def cpu_max(cpu_millis: UInt64) -> Optional[String]:
    """The `cpu.max` text of a ceiling of `cpu_millis` thousandths of a core
    (`<quota> 100000`: 1500 is `150000 100000`, 1 is `1000 100000`). Nothing
    for 0."""
    var quota = cpu_quota_us(cpu_millis)
    if not quota:
        return None
    return Optional[String](String(quota.value()) + " " + String(CPU_PERIOD))


def ceiling_millis(ceiling: Optional[CpuCeiling], cpu_millis: UInt64) -> UInt64:
    """The thousandths of a core a run that booked `cpu_millis` is held to
    under the operator's `ceiling`: the booking times the multiple, rounded up.
    0 (no `cpu.max` is written) for no ceiling, and for a booking of 0."""
    if not ceiling:
        return 0
    var held = ceiling.value().millis_of(cpu_millis)
    if held:
        return held.value()
    return 0
