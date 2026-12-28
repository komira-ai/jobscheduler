# =============================================================================
# lease.mojo: lease identifiers and lease kinds.
#
# The port of `js_types::sched::lease` (crates/js-types/src/sched/lease.rs).
#
# `LeaseId` here is the scheduler's own id, not the root's `ids.LeaseId`: the
# two have different fields and print differently (`1.9` here, `1-9` there).
# The Rust `From` conversions are the methods `LeaseId.from_root` and
# `LeaseId.to_root`. The Rust `LeaseKind::ALL` constant is the static method
# `LeaseKind.all()`.
# =============================================================================

from ..ids import LeaseId as RootLeaseId


@fieldwise_init
struct LeaseId(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """Identifies one lease: one grant of capacity to run an action.

    `term` is the consensus term of the leader that granted the lease and
    `seq` counts grants within that term. Leases order by `(term, seq)`: every
    lease granted by a later leader is newer than every lease granted by an
    earlier one, whatever their `seq`. A worker uses this order to tell a stale
    grant from a current one.

    Not the crate root's `LeaseId`: the two have different fields and print
    differently (`1.9` here, `1-9` there). They stay apart until the scheduler
    moves into this repository, when a later change makes them one type."""

    # The term of the leader that granted the lease.
    var term: UInt64
    # The grant's sequence number within `term`.
    var seq: UInt64

    @staticmethod
    def new(term: UInt64, seq: UInt64) -> Self:
        """Builds a lease id."""
        return Self(term=term, seq=seq)

    @staticmethod
    def from_root(lease: RootLeaseId) -> Self:
        """The scheduler's id for the root's `lease`; nothing is lost."""
        return Self(term=lease.term(), seq=lease.sequence())

    def to_root(self) -> RootLeaseId:
        """The root's id (the `term-seq` form the wire, the API and the logs
        use) for this one; nothing is lost."""
        return RootLeaseId.new(self.term, self.seq)

    def __eq__(self, other: Self) -> Bool:
        return self.term == other.term and self.seq == other.seq

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.term != other.term:
            return self.term < other.term
        return self.seq < other.seq

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<term>.<seq>`."""
        writer.write(self.term, ".", self.seq)


@fieldwise_init
struct LeaseKind(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """What a lease takes on its worker, named by the platform property that
    carries an action's lease kind.

    Placement gives a lease only to a worker whose node report lists a driver
    that serves its kind (`LeaseKind.drivers`)."""

    var _v: UInt8

    # A share of a machine: the cores, memory and GPUs its request books. The
    # default.
    comptime Action = LeaseKind(_v=0)
    # The whole machine: every core, byte and GPU of the worker, with no other
    # lease beside it.
    comptime WholeMachine = LeaseKind(_v=1)
    # A guest VM of its own: its CPUs and memory booked in full, plus one of
    # the worker's VM slots (`Resources.vms`). The job service places a job
    # that runs in a VM (`runtime = vm`) as this kind, on a worker that
    # reports the `vm` driver, a free VM slot and the job's guest image.
    comptime Vm = LeaseKind(_v=2)

    @staticmethod
    def default() -> Self:
        """The default kind, `Action`."""
        return Self.Action

    @staticmethod
    def all() -> List[Self]:
        """Every kind, in order."""
        var out = List[Self]()
        out.append(Self.Action)
        out.append(Self.WholeMachine)
        out.append(Self.Vm)
        return out^

    def name(self) -> StaticString:
        """Its name, as the lease-kind platform property and the worker
        protocol's `Start.kind` spell it."""
        if self == Self.Action:
            return "action"
        elif self == Self.WholeMachine:
            return "whole_machine"
        return "vm"

    @staticmethod
    def from_name(name: String) -> Optional[Self]:
        """The kind named `name`, if any."""
        for kind in Self.all():
            if String(kind.name()) == name:
                return Optional[Self](kind)
        return Optional[Self]()

    def drivers(self) -> List[String]:
        """The node report `drivers` values that serve this kind. `local` is
        the worker daemon's test-only runtime, which runs actions as child
        processes."""
        var out = List[String]()
        if self == Self.Action:
            out.append("container")
            out.append("native")
            out.append("fake")
            out.append("local")
        elif self == Self.WholeMachine:
            out.append("native-whole-machine")
        else:
            out.append("vm")
        return out^

    def served_by(self, driver: String) -> Bool:
        """Whether a worker that reports driver `driver` serves this kind."""
        for d in self.drivers():
            if d == driver:
                return True
        return False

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
        """Writes the kind's name."""
        writer.write(self.name())
