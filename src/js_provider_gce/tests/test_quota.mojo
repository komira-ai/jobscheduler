# =============================================================================
# test_quota.mojo: which of a region's quota metrics a machine counts against.
#
# The port of the two unit tests of crates/js-provider-gce/src/quota.rs.
#
# The API these tests assume (js_provider_gce/quota.mojo):
#   cpu_rows() -> List[CpuRow]; CpuRow(prefix: String, standard: String,
#     preemptible: Optional[String]): the six rows of the Rust CPU_ROWS table.
#   gpu_rows() -> List[GpuRow]; GpuRow(name: String, standard: Optional[String],
#     preemptible: Optional[String]): the fourteen rows of GPU_ROWS.
#   RegionQuotas: Copyable; RegionQuotas.read(metrics: List[QuotaMetric]) ->
#     RegionQuotas (a limit beyond 32 bits is UInt32.MAX);
#     quota_for(self, machine: MachineTypeName, accelerator:
#       Optional[AcceleratorTypeName], kind: PurchaseKind) -> Optional[Quota]
# `Quota` and `QuotaLimit` are those of js_elastic.
#
# Catches: a row that reads another metric, standard and Spot read from one,
# a Spot machine that ignores the standard quota where it has no preemptible
# one, a zero preemptible limit that hides the standard limit, a number beyond
# 32 bits that wraps, and a quota stated for a type or accelerator no row
# knows.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Quota, QuotaLimit

from js_provider_gce.api import PurchaseKind
from js_provider_gce.model import AcceleratorTypeName, MachineTypeName, QuotaMetric
from js_provider_gce.quota import RegionQuotas, cpu_rows, gpu_rows


def _metric(name: String, limit: UInt64, usage: Optional[UInt64]) -> QuotaMetric:
    return QuotaMetric(metric=name, limit=limit, usage=usage)


def _limit(limit: UInt32, in_use: Optional[UInt32]) -> Optional[QuotaLimit]:
    return Optional[QuotaLimit](QuotaLimit(limit=limit, in_use=in_use))


def _number(name: String) -> UInt32:
    """A number of its own for each metric name in the tables: its bytes
    summed."""
    var sum = UInt32(0)
    for b in name.as_bytes():
        sum += UInt32(b)
    return sum


