# =============================================================================
# matches.mojo: the platform matches of a placement round, and the matches the
# scheduler keeps between rounds.
#
# The port of crates/js-sched/src/servable/matches.rs: `Memo` (`find`,
# `listed`) and `Matches` (`kept`, `for_round`, `forget`, `evaluations`).
#
# A round asks, for each platform request and lease kind it looks at, which of
# its live workers serve the kind and satisfy the platform: the static match,
# read off each worker's capabilities alone. A `Memo` answers it once per
# request and kind in the round. The scheduler keeps a round's memo, as
# `Matches`, for the rounds after it only while its caller holds the matches
# (`hold_matches`), as the placer does over the rounds of one pass, one round
# per queued job. A later round takes the kept matches only if it has the same
# live workers in the same order; the scheduler forgets them whenever it writes
# a worker's capabilities (a registration or a capacity report). Nothing else a
# round reads changes a match: a placement, a booking, a reading of load, a
# reservation or a hold changes a worker's room or rank, which every round
# reads afresh, and a cordon, a phase or a worker gone silent changes the live
# workers, which the round compares.
#
# Differences from the Rust code:
# - `Memo.found` is a list of `Found` entries (the key's two parts and the
#   indices) where Rust has a list of `((Request, LeaseKind), Vec<usize>)`.
# - `Matches.for_round` takes `self` by value and answers the memo, as Rust
#   does; `Matches.evaluations` is not limited to tests.
# - `Memo.listed` borrows the indices.
# =============================================================================

from js_caps import Request as Needs
from js_sched.input import Request, serves
from js_sched.ordered import OrderedMap
from js_sched.scheduler.worker import Worker
from js_types.sched import LeaseKind, WorkerId


struct Found(Copyable, Movable):
    """The matches of one platform request and lease kind: the indices into
    the round's live workers of those that serve the kind and satisfy the
    request."""

    var needs: Needs
    var kind: LeaseKind
    var matching: List[Int]

    def __init__(out self, var needs: Needs, kind: LeaseKind, var matching: List[Int]):
        """The matches `matching` of `needs` and `kind`."""
        self.needs = needs^
        self.kind = kind
        self.matching = matching^


struct Memo(Copyable, Movable):
    """The matches of one round's live workers, by platform request and lease
    kind."""

    # For each request and kind matched, the indices into the round's live
    # workers of those that serve the kind and satisfy the request.
    var found: List[Found]
    # How many times a worker was matched against a request, over every round
    # the memo was carried through.
    var evaluations: UInt64

    def __init__(out self):
        """An empty memo that has made no evaluation."""
        self.found = List[Found]()
        self.evaluations = 0

    def find(
        mut self,
        live: List[WorkerId],
        workers: OrderedMap[WorkerId, Worker],
        request: Request,
    ) -> Int:
        """Where the workers of `live` that serve `request`'s kind and satisfy
        its platform are listed (`Memo.listed`): matched now, against each
        worker's capabilities in `workers`, unless the memo has them already."""
        for at in range(len(self.found)):
            if self.found[at].kind == request.kind and self.found[at].needs == request.needs:
                return at
        var matching = List[Int]()
        for i in range(len(live)):
            var w = workers.index_of(live[i])
            ref caps = workers.value_ref(w).caps
            if serves(caps, request.kind) and request.needs.matches(caps):
                matching.append(i)
        var evaluated = UInt64(len(live))
        if self.evaluations > UInt64.MAX - evaluated:
            self.evaluations = UInt64.MAX
        else:
            self.evaluations += evaluated
        self.found.append(Found(request.needs.copy(), request.kind, matching^))
        return len(self.found) - 1

    def listed(self, at: Int) -> ref [origin_of(self.found[at].matching)] List[Int]:
        """The indices into the live workers listed at `at`, a place
        `Memo.find` gave, borrowed: no copy. Good until the next `Memo.find`."""
        return self.found[at].matching


struct Matches(Copyable, Movable):
    """The matches the scheduler keeps between rounds: a round's memo and the
    live workers it is of."""

    # The live workers the memo's indices are into, in name order.
    var live: List[WorkerId]
    var memo: Memo

    def __init__(out self):
        """No matches."""
        self.live = List[WorkerId]()
        self.memo = Memo()

    @staticmethod
    def kept(var live: List[WorkerId], var memo: Memo) -> Self:
        """The matches a round over `live` and its memo leaves."""
        var out = Self()
        out.live = live^
        out.memo = memo^
        return out^

    def for_round(var self, live: List[WorkerId]) -> Memo:
        """The memo for a round over `live`: these matches if they are of the
        same live workers, else an empty one. The count of evaluations is
        carried either way."""
        if len(self.live) == len(live):
            var same = True
            for i in range(len(live)):
                if self.live[i] != live[i]:
                    same = False
                    break
            if same:
                return self.memo.copy()
        var memo = Memo()
        memo.evaluations = self.memo.evaluations
        return memo^

    def forget(mut self):
        """Forgets every match, keeping the count of evaluations."""
        self.live = List[WorkerId]()
        self.memo.found = List[Found]()

    def evaluations(self) -> UInt64:
        """How many times a worker was matched against a request so far."""
        return self.memo.evaluations
