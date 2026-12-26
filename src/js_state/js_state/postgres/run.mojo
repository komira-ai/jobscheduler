# =============================================================================
# run.mojo: how the store runs a call on its pool: a read once more on a new
# connection when the first was gone, a transaction begun likewise, a batch run
# to the point of commit, and a commit counted.
#
# The port of `twice`, `reconnect`, `read`, `start`, `run_batch`, `commit` and
# `applied` of crates/js-state/src/postgres/mod.rs.
#
# A call whose connection is gone (closed, broken under it, or ended by the
# server) is run once more on a new connection, and fails as
# `StoreError.disconnected` when that one is gone too. A transaction is run
# again only when its connection was gone before it began: one under way is
# rolled back by the server and reported, not run again, since its commit may
# have happened.
#
# Differences from the Rust code:
# - Rust passes a closure to `twice`; here a call is a struct that implements
#   `Call` and keeps its answer in its own fields (`run` clears them first, so
#   a call run again starts clean).
# - The functions take an `Env` (the pool, whether the sequence flaw is set,
#   the injected clock's reading) instead of `&self`, so they do not depend on
#   the store's clock type; the store makes an `Env` for each attempt, as Rust
#   reads its clock at each `start`.
# - There is no reconnect hook (`with_reconnect_hook` is test support for a
#   second loss on the new connection); the count of reconnects is the pool's.
# =============================================================================

from std.memory import ArcPointer

from ..types import Outcome, StoreError, Txn
from .fail import Fail
from .pool import Pool, Pooled, checkout, reconnect
from .session import Session
from .tx import Tx, keys_of


struct Env(Movable):
    """What one attempt of a call runs against."""

    var pool: ArcPointer[Pool]
    # Whether the sequence flaw is set: revisions come from a sequence.
    var sequence: Bool
    # The injected clock's reading in microseconds, or absent for the
    # database's clock.
    var over: Optional[Int64]

    def __init__(
        out self,
        var pool: ArcPointer[Pool],
        sequence: Bool,
        over: Optional[Int64],
    ):
        self.pool = pool^
        self.sequence = sequence
        self.over = over


trait Call:
    """A call that runs on one session: it asks the server and keeps what it
    heard."""

    def run(mut self, mut session: Session) raises Fail:
        """Runs the call on `session`, replacing what an earlier run kept."""
        ...


def _once[C: Call](mut call: C, var loan: Pooled) raises Fail:
    """Runs `call` on the session of `loan`; a failure is told to the session
    (it is kept or marked broken) before it is raised."""
    try:
        call.run(loan.session.value())
    except failure:
        loan.session.value().note_failure(failure)
        raise failure.copy()


def read_twice[C: Call](pool: ArcPointer[Pool], mut call: C) raises Fail:
    """Runs `call` on a pooled session, and once more on a new connection when
    the first failed because its connection was gone."""
    try:
        _once(call, checkout(pool))
        return
    except failure:
        if not failure.lost():
            raise failure.copy()
    _once(call, reconnect(pool))


def read[C: Call](pool: ArcPointer[Pool], mut call: C) raises StoreError:
    """`read_twice`, the failure told as a `StoreError` of a call on an open
    store."""
    try:
        read_twice(pool, call)
    except failure:
        raise failure.into_store()


def start(env: Env) raises Fail -> Tx:
    """Opens a transaction. One whose connection was gone before it began is
    begun again on a new connection; nothing was written on the old one."""
    try:
        return Tx.begin(checkout(env.pool), env.over, env.sequence)
    except failure:
        if not failure.lost():
            raise failure.copy()
    return Tx.begin(reconnect(env.pool), env.over, env.sequence)


def applied(results: List[Outcome]) -> Int:
    """How many of `results` applied (the rest met a conflict)."""
    var n = 0
    for i in range(len(results)):
        if results[i].is_ok():
            n += 1
    return n


def run_batch(mut tx: Tx, batch: List[Txn]) raises Fail -> List[Outcome]:
    """Runs `batch` on `tx` to the point of commit: its keys locked, its
    transactions applied, and its tail run, so the transaction holds the
    commit head when it wrote. The results carry their revisions."""
    tx.load(keys_of(batch))
    var results = List[Outcome]()
    for i in range(len(batch)):
        results.append(tx.apply(batch[i]))
    var revs = tx.flush()
    var settled = List[Outcome]()
    for i in range(len(results)):
        settled.append(revs.settle_outcome(results[i]))
    return settled^


def commit_tx(
    pool: ArcPointer[Pool], mut tx: Tx, count: Int
) raises Fail:
    """Commits `tx`, whose tail has run, counting `count` transactions and,
    when it made anything durable, one sync."""
    var wrote = tx.dirty()
    tx.commit()
    ref shared = pool[]
    shared.note_commit(count, wrote)
