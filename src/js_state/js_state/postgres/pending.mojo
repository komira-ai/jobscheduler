# =============================================================================
# pending.mojo: a batch held at the point of commit. Test support: it is how a
# test holds one commit back while another goes through.
#
# The port of crates/js-state/src/postgres/pending.rs (`Pending`,
# `PostgresStore::begin`).
#
# Differences from the Rust code: a `Pending` holds the pool (behind its
# `ArcPointer`) where Rust holds `&PostgresStore`, since the pool is all it
# needs to count its commit. Dropping a `Pending` rolls its transaction back
# and returns its session to the pool (the transaction's destructor does it).
# =============================================================================

from std.builtin.swap import swap
from std.memory import ArcPointer

from ..types import Outcome, StoreError, Txn
from .fail import Fail
from .pool import Pool
from .run import Env, applied, commit_tx, run_batch, start
from .tx import Tx


struct Pending(Movable):
    """A batch run in a database transaction that is not committed yet. Test
    support: it is how a test holds one commit back while another goes
    through."""

    var _pool: ArcPointer[Pool]
    var _tx: Optional[Tx]
    var _results: List[Outcome]

    def __init__(
        out self,
        var pool: ArcPointer[Pool],
        var tx: Tx,
        var results: List[Outcome],
    ):
        self._pool = pool^
        self._tx = Optional[Tx](tx^)
        self._results = results^

    def commit(var self) raises StoreError -> List[Outcome]:
        """Commits, and returns the result of each transaction. Raises when
        the commit fails."""
        var tx = self._tx.take()
        try:
            commit_tx(self._pool, tx, applied(self._results))
        except failure:
            raise failure.into_store()
        var out = List[Outcome]()
        swap(out, self._results)
        return out^


def begin_pending(env: Env, batch: List[Txn]) raises Fail -> Pending:
    """Runs `batch` to the point of commit and holds it there: when it writes,
    it holds the commit head."""
    var tx = start(env)
    var results = run_batch(tx, batch)
    return Pending(env.pool.copy(), tx^, results^)
