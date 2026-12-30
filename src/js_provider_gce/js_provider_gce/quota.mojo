# =============================================================================
# quota.mojo: which of a region's quota metrics a machine counts against, read
# from `regions.get`.
#
# The port of `quota.rs` of the Rust crate js-provider-gce. Compute Engine
# limits the vCPUs of a machine series and, separately, the GPUs of each GPU
# model, with the standard and the preemptible (Spot) limits as separate
# metrics. The numbers are information only: they never remove, delay or mark
# an offer.
#
# A Spot machine counts against the preemptible metric where the project has
# preemptible quota, and against the standard metric where it has none: a Spot
# offer states the preemptible metric when the region lists it with a limit
# above zero, or when there is no standard metric to state, and the standard
# one otherwise.
# =============================================================================

from js_elastic import Quota, QuotaLimit
from js_types import NVIDIA_B200

from .api import PurchaseKind
from .model import AcceleratorTypeName, MachineTypeName, QuotaMetric


@fieldwise_init
struct CpuRow(Copyable, Movable):
    """One row of the vCPU table: a machine type name prefix, its standard
    metric and its preemptible one."""

    # The prefix of the machine type's name.
    var prefix: String
    # The standard metric.
    var standard: String
    # The preemptible metric, when the region has one.
    var preemptible: Optional[String]


def cpu_rows() -> List[CpuRow]:
    """The vCPU metrics, in table order. A series with no row (the newer
    series, limited per VM family through Cloud Quotas rather than a
    `regions.get` metric, and the GPU series A3, A4, G2 and G4, which only need
    the required GPU quotas) states no vCPU limit."""
    var rows = List[CpuRow]()
    # E2 and N1 share a CPU quota pool.
    rows.append(CpuRow(String("e2-"), String("CPUS"), Optional[String](String("PREEMPTIBLE_CPUS"))))
    rows.append(CpuRow(String("n1-"), String("CPUS"), Optional[String](String("PREEMPTIBLE_CPUS"))))
    # The others have a pool of their own and no preemptible metric.
    rows.append(CpuRow(String("n2-"), String("N2_CPUS"), Optional[String]()))
    rows.append(CpuRow(String("c2-"), String("C2_CPUS"), Optional[String]()))
    rows.append(CpuRow(String("t2d-"), String("T2D_CPUS"), Optional[String]()))
    rows.append(CpuRow(String("m3-"), String("M3_CPUS"), Optional[String]()))
    return rows^


@fieldwise_init
struct GpuRow(Copyable, Movable):
    """One row of the GPU table: an accelerator type name, its standard metric
    and its preemptible one, as the GPU quota table of resource usage and
    quotas names them."""

    # The accelerator type's name.
    var name: String
    # The standard metric; none where the table names none.
    var standard: Optional[String]
    # The preemptible metric; none where the table names none.
    var preemptible: Optional[String]


def _gpu(mut rows: List[GpuRow], name: String, standard: StaticString, preemptible: StaticString):
    """Adds a row; an empty `standard` or `preemptible` is no metric."""
    var std = Optional[String]()
    if standard.byte_length() > 0:
        std = Optional[String](String(standard))
    var pre = Optional[String]()
    if preemptible.byte_length() > 0:
        pre = Optional[String](String(preemptible))
    rows.append(GpuRow(name, std^, pre^))


