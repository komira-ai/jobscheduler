# =============================================================================
# servable.mojo: which live workers can run a request, for one placement round:
# the round's `Servable`, and the types its placement and verdict answer.
#
# The port of crates/js-sched/src/servable.rs, its types and the part of its
# `impl Servable` that is not a pick: `Verdict`, `Passed`, `Placed`, `Fit`,
# `Servable` (`new`, `resume`, `into_matches`, `for_wall`, `is_live`,
# `matching`) and `charge_on`. The picks are in `fit.mojo` (`fit`, `pool_of`,
# `probe`, ...), the holds in `heads.mojo` and the verdict in `verdict.mojo`.
#
# A cordoned worker is not one of them: placement skips it (a probe pinned to it
# aside, which `fit` places there alone), and work only it could run waits with
# that reason for as long as the cordon lasts; it is never refused for it (a
# cordon is temporary by intent). A worker whose phase is not `serving`
# (`NodePhase`: switching its GUI session, or quarantined) is held back the
# same way, its phase named beside it. A worker can run a request if it reports
# a driver that serves the request's lease kind (`LeaseKind.drivers`), its
# capabilities satisfy the request's platform (`js_caps.Request.matches`) and
# its whole capacity holds the request vector. It can run it now if, for an
# `action`, its free room holds the vector and no whole-machine lease holds it;
# for a `whole_machine` lease, if it holds no lease at all. Matches are
# memoised per distinct platform request and kind within the round, so a queue
# of many actions with the same platform matches each live worker once; while
# the scheduler's caller holds them, a later round over the same live workers
# takes them too (`matches`).
#
# Differences from the Rust code:
# - The functions of the Rust `impl Servable` that read the workers are free
#   functions of the modules named above, taking the `Servable` first; `Servable`
#   keeps `new`, `resume`, `into_matches`, `for_wall`, `is_live` and `matching`.
# - `Passed`, `Placed` and `Fit` own their worker names where Rust borrows them.
# - `Verdict` is a struct with a tag, as `Unservable` is. `Servable.wall` is
#   nanoseconds (Rust `Duration`).
# - `serves` is `js_sched.input.serves`, re-exported by this package.
# - `charge_on` answers a `Charge` for Rust's `(u64, u64)`.
# - Everything public here is `pub(crate)` in Rust: Mojo has no crate privacy.
# =============================================================================

from js_sched.admission.counters import Blocked
from js_sched.admission.horizon import new_charge
from js_sched.admission.ledger import clamped
from js_sched.admission.profile import Profile
from js_sched.admission.totals import Left
from js_sched.cordon import Cordons
from js_sched.input import Request
from js_sched.load import Charge, Load
from js_sched.ordered import OrderedMap, set_contains
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.servable.matches import Matches, Memo
from js_sched.scheduler.worker import Worker
from js_sched.unservable import Unservable
from js_types.sched import FarmTime, NodePhase, Resources, WorkerId
from js_types.sched.usage import LeaseCost

comptime _SERVABLE: UInt8 = 0
comptime _UNSERVABLE: UInt8 = 1
comptime _CORDONED: UInt8 = 2


struct Verdict(Copyable, Movable, Equatable):
    """Whether some live worker could run a request, ignoring what is booked."""

    var _tag: UInt8
    # Why, for `Unservable` and `Cordoned`.
    var _why: Optional[Unservable]

    def __init__(out self, *, _tag: UInt8, var _why: Optional[Unservable] = None):
        self._tag = _tag
        self._why = _why^

    @staticmethod
    def Servable() -> Self:
        """A live worker satisfies the platform and is large enough."""
        return Self(_tag=_SERVABLE)

    @staticmethod
    def Unservable(var why: Unservable) -> Self:
        """None is; why, for the request's callers."""
        return Self(_tag=_UNSERVABLE, _why=Optional[Unservable](why^))

    @staticmethod
    def Cordoned(var why: Unservable) -> Self:
        """None that placement may use is, but a cordoned one is; why, naming
        them. The work waits: a cordon is temporary by intent, so it is not
        refused for it."""
        return Self(_tag=_CORDONED, _why=Optional[Unservable](why^))

    def is_servable(self) -> Bool:
        """Whether this is `Servable`."""
        return self._tag == _SERVABLE

    def is_unservable(self) -> Bool:
        """Whether this is `Unservable`."""
        return self._tag == _UNSERVABLE

    def is_cordoned(self) -> Bool:
        """Whether this is `Cordoned`."""
        return self._tag == _CORDONED

    def why(self) -> Unservable:
        """The reason of `Unservable` and `Cordoned`; `Servable` has none, and
        asking it stops the program."""
        return self._why.value().copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._why == other._why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Passed(Copyable, Movable):
    """A candidate the predicate admitted, with what it computed for it."""

    var name: WorkerId
    # The previous ranking's load of the worker.
    var load: Load
    # What the worker is charged before the new lease.
    var left: Left
    # What the new lease is charged on it (clamped to its capacity).
    var cost: LeaseCost

    def __init__(out self, var name: WorkerId, load: Load, left: Left, cost: LeaseCost):
        """A candidate with its figures."""
        self.name = name^
        self.load = load
        self.left = left
        self.cost = cost


struct Placed(Copyable, Movable):
    """Where a request was placed."""

    var worker: WorkerId
    # What was booked on the worker.
    var booked: Resources
    # The iOS device booked, by id.
    var device: Optional[String]
    # What the lease is charged.
    var cost: LeaseCost
    # What placement expected of the lease, for its release record.
    var placement: Placement

    def __init__(
        out self,
        var worker: WorkerId,
        var booked: Resources,
        var device: Optional[String],
        cost: LeaseCost,
        placement: Placement,
    ):
        """A placement with every field given."""
        self.worker = worker^
        self.booked = booked^
        self.device = device^
        self.cost = cost
        self.placement = placement


