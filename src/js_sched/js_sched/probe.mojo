# =============================================================================
# probe.mojo: a probe, a request pinned to one named worker, which the
# worker's cordon lets through (docs/design/placement.md, 6.7).
#
# The port of crates/js-sched/src/probe.rs: `ProbeHost`, `ProbeRefusal` and
# `admit_probe`.
#
# An operator who installs or updates a node's daemon proves it with one job
# on that node while the node stays cordoned for ordinary work. The job names
# the node (`Request.pin`). `admit_probe` is the rule that says whether it may
# run there. The rule: the worker is known and live, serving, cordoned by an
# operator without a drain, serves the probe's lease kind, satisfies its
# platform and is large enough for it. Anything else is refused by name
# (`ProbeRefusal`), at once. Room is not part of the rule.
#
# Differences from the Rust code:
# - `ProbeHost` holds its parts by value (Rust holds references): the cordon
#   as an `Optional[Cordon]`, the phase, the capacity after the
#   memory_schedulable_percent cut and the node's capabilities.
# - `admit_probe` returns the refusal as an `Optional[ProbeRefusal]` (empty
#   when the probe is admitted) where Rust returns `Result<(), ProbeRefusal>`.
# - `ProbeRefusal` is a struct with a tag and one field for each thing a
#   variant carries, as `js_sched.input.Event` is. The variant functions
#   (`ProbeRefusal.UnknownHost`, ...) are named as the Rust variants, and
#   `is_<variant>` tells the variant. A field a variant does not carry holds
#   its default. Its `Writable` writes the Rust `Display` sentence, word for
#   word (it is also the text of `Unservable.Probe`).
# - `Cordon` has no `Display` in the sentence: the three drain states are told
#   apart by `Cordon.Drained` and `Cordon.Paused`, as the Rust `match` does.
# =============================================================================

from js_caps import NodeCaps
from js_types.sched import LeaseKind, NodePhase, Resources, WorkerId

from .cordon import Cordon
from .input import Request, serves

comptime _UNKNOWN_HOST: UInt8 = 0
comptime _NOT_SERVING: UInt8 = 1
comptime _NOT_CORDONED: UInt8 = 2
comptime _DRAINING: UInt8 = 3
comptime _NO_DRIVER: UInt8 = 4
comptime _PLATFORM_MISMATCH: UInt8 = 5
comptime _TOO_LARGE: UInt8 = 6


@fieldwise_init
struct ProbeHost(Copyable, Movable):
    """What the engine placing a probe knows of the worker the probe names."""

    # The worker's cordon, if it has one.
    var cordon: Optional[Cordon]
    # The worker's phase.
    var phase: NodePhase
    # What placement may book on the worker: its capacity after the
    # memory_schedulable_percent cut.
    var capacity: Resources
    # What the worker offers.
    var caps: NodeCaps