def gpu_rows() -> List[GpuRow]:
    """The GPU metrics, in table order. A row has no standard metric for the
    GPUs with no standard quota (A3 Ultra, A4) and those whose standard quota
    the table names only as a Cloud Quotas GPU family (H100, H100 Mega, L4, RTX
    PRO 6000), which `regions.get` does not list under that name; the P4 has no
    preemptible metric."""
    var rows = List[GpuRow]()
    _gpu(rows, "nvidia-tesla-a100", "NVIDIA_A100_GPUS", "PREEMPTIBLE_NVIDIA_A100_GPUS")
    _gpu(rows, "nvidia-a100-80gb", "NVIDIA_A100_80GB_GPUS", "PREEMPTIBLE_NVIDIA_A100_80GB_GPUS")
    _gpu(rows, "nvidia-h100-80gb", "", "PREEMPTIBLE_NVIDIA_H100_GPUS")
    _gpu(rows, "nvidia-h100-mega-80gb", "", "PREEMPTIBLE_NVIDIA_H100_MEGA_GPUS")
    _gpu(rows, "nvidia-h200-141gb", "", "PREEMPTIBLE_NVIDIA_H200_GPUS")
    _gpu(rows, String(NVIDIA_B200), "", "PREEMPTIBLE_NVIDIA_B200_GPUS")
    _gpu(rows, "nvidia-l4", "", "PREEMPTIBLE_NVIDIA_L4_GPUS")
    _gpu(rows, "nvidia-l4-vws", "NVIDIA_L4_VWS_GPUS", "PREEMPTIBLE_NVIDIA_L4_VWS_GPUS")
    _gpu(rows, "nvidia-rtx-pro-6000", "", "PREEMPTIBLE_NVIDIA_RTX_PRO_6000_GPUS")
    _gpu(rows, "nvidia-rtx-pro-6000-vws", "NVIDIA_RTX_PRO_6000_VWS_GPUS", "PREEMPTIBLE_NVIDIA_RTX_PRO_6000_VWS_GPUS")
    _gpu(rows, "nvidia-tesla-t4", "NVIDIA_T4_GPUS", "PREEMPTIBLE_NVIDIA_T4_GPUS")
    _gpu(rows, "nvidia-tesla-t4-vws", "NVIDIA_T4_VWS_GPUS", "PREEMPTIBLE_NVIDIA_T4_VWS_GPUS")
    _gpu(rows, "nvidia-tesla-v100", "NVIDIA_V100_GPUS", "PREEMPTIBLE_NVIDIA_V100_GPUS")
    _gpu(rows, "nvidia-tesla-p4", "NVIDIA_P4_GPUS", "")
    return rows^


def _fit(value: UInt64) -> UInt32:
    """`value`, or the largest number that fits 32 bits."""
    if value > UInt64(UInt32.MAX):
        return UInt32.MAX
    return UInt32(value)


@fieldwise_init
struct _Metric(Copyable, Movable):
    var name: String
    var limit: QuotaLimit


struct RegionQuotas(Copyable, Movable):
    """The quotas of one region, by metric."""

    var _metrics: List[_Metric]

    def __init__(out self):
        self._metrics = List[_Metric]()

    @staticmethod
    def read(metrics: List[QuotaMetric]) -> Self:
        """The quotas of `metrics` (`regions.get` lists each metric once; a
        metric listed twice keeps its last entry). A number beyond 32 bits is
        read as the largest that fits: it is information, and no limit is that
        large."""
        var table = Self()
        for metric in metrics:
            var in_use = Optional[UInt32]()
            if metric.usage:
                in_use = Optional[UInt32](_fit(metric.usage.value()))
            var limit = QuotaLimit(limit=_fit(metric.limit), in_use=in_use)
            var found = False
            for i in range(len(table._metrics)):
                if table._metrics[i].name == metric.metric:
                    table._metrics[i].limit = limit.copy()
                    found = True
                    break
            if not found:
                table._metrics.append(_Metric(metric.metric, limit^))
        return table^

    def _get(self, metric: Optional[String]) -> Optional[QuotaLimit]:
        if not metric:
            return Optional[QuotaLimit]()
        for entry in self._metrics:
            if entry.name == metric.value():
                return Optional[QuotaLimit](entry.limit.copy())
        return Optional[QuotaLimit]()

    def _limit(
        self, standard: Optional[String], preemptible: Optional[String], kind: PurchaseKind
    ) -> Optional[QuotaLimit]:
        """The limit of the standard or the preemptible metric that a machine
        bought as `kind` counts against."""
        var standard_limit = self._get(standard)
        if kind == PurchaseKind.OnDemand:
            return standard_limit^
        var spot = self._get(preemptible)
        if not spot:
            return standard_limit^
        if spot.value().limit == 0 and standard_limit:
            return standard_limit^
        return spot^

    def quota_for(
        self, machine: MachineTypeName, accelerator: Optional[AcceleratorTypeName], kind: PurchaseKind
    ) -> Optional[Quota]:
        """The quota a machine of the type `machine` with `accelerator` bought
        as `kind` counts against: its series' vCPUs and its accelerator's
        GPUs. None when the region lists neither."""
        var vcpus = Optional[QuotaLimit]()
        for row in cpu_rows():
            if machine.as_str().startswith(row.prefix):
                vcpus = self._limit(Optional[String](row.standard), row.preemptible, kind)
                break
        var accelerators = Optional[QuotaLimit]()
        if accelerator:
            for row in gpu_rows():
                if row.name == accelerator.value().as_str():
                    accelerators = self._limit(row.standard, row.preemptible, kind)
                    break
        if not vcpus and not accelerators:
            return Optional[Quota]()
        return Optional[Quota](Quota(vcpus=vcpus^, accelerators=accelerators^))