struct Fit(Copyable, Movable):
    """The outcome of `fit`."""

    # Where it was placed, if it was.
    var placed: Optional[Placed]
    # Why the load kept it from a worker, when some worker had room but for
    # that.
    var blocked: Optional[Blocked]

    def __init__(out self, var placed: Optional[Placed], blocked: Optional[Blocked]):
        """An outcome."""
        self.placed = placed^
        self.blocked = blocked


def charge_on(
    worker: Worker,
    request: Request,
    cost: LeaseCost,
    profile: Optional[Profile],
    left: Left,
    slot: Int,
) -> Charge:
    """The new lease's charge `slot` minutes ahead on `worker` as the predicate
    counts it, as millicores and bytes, where `left` is what the worker is
    charged now. It is the one function behind `charge_at` and the figures the
    score reads, so the two cannot differ. `cost` is the lease's cost before the
    clamp to the worker; `profile` is how it is charged over time, which an
    action that would own the worker whole is not (it is charged flat). An
    action that owns its worker (`Request.owns_worker`) is charged here, as the
    predicate counts it, at its predicted cost clamped to the worker; once
    placed, the ledger holds the worker's whole capacity for it
    (`Worker.charged_whole`), which `load_at` shows. The predicate is not given
    the capacity: a worker's own processes make it measured-busy, and the
    predicate would refuse every worker."""
    var clamp = clamped(cost, worker.capacity)
    var flat = Optional[Profile]()
    if not worker.exclusive(request):
        flat = profile.copy()
    return new_charge(clamp, flat, left, worker.capacity, slot)


struct Servable(Copyable, Movable):
    """The live workers of one round, and the platform matches made so far."""

    # The farm time of the round.
    var now: FarmTime
    # Live workers placement may use, in name order.
    var live: List[WorkerId]
    # Live workers placement skips because they are cordoned or not serving, in
    # name order.
    var cordoned: List[WorkerId]
    # For each platform request and lease kind seen this round, or kept from an
    # earlier round over the same `live`, the indices into `live` of the workers
    # that serve the kind and satisfy the request.
    var memo: Memo
    # The max wall time, in nanoseconds, of the request being placed or held for
    # (`Servable.for_wall`).
    var wall: Optional[UInt64]

    def __init__(out self, workers: OrderedMap[WorkerId, Worker], cordons: Cordons, now: FarmTime):
        """The round's view of `workers` at `now`, without the `cordons` and the
        workers that are not serving."""
        self.now = now
        self.live = List[WorkerId]()
        self.cordoned = List[WorkerId]()
        self.memo = Memo()
        self.wall = Optional[UInt64]()
        for i in range(len(workers)):
            ref w = workers.value_ref(i)
            if not w.alive(now):
                continue
            var name = workers.key_at(i)
            if cordons.skips(name) or not w.phase.is_serving():
                self.cordoned.append(name^)
            else:
                self.live.append(name^)

    @staticmethod
    def resume(
        workers: OrderedMap[WorkerId, Worker],
        cordons: Cordons,
        now: FarmTime,
        var kept: Matches,
    ) -> Self:
        """As `Servable(workers, cordons, now)`, taking `kept`, the matches an
        earlier round left, if they are of this round's live workers
        (`Matches.for_round`)."""
        var servable = Self(workers, cordons, now)
        servable.memo = kept^.for_round(servable.live)
        return servable^

    def into_matches(var self) -> Matches:
        """The matches this round made or took, for a later round."""
        return Matches.kept(self.live.copy(), self.memo.copy())

    def for_wall(mut self, wall_ns: Optional[UInt64]):
        """From now on a worker whose host ends before `wall_ns` has run out is
        not chosen for the request that is next placed or held for
        (`Worker.fits_before_end`); empty: the request has no max wall time."""
        self.wall = wall_ns

    def is_live(self, worker: WorkerId) -> Bool:
        """Whether placement may use `worker` this round: live, not cordoned and
        serving."""
        for name in self.live:
            if name == worker:
                return True
        return False

    def matching(mut self, workers: OrderedMap[WorkerId, Worker], request: Request) -> Int:
        """Where in `memo` the live workers that serve `request`'s kind and
        satisfy its platform are listed."""
        return self.memo.find(self.live, workers, request)


def profile_on(worker: Worker, attempt_profile: Optional[Profile], request: Request) -> Optional[Profile]:
    """How the lease of `request` is charged over time on `worker`, given the
    profile it has (`Attempt.profile`): as that says, except that an action at
    the whole host's memory runs alone and is charged flat. (Rust
    `Servable::profile_on`, which takes the attempt.)"""
    if worker.exclusive(request):
        return Optional[Profile]()
    return attempt_profile.copy()


def avoided(
    servable: Servable,
    at: Int,
    workers: OrderedMap[WorkerId, Worker],
    request: Request,
    avoid: List[WorkerId],
    barred: List[WorkerId],
) -> List[WorkerId]:
    """The workers of `avoid` that placement skips for `request`, whose matching
    live workers the memo lists at `at`: all of them while a matching worker
    outside `avoid` and not `barred` (a hard bar, which the request is never
    granted) could run the request once its bookings end, else none. (Rust
    `Servable::avoided`.)"""
    var demand = request.demand()
    ref listed = servable.memo.listed(at)
    for i in listed:
        ref name = servable.live[i]
        if set_contains(avoid, name) or set_contains(barred, name):
            continue
        if workers.value_ref(workers.index_of(name)).capacity.fits(demand):
            return avoid.copy()
    return List[WorkerId]()
