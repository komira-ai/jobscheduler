# =============================================================================
# quota.mojo: which running-vCPU quota an instance type counts against. EC2
# states its on-demand and spot limits in vCPUs per group of instance families
# (the EC2 instance type quotas); the group is chosen from the start of the
# family's name. The number read is information only: it never removes, delays
# or marks an offer.
#
# The port of `quota.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from .model import InstanceType


@fieldwise_init
struct QuotaFamily(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """A group of instance families that one quota counts."""

    var _v: Int

    # A, C, D, H, I, M, R, T and Z.
    comptime Standard = QuotaFamily(_v=0)
    # DL.
    comptime Dl = QuotaFamily(_v=1)
    # F.
    comptime F = QuotaFamily(_v=2)
    # G and VT.
    comptime GAndVt = QuotaFamily(_v=3)
    # HPC.
    comptime Hpc = QuotaFamily(_v=4)
    # High Memory (U).
    comptime HighMemory = QuotaFamily(_v=5)
    # Inf.
    comptime Inf = QuotaFamily(_v=6)
    # P.
    comptime P = QuotaFamily(_v=7)
    # Trn.
    comptime Trn = QuotaFamily(_v=8)
    # X.
    comptime X = QuotaFamily(_v=9)

    def name(self) -> String:
        """The name of the group."""
        var names: List[String] = ["Standard", "Dl", "F", "GAndVt", "Hpc", "HighMemory", "Inf", "P", "Trn", "X"]
        return names[self._v]

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the group."""
        writer.write(self.name())


@fieldwise_init
struct QuotaRow(Copyable, Movable):
    """One row of the table: a family-name prefix and the group it counts
    in."""

    # The prefix of the family's name.
    var prefix: String
    # The group.
    var family: QuotaFamily


def quota_rows() -> List[QuotaRow]:
    """The table of the groups, 19 rows. Standard is the quotas "Running
    On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances" and "All
    Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests" (`i` also
    starts `im4gn` and `is4gen`); each other group has the quotas named after
    it. G and VT share one quota."""
    var rows = List[QuotaRow]()
    for prefix in ["a", "c", "d", "h", "i", "m", "r", "t", "z"]:
        rows.append(QuotaRow(String(prefix), QuotaFamily.Standard))
    rows.append(QuotaRow("dl", QuotaFamily.Dl))
    rows.append(QuotaRow("f", QuotaFamily.F))
    rows.append(QuotaRow("g", QuotaFamily.GAndVt))
    rows.append(QuotaRow("vt", QuotaFamily.GAndVt))
    rows.append(QuotaRow("hpc", QuotaFamily.Hpc))
    rows.append(QuotaRow("u", QuotaFamily.HighMemory))
    rows.append(QuotaRow("inf", QuotaFamily.Inf))
    rows.append(QuotaRow("p", QuotaFamily.P))
    rows.append(QuotaRow("trn", QuotaFamily.Trn))
    rows.append(QuotaRow("x", QuotaFamily.X))
    return rows^


def quota_family(instance_type: InstanceType) -> Optional[QuotaFamily]:
    """The group `instance_type` counts against: that of the longest prefix
    of its family's name in the table; None when no row starts it."""
    var family = instance_type.family()
    var best = Optional[QuotaFamily]()
    var best_len = 0
    for row in quota_rows():
        if family.startswith(row.prefix) and row.prefix.byte_length() > best_len:
            best = Optional[QuotaFamily](row.family)
            best_len = row.prefix.byte_length()
    return best
