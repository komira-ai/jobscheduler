# =============================================================================
# attempt.mojo: one request to place in a round: what it is, which workers are
# out, and what it will be charged.
#
# The port of crates/js-sched/src/servable/attempt.rs: `Attempt`, with
# `judged_on`, `memory_judged_on`, `may_use` and `may_share`.
#
# Differences from the Rust code:
# - `Attempt` owns its fields. Rust borrows the round's sets and maps; Mojo has
#   no such borrow in a struct field, so the caller copies them once for each
#   request it places (they hold the few workers of a round).
# - The BTreeSets are sorted lists (`ordered`), `starts` and `judged` are
#   `OrderedMap`s, and `profile` is an owned `Profile` where Rust shares an
#   `Arc`.
# - `may_use` and `may_share` are public: Mojo has no crate privacy.
# =============================================================================

from js_sched.admission.profile import Profile
from js_sched.backfill import Ask
from js_sched.input import Request
from js_sched.ordered import OrderedMap, set_contains
from js_types.sched import FarmTime, LeaseId, WorkerId
from js_types.sched.usage import LeaseCost


struct Attempt(Copyable, Movable):
    """One request to place: what it is, which workers are out, and what it
    will be charged."""

    var request: Request
    # Workers held for a whole-machine lease or a blocked head ahead of it, as
    # a sorted set.
    var reserved: List[WorkerId]
    # The start time of each worker in `reserved` (farm milliseconds; empty: not
    # known): the request is placed there only as backfill that ends by it.
    var starts: OrderedMap[WorkerId, Optional[UInt64]]
    # How long the request counts for backfill and the margin it keeps there
    # (`Backfill`); a duration of none never fits.
    var backfill: Ask
    # Workers barred to it (`Bar` other than a back-off): never granted to it,
    # as a sorted set.
    var barred: List[WorkerId]
    # Workers its earlier runs ended on as the farm's fault, as a sorted set.
    var avoid: List[WorkerId]
    # A key floor raised its memory: a worker it would own whole is out.
    var not_whole: Bool
    # The only workers it may go on, when it is held to some
    # (`place_only_on`).
    var only: Optional[List[WorkerId]]
    # The workers whose CPU the caller judges for it, each with the booked CPU
    # in millicores the pack limit reads there (`set_cpu_judged`).
    var judged: Optional[OrderedMap[WorkerId, UInt64]]
    # The workers whose memory the caller judges for it
    # (`set_memory_judged`), as a sorted set.
    var memory_judged: Optional[List[WorkerId]]
    # What it is charged if placed now (before the clamp to a worker's
    # capacity).
    var cost: LeaseCost
    # How it is charged over time, if it is (see `Admission.profile_of`).
    var profile: Optional[Profile]
    # The lease it gets if placed now.
    var lease: LeaseId
    # `L` of the lease's key where it is charged by a curve, else 1: the minutes
    # the score's fit looks at.
    var fit_minutes: UInt8

    def __init__(
        out self,
        var request: Request,
        var reserved: List[WorkerId],
        var starts: OrderedMap[WorkerId, Optional[UInt64]],
        var backfill: Ask,
        var barred: List[WorkerId],
        var avoid: List[WorkerId],
        not_whole: Bool,
        var only: Optional[List[WorkerId]],
        var judged: Optional[OrderedMap[WorkerId, UInt64]],
        var memory_judged: Optional[List[WorkerId]],
        cost: LeaseCost,
        var profile: Optional[Profile],
        lease: LeaseId,
        fit_minutes: UInt8,
    ):
        """An attempt with every field given."""
        self.request = request^
        self.reserved = reserved^
        self.starts = starts^
        self.backfill = backfill^
        self.barred = barred^
        self.avoid = avoid^
        self.not_whole = not_whole
        self.only = only^
        self.judged = judged^
        self.memory_judged = memory_judged^
        self.cost = cost
        self.profile = profile^
        self.lease = lease
        self.fit_minutes = fit_minutes

    def judged_on(self, worker: WorkerId) -> Optional[UInt64]:
        """The booked CPU the caller gives for `worker`, if it judges the
        request's CPU there."""
        if not self.judged:
            return Optional[UInt64]()
        return self.judged.value().get(worker)

    def memory_judged_on(self, worker: WorkerId) -> Bool:
        """Whether the caller judges the request's memory on `worker`."""
        return Bool(self.memory_judged) and set_contains(
            self.memory_judged.value(), worker
        )

    def may_use(self, worker: WorkerId, now: FarmTime) -> Bool:
        """Whether the request may go on `worker` at `now`: one of the workers
        it is held to, if it is held to some, not barred to it, and either no
        one holds it or it fits there as backfill (`Ask.fits`)."""
        var allowed = not self.only or set_contains(self.only.value(), worker)
        return (
            allowed
            and not set_contains(self.barred, worker)
            and self.may_share(worker, now)
        )

    def may_share(self, worker: WorkerId, now: FarmTime) -> Bool:
        """Whether the request may go on `worker` at `now` as far as holds go:
        a worker no one holds, or a held one where it fits as backfill
        (`Ask.fits`)."""
        if not set_contains(self.reserved, worker):
            return True
        var start = self.starts.get(worker)
        return Bool(start) and self.backfill.fits(now.as_millis(), start.value())
