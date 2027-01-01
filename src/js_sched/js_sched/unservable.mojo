# =============================================================================
# unservable.mojo: why no live worker can run a queued request, as a value.
#
# The port of crates/js-sched/src/unservable.rs: `Unservable`. The scheduler's
# `unservable` and the whole-host state carry one. An embedder can match on
# its variants to count or group waiting work by cause. Its text is the
# sentence callers are told: show that to people, and match on the variant for
# anything else.
#
# Every variant but `Cordoned` and `Probe` is a reason the request is refused
# for if it lasts the unservable wait. `Cordoned` is temporary by intent: the
# work waits for the cordon to end and is never refused for it. `Probe` is
# refused at once.
#
# Differences from the Rust code:
# - `Unservable` is a struct with a tag and one field for each thing a variant
#   carries, as `js_sched.probe.ProbeRefusal` is. The variant functions
#   (`Unservable.NoDriver(live, kind)`, ...) are named as the Rust variants and
#   `is_<variant>` tells the variant; a field a variant does not carry holds
#   its default. Equality is structural over the tag and every field, the
#   `lacks` and `workers` lists in order. Rust's `#[non_exhaustive]` has no
#   counterpart.
# - Rust's `Vec<(WorkerId, NodePhase)>` of `Cordoned` is a `List[HeldWorker]`,
#   `HeldWorker` being the pair as a struct.
# - Counts are `Int` where Rust has `usize`.
# - `Writable` writes the Rust `Display` sentence, word for word.
# =============================================================================

from js_types.sched import LeaseKind, NodePhase, Resources, WorkerId

from .probe import ProbeRefusal

comptime _NO_WORKER: UInt8 = 0
comptime _EVERY_WORKER_CORDONED: UInt8 = 1
comptime _EVERY_WORKER_HELD_BACK: UInt8 = 2
comptime _NO_DRIVER: UInt8 = 3
comptime _PLATFORM_MISMATCH: UInt8 = 4
comptime _TOO_LARGE: UInt8 = 5
comptime _CORDONED: UInt8 = 6
comptime _PROBE: UInt8 = 7