def _of(name: Optional[String]) -> Optional[QuotaLimit]:
    if not name:
        return Optional[QuotaLimit]()
    var number = _number(name.value())
    return _limit(number, Optional[UInt32](number // 2))


def _or(first: Optional[QuotaLimit], second: Optional[QuotaLimit]) -> Optional[QuotaLimit]:
    if first:
        return first.copy()
    return second.copy()


def _same(got: Optional[QuotaLimit], want: Optional[QuotaLimit], what: String) raises:
    assert_equal(Bool(got), Bool(want), what)
    if want:
        assert_true(got.value() == want.value(), what + ": " + String(got.value()))


def _vcpus(quota: Optional[Quota]) -> Optional[QuotaLimit]:
    if quota:
        return quota.value().vcpus.copy()
    return Optional[QuotaLimit]()


def _accelerators(quota: Optional[Quota]) -> Optional[QuotaLimit]:
    if quota:
        return quota.value().accelerators.copy()
    return Optional[QuotaLimit]()


def test_each_row_reads_its_own_metrics() raises:
    """In a region that lists every metric of the two tables with a number of
    its own, each vCPU row is reached by a type that starts with its prefix and
    each GPU row by its accelerator name; the standard offer reads the standard
    metric, the Spot offer the preemptible one or the standard one where the
    row has none, and a row with no standard metric states none on demand."""
    assert_equal(len(cpu_rows()), 6)
    assert_equal(len(gpu_rows()), 14)
    var metrics = List[QuotaMetric]()
    for row in cpu_rows():
        var number = UInt64(_number(row.standard))
        metrics.append(_metric(row.standard, number, Optional[UInt64](number // 2)))
        if row.preemptible:
            var spot = UInt64(_number(row.preemptible.value()))
            metrics.append(_metric(row.preemptible.value(), spot, Optional[UInt64](spot // 2)))
    for row in gpu_rows():
        if row.standard:
            var number = UInt64(_number(row.standard.value()))
            metrics.append(_metric(row.standard.value(), number, Optional[UInt64](number // 2)))
        if row.preemptible:
            var spot = UInt64(_number(row.preemptible.value()))
            metrics.append(_metric(row.preemptible.value(), spot, Optional[UInt64](spot // 2)))
    var quotas = RegionQuotas.read(metrics)
    for row in cpu_rows():
        var machine = MachineTypeName(row.prefix + "standard-9")
        var none = Optional[AcceleratorTypeName]()
        var on_demand = _vcpus(quotas.quota_for(machine, none, PurchaseKind.OnDemand))
        _same(on_demand, _of(Optional[String](row.standard)), row.prefix)
        var spot = _vcpus(quotas.quota_for(machine, none, PurchaseKind.Spot))
        _same(spot, _or(_of(row.preemptible), _of(Optional[String](row.standard))), row.prefix)
    var machine = MachineTypeName("q9-sample")
    for row in gpu_rows():
        var accelerator = Optional[AcceleratorTypeName](AcceleratorTypeName(row.name))
        var on_demand = _accelerators(quotas.quota_for(machine, accelerator, PurchaseKind.OnDemand))
        _same(on_demand, _of(row.standard), row.name)
        var spot = _accelerators(quotas.quota_for(machine, accelerator, PurchaseKind.Spot))
        _same(spot, _or(_of(row.preemptible), _of(row.standard)), row.name)


def test_spot_falls_back_to_the_standard_quota_where_it_has_none() raises:
    """A preemptible limit of zero beside a standard metric states the standard
    one, a preemptible limit of zero with no standard metric states the zero; a
    type and an accelerator no row knows, or a region with no such metric,
    state no quota; and a number beyond 32 bits is the largest that fits."""
    var metrics = List[QuotaMetric]()
    metrics.append(_metric("CPUS", UInt64(24), Optional[UInt64](UInt64(5))))
    metrics.append(_metric("PREEMPTIBLE_CPUS", UInt64(0), Optional[UInt64](UInt64(0))))
    metrics.append(_metric("PREEMPTIBLE_NVIDIA_B200_GPUS", UInt64(0), Optional[UInt64]()))
    metrics.append(_metric("NVIDIA_T4_GPUS", UInt64(1) << 40, Optional[UInt64](UInt64(1) << 33)))
    var quotas = RegionQuotas.read(metrics)
    var n1 = MachineTypeName("n1-standard-8")
    var a4 = MachineTypeName("a4-highgpu-8g")
    var b200 = Optional[AcceleratorTypeName](AcceleratorTypeName("nvidia-b200"))
    var t4 = Optional[AcceleratorTypeName](AcceleratorTypeName("nvidia-tesla-t4"))

    var first = quotas.quota_for(n1, t4, PurchaseKind.Spot)
    assert_true(Bool(first))
    _same(first.value().vcpus.copy(), _limit(UInt32(24), Optional[UInt32](UInt32(5))), "standard vCPUs on Spot")
    _same(
        first.value().accelerators.copy(),
        _limit(UInt32.MAX, Optional[UInt32](UInt32.MAX)),
        "T4 numbers beyond 32 bits",
    )

    var second = quotas.quota_for(a4, b200, PurchaseKind.Spot)
    assert_true(Bool(second))
    assert_false(Bool(second.value().vcpus))
    _same(second.value().accelerators.copy(), _limit(UInt32(0), Optional[UInt32]()), "the zero is stated")

    assert_false(Bool(quotas.quota_for(a4, b200, PurchaseKind.OnDemand)))
    var unknown = Optional[AcceleratorTypeName](AcceleratorTypeName("nvidia-sample"))
    var z9 = MachineTypeName("z9-standard-8")
    assert_false(Bool(quotas.quota_for(z9, unknown, PurchaseKind.OnDemand)))
    assert_false(Bool(quotas.quota_for(z9, Optional[AcceleratorTypeName](), PurchaseKind.Spot)))
    var empty = RegionQuotas.read(List[QuotaMetric]())
    assert_false(Bool(empty.quota_for(n1, t4, PurchaseKind.OnDemand)))
    assert_false(Bool(empty.quota_for(n1, t4, PurchaseKind.Spot)))


def main() raises:
    test_each_row_reads_its_own_metrics()
    test_spot_falls_back_to_the_standard_quota_where_it_has_none()
    print("test_quota: PASS")