struct ProbeRefusal(Copyable, Movable, Equatable, Writable):
    """Why a probe may not run on the worker it names. Each is final for that
    request: the probe is refused, not kept waiting."""

    var _tag: UInt8
    # The worker the probe names: every variant.
    var _host: WorkerId
    # Its phase: `NotServing`.
    var _phase: NodePhase
    # Its cordon: `Draining` (`Draining`, `Drained` or `Paused`).
    var _cordon: Cordon
    # The lease kind asked for: `NoDriver`.
    var _kind: LeaseKind
    # The requirements it does not meet, as the platform match words them:
    # `PlatformMismatch`.
    var _lacks: List[String]
    # What the probe asked for: `TooLarge`.
    var _asked: Resources

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var _host: WorkerId,
        var _phase: NodePhase,
        _cordon: Cordon,
        _kind: LeaseKind,
        var _lacks: List[String],
        var _asked: Resources,
    ):
        self._tag = _tag
        self._host = _host^
        self._phase = _phase^
        self._cordon = _cordon
        self._kind = _kind
        self._lacks = _lacks^
        self._asked = _asked^

    @staticmethod
    def UnknownHost(var host: WorkerId) -> Self:
        """No live worker has the name `host`."""
        return Self(
            _tag=_UNKNOWN_HOST,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=Cordon.Cordoned,
            _kind=LeaseKind.Action,
            _lacks=List[String](),
            _asked=Resources.default(),
        )

    @staticmethod
    def NotServing(var host: WorkerId, var phase: NodePhase) -> Self:
        """The worker is not serving: switching its session, quarantined,
        under memory pressure or draining by its own word. `phase` is its
        phase."""
        return Self(
            _tag=_NOT_SERVING,
            _host=host^,
            _phase=phase^,
            _cordon=Cordon.Cordoned,
            _kind=LeaseKind.Action,
            _lacks=List[String](),
            _asked=Resources.default(),
        )

    @staticmethod
    def NotCordoned(var host: WorkerId) -> Self:
        """The worker is not cordoned: it takes ordinary work, and a probe is
        only for a worker kept from it."""
        return Self(
            _tag=_NOT_CORDONED,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=Cordon.Cordoned,
            _kind=LeaseKind.Action,
            _lacks=List[String](),
            _asked=Resources.default(),
        )

    @staticmethod
    def Draining(var host: WorkerId, cordon: Cordon) -> Self:
        """The worker is being drained (or was): it is being emptied, and a
        probe would be new work on it. `cordon` is `Cordon.Draining`,
        `Cordon.Drained` or `Cordon.Paused`."""
        return Self(
            _tag=_DRAINING,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=cordon,
            _kind=LeaseKind.Action,
            _lacks=List[String](),
            _asked=Resources.default(),
        )

    @staticmethod
    def NoDriver(var host: WorkerId, kind: LeaseKind) -> Self:
        """The worker reports no driver that serves the probe's lease kind
        `kind`."""
        return Self(
            _tag=_NO_DRIVER,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=Cordon.Cordoned,
            _kind=kind,
            _lacks=List[String](),
            _asked=Resources.default(),
        )

    @staticmethod
    def PlatformMismatch(var host: WorkerId, var lacks: List[String]) -> Self:
        """The worker does not satisfy the probe's platform: `lacks` are the
        requirements it does not meet, as the platform match words them."""
        return Self(
            _tag=_PLATFORM_MISMATCH,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=Cordon.Cordoned,
            _kind=LeaseKind.Action,
            _lacks=lacks^,
            _asked=Resources.default(),
        )

    @staticmethod
    def TooLarge(var host: WorkerId, var asked: Resources) -> Self:
        """The worker's whole capacity, after the memory_schedulable_percent
        cut, is smaller than the probe's request `asked`."""
        return Self(
            _tag=_TOO_LARGE,
            _host=host^,
            _phase=NodePhase.Serving(),
            _cordon=Cordon.Cordoned,
            _kind=LeaseKind.Action,
            _lacks=List[String](),
            _asked=asked^,
        )

    def is_unknown_host(self) -> Bool:
        """Whether this is `UnknownHost`."""
        return self._tag == _UNKNOWN_HOST

    def is_not_serving(self) -> Bool:
        """Whether this is `NotServing`."""
        return self._tag == _NOT_SERVING

    def is_not_cordoned(self) -> Bool:
        """Whether this is `NotCordoned`."""
        return self._tag == _NOT_CORDONED

    def is_draining(self) -> Bool:
        """Whether this is `Draining`."""
        return self._tag == _DRAINING

    def is_no_driver(self) -> Bool:
        """Whether this is `NoDriver`."""
        return self._tag == _NO_DRIVER

    def is_platform_mismatch(self) -> Bool:
        """Whether this is `PlatformMismatch`."""
        return self._tag == _PLATFORM_MISMATCH

    def is_too_large(self) -> Bool:
        """Whether this is `TooLarge`."""
        return self._tag == _TOO_LARGE

    def host(self) -> WorkerId:
        """The worker the refused probe names."""
        return self._host.copy()

    def phase(self) -> NodePhase:
        """Its phase (`NotServing`; `Serving` for the other variants)."""
        return self._phase.copy()

    def cordon(self) -> Cordon:
        """Its cordon (`Draining`; `Cordon.Cordoned` for the other
        variants)."""
        return self._cordon

    def kind(self) -> LeaseKind:
        """The lease kind asked for (`NoDriver`; `Action` for the other
        variants)."""
        return self._kind

    def lacks(self) -> List[String]:
        """The requirements the worker does not meet (`PlatformMismatch`;
        empty for the other variants)."""
        return self._lacks.copy()

    def asked(self) -> Resources:
        """What the probe asked for (`TooLarge`; all zero for the other
        variants)."""
        return self._asked.copy()

    def code(self) -> StaticString:
        """The refusal as a constant code, for an answer on the wire."""
        if self._tag == _UNKNOWN_HOST:
            return "probe-host-unknown"
        elif self._tag == _NOT_SERVING:
            return "probe-host-not-serving"
        elif self._tag == _NOT_CORDONED:
            return "probe-host-not-cordoned"
        elif self._tag == _DRAINING:
            return "probe-host-draining"
        elif self._tag == _NO_DRIVER or self._tag == _PLATFORM_MISMATCH:
            return "probe-host-mismatch"
        return "probe-host-too-small"

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self._host == other._host
            and self._phase == other._phase
            and self._cordon == other._cordon
            and self._kind == other._kind
            and self._lacks == other._lacks
            and self._asked == other._asked
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence the Rust `Display` writes."""
        if self._tag == _UNKNOWN_HOST:
            writer.write("probe host ", self._host, " is not a live worker")
        elif self._tag == _NOT_SERVING:
            writer.write(
                "probe host ", self._host, " is not serving (", self._phase.name(), ")"
            )
        elif self._tag == _NOT_CORDONED:
            writer.write(
                "probe host ",
                self._host,
                " is not cordoned: a probe runs only on a worker kept from ordinary"
                " work",
            )
        elif self._tag == _DRAINING:
            var state = String("draining")
            if self._cordon == Cordon.Drained:
                state = String("drained")
            else:
                var deadline = self._cordon.deadline()
                if deadline and self._cordon == Cordon.Paused(deadline.value()):
                    state = String("draining (paused)")
            writer.write(
                "probe host ",
                self._host,
                " is ",
                state,
                ": a probe runs only on a worker cordoned without a drain",
            )
        elif self._tag == _NO_DRIVER:
            writer.write(
                "probe host ",
                self._host,
                " serves no lease of kind ",
                self._kind,
                ": that needs a driver among ",
                _join(self._kind.drivers()),
            )
        elif self._tag == _PLATFORM_MISMATCH:
            writer.write(
                "probe host ",
                self._host,
                " does not satisfy the probe's platform: it lacks ",
                _join(self._lacks),
            )
        else:
            writer.write(
                "probe host ",
                self._host,
                " is smaller than the probe's request (",
                self._asked.cpu_millis,
                " millicores, ",
                self._asked.memory_bytes,
                " bytes of memory, ",
                self._asked.gpus,
                " GPU(s), ",
                self._asked.vms,
                " VM slot(s), ",
                self._asked.disk_bytes,
                " bytes of disk)",
            )


def _join(items: List[String]) -> String:
    """`items` joined by a comma and a space."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out^