@fieldwise_init
struct HeldWorker(Copyable, Movable, Equatable):
    """A live worker that could run a request and is cordoned or not serving,
    with its phase: one element of `Unservable.Cordoned`."""

    # The worker's name.
    var worker: WorkerId
    # Its phase.
    var phase: NodePhase

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.phase == other.phase

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Unservable(Copyable, Movable, Equatable, Writable):
    """Why no live worker can run a request, ignoring what is booked."""

    var _tag: UInt8
    # The live workers: `NoDriver`.
    var _live: Int
    # The lease kind asked for: `NoDriver` and `PlatformMismatch`.
    var _kind: LeaseKind
    # The live workers that serve the kind: `PlatformMismatch`.
    var _serving: Int
    # Whether some live workers do not serve the kind: `PlatformMismatch`.
    var _some_cannot_serve: Bool
    # The worker lacking the fewest requirements (the first by name on a tie):
    # `PlatformMismatch`.
    var _closest: WorkerId
    # The requirements `closest` does not meet: `PlatformMismatch`.
    var _lacks: List[String]
    # How many live workers satisfy the platform: `TooLarge`.
    var _matching: Int
    # What the request asked for: `TooLarge`.
    var _asked: Resources
    # The workers that could run it, in name order, with their phase:
    # `Cordoned`.
    var _workers: List[HeldWorker]
    # The refusal: `Probe`.
    var _probe: Optional[ProbeRefusal]

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag
        self._live = 0
        self._kind = LeaseKind.Action
        self._serving = 0
        self._some_cannot_serve = False
        self._closest = WorkerId.new("")
        self._lacks = List[String]()
        self._matching = 0
        self._asked = Resources.default()
        self._workers = List[HeldWorker]()
        self._probe = Optional[ProbeRefusal]()

    @staticmethod
    def NoWorker() -> Self:
        """No worker is connected."""
        return Self(_tag=_NO_WORKER)

    @staticmethod
    def EveryWorkerCordoned() -> Self:
        """Workers are connected but every one is cordoned."""
        return Self(_tag=_EVERY_WORKER_CORDONED)

    @staticmethod
    def EveryWorkerHeldBack() -> Self:
        """Workers are connected but every one is cordoned or not serving
        (switching its GUI session, or quarantined)."""
        return Self(_tag=_EVERY_WORKER_HELD_BACK)

    @staticmethod
    def NoDriver(live: Int, kind: LeaseKind) -> Self:
        """No live worker reports a driver that serves the lease kind `kind`;
        `live` workers are live."""
        var out = Self(_tag=_NO_DRIVER)
        out._live = live
        out._kind = kind
        return out^

    @staticmethod
    def PlatformMismatch(
        serving: Int,
        some_cannot_serve: Bool,
        kind: LeaseKind,
        var closest: WorkerId,
        var lacks: List[String],
    ) -> Self:
        """No live worker that serves the lease kind `kind` satisfies the
        request's platform. `serving` is how many live workers serve `kind`;
        `some_cannot_serve` is whether some live workers do not (`serving` is
        then fewer than the live workers); `closest` is the worker lacking the
        fewest requirements (the first by name on a tie) and `lacks` the
        requirements it does not meet, as the platform match words them."""
        var out = Self(_tag=_PLATFORM_MISMATCH)
        out._kind = kind
        out._serving = serving
        out._some_cannot_serve = some_cannot_serve
        out._closest = closest^
        out._lacks = lacks^
        return out^

    @staticmethod
    def TooLarge(matching: Int, var asked: Resources) -> Self:
        """The `matching` live workers that satisfy the platform are all
        smaller than the request `asked`."""
        var out = Self(_tag=_TOO_LARGE)
        out._matching = matching
        out._asked = asked^
        return out^

    @staticmethod
    def Cordoned(var workers: List[HeldWorker]) -> Self:
        """Every live worker that could run it is cordoned or not serving:
        `workers`, in name order, with their phase."""
        var out = Self(_tag=_CORDONED)
        out._workers = workers^
        return out^

    @staticmethod
    def Probe(var refusal: ProbeRefusal) -> Self:
        """A probe (`Request.pin`) that may not run on the worker it names.
        Unlike the other reasons it is refused at once, not after the
        unservable wait."""
        var out = Self(_tag=_PROBE)
        out._probe = Optional[ProbeRefusal](refusal^)
        return out^

    def is_no_worker(self) -> Bool:
        """Whether this is `NoWorker`."""
        return self._tag == _NO_WORKER

    def is_every_worker_cordoned(self) -> Bool:
        """Whether this is `EveryWorkerCordoned`."""
        return self._tag == _EVERY_WORKER_CORDONED

    def is_every_worker_held_back(self) -> Bool:
        """Whether this is `EveryWorkerHeldBack`."""
        return self._tag == _EVERY_WORKER_HELD_BACK

    def is_no_driver(self) -> Bool:
        """Whether this is `NoDriver`."""
        return self._tag == _NO_DRIVER

    def is_platform_mismatch(self) -> Bool:
        """Whether this is `PlatformMismatch`."""
        return self._tag == _PLATFORM_MISMATCH

    def is_too_large(self) -> Bool:
        """Whether this is `TooLarge`."""
        return self._tag == _TOO_LARGE

    def is_cordoned(self) -> Bool:
        """Whether this is `Cordoned`."""
        return self._tag == _CORDONED

    def is_probe(self) -> Bool:
        """Whether this is `Probe`."""
        return self._tag == _PROBE

    def live(self) -> Int:
        """The live workers (`NoDriver`; 0 otherwise)."""
        return self._live

    def kind(self) -> LeaseKind:
        """The lease kind asked for (`NoDriver`, `PlatformMismatch`; `Action`
        otherwise)."""
        return self._kind

    def serving(self) -> Int:
        """The live workers that serve the kind (`PlatformMismatch`; 0
        otherwise)."""
        return self._serving

    def some_cannot_serve(self) -> Bool:
        """Whether some live workers do not serve the kind
        (`PlatformMismatch`; False otherwise)."""
        return self._some_cannot_serve

    def closest(self) -> WorkerId:
        """The worker lacking the fewest requirements (`PlatformMismatch`;
        the empty name otherwise)."""
        return self._closest.copy()

    def lacks(self) -> List[String]:
        """The requirements `closest` does not meet (`PlatformMismatch`;
        empty otherwise)."""
        return self._lacks.copy()

    def matching(self) -> Int:
        """How many live workers satisfy the platform (`TooLarge`; 0
        otherwise)."""
        return self._matching

    def asked(self) -> Resources:
        """What the request asked for (`TooLarge`; all zero otherwise)."""
        return self._asked.copy()

    def workers(self) -> List[HeldWorker]:
        """The workers that could run it, with their phase (`Cordoned`; empty
        otherwise)."""
        return self._workers.copy()

    def refusal(self) -> Optional[ProbeRefusal]:
        """The probe's refusal (`Probe`; empty otherwise)."""
        return self._probe.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self._live == other._live
            and self._kind == other._kind
            and self._serving == other._serving
            and self._some_cannot_serve == other._some_cannot_serve
            and self._closest == other._closest
            and self._lacks == other._lacks
            and self._matching == other._matching
            and self._asked == other._asked
            and self._workers == other._workers
            and self._probe == other._probe
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence the Rust `Display` writes."""
        if self._tag == _NO_WORKER:
            writer.write("no worker is connected")
        elif self._tag == _EVERY_WORKER_CORDONED:
            writer.write("every connected worker is cordoned")
        elif self._tag == _EVERY_WORKER_HELD_BACK:
            writer.write("every connected worker is cordoned or not serving")
        elif self._tag == _NO_DRIVER:
            writer.write(
                "none of the ",
                self._live,
                " live worker(s) serves lease kind ",
                self._kind,
                ": that needs a driver among ",
                _join(self._kind.drivers()),
            )
        elif self._tag == _PLATFORM_MISMATCH:
            var named = String(self._serving) + " live worker(s)"
            if self._some_cannot_serve:
                named = (
                    String(self._serving)
                    + " live worker(s) serving lease kind "
                    + String(self._kind)
                )
            writer.write(
                "none of the ",
                named,
                " satisfies the action's platform; the closest, ",
                self._closest,
                ", lacks ",
                _join(self._lacks),
            )
        elif self._tag == _TOO_LARGE:
            var disk = String()
            if self._asked.disk_bytes != 0:
                disk = ", " + String(self._asked.disk_bytes) + " bytes of disk"
            writer.write(
                "the ",
                self._matching,
                " live worker(s) that satisfy the action's platform are all smaller"
                " than its request (",
                self._asked.cpu_millis,
                " millicores, ",
                self._asked.memory_bytes,
                " bytes of memory, ",
                self._asked.gpus,
                " GPU(s), ",
                self._asked.vms,
                " VM slot(s)",
                disk,
                ")",
            )
        elif self._tag == _CORDONED:
            var all_serving = True
            for held in self._workers:
                if not held.phase.is_serving():
                    all_serving = False
            var state = String("cordoned or not serving")
            if all_serving:
                state = String("cordoned")
            var named = String()
            for i in range(len(self._workers)):
                if i > 0:
                    named += ", "
                ref held = self._workers[i]
                if held.phase.is_serving():
                    named += String(held.worker)
                else:
                    named += String(held.worker) + " (" + String(held.phase.name()) + ")"
            writer.write("every live worker that can run it is ", state, ": ", named)
        else:
            writer.write(self._probe.value())


def _join(items: List[String]) -> String:
    """`items` joined by a comma and a space."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out^