def admit_probe(
    host: WorkerId, known: Optional[ProbeHost], request: Request
) -> Optional[ProbeRefusal]:
    """Whether `request`, a probe naming `host`, may run there, given what the
    engine placing it knows of the worker (empty `known`: no live worker of that
    name). The checks, in order: known and live, serving, cordoned with a plain
    `Cordon.Cordoned`, serving the lease kind, satisfying the platform, and
    large enough (`Request.demand` within the capacity). The first that fails
    is the refusal; empty means the probe is admitted.

    It looks at no booking: a probe admitted here waits for room on the worker
    like any request, and the load predicate and the room checks of placement
    apply to it unchanged."""
    if not known:
        return Optional[ProbeRefusal](ProbeRefusal.UnknownHost(host.copy()))
    ref there = known.value()
    if not there.phase.is_serving():
        return Optional[ProbeRefusal](
            ProbeRefusal.NotServing(host.copy(), there.phase.copy())
        )
    if not there.cordon:
        return Optional[ProbeRefusal](ProbeRefusal.NotCordoned(host.copy()))
    if there.cordon.value() != Cordon.Cordoned:
        return Optional[ProbeRefusal](
            ProbeRefusal.Draining(host.copy(), there.cordon.value())
        )
    if not serves(there.caps, request.kind):
        return Optional[ProbeRefusal](ProbeRefusal.NoDriver(host.copy(), request.kind))
    if not request.needs.matches(there.caps):
        var lacks = List[String]()
        for unmet in request.needs.unmet(there.caps):
            lacks.append(String(unmet))
        return Optional[ProbeRefusal](
            ProbeRefusal.PlatformMismatch(host.copy(), lacks^)
        )
    if not there.capacity.fits(request.demand()):
        return Optional[ProbeRefusal](
            ProbeRefusal.TooLarge(host.copy(), request.resources.copy())
        )
    return Optional[ProbeRefusal]()
