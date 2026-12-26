# =============================================================================
# claim.mojo: the decided claim of the Postgres store, `Store.claim_decide`.
#
# The port of `claim_decide_retrying`, `claim_decide_in` and `TxReads` of
# crates/js-state/src/postgres/claim.rs.
#
# A decided claim locks the rows it names and decides one transaction on what
# it reads in the same transaction. It takes the commit head first, before it
# reads anything, and holds it to its commit: the store's contract is that what
# a decision reads, a scan of a prefix included, is what its commit finds, and
# no lock on rows keeps a scanned range from gaining a row. Its reads take no
# lock (no writer can commit until it ends), so a decision never waits on a row
# another transaction's body holds while that body waits for the head; only the
# keys its transaction writes are locked, when it applies. Such a key can be
# held by a batch whose body has run and which waits for the head at its tail:
# the server finds that deadlock (after its `deadlock_timeout`) and rolls one
# of the two back, and the store runs it again. The decision must not call the
# store: it runs inside a transaction that holds a connection, and the
# decision holds the head. A transaction the server rolls back for a deadlock
# is run again from the start, the decision included.
#
# Differences from the Rust code:
# - `PostgresStore::claim` (the claim path that takes rows under a prefix with
#   `SKIP LOCKED`, and `Flaw::ClaimBlocks`, which waits instead) is not
#   ported: it is not in this step's API, and nothing in the conformance suite
#   calls it. `Flaw.CLAIM_BLOCKS` exists and changes nothing.
# - The decision is a `ClaimDecider` and reads through a `TxnRead` that owns
#   the transaction while the decision runs (Rust lends `&mut Tx`); the
#   transaction is taken back when the decision returns. A failed read is kept
#   in the view and fails the call after the decision, as in Rust.
# =============================================================================

from ..store import Claim, ClaimDecider, TxnRead
from ..types import Entry, StoreError, Versioned
from .fail import Fail, describe
from .run import Env, commit_tx, start
from .store_read import versioned
from .tx import Tx


struct _TxReads(TxnRead):
    """The reads a decision of `claim_decide` makes inside its transaction. A
    failed read is kept, not returned through the decision (which returns a
    transaction), and fails the call after it."""

    var tx: Optional[Tx]
    var failed: Optional[Fail]

    def __init__(out self, var tx: Tx):
        self.tx = Optional[Tx](tx^)
        self.failed = Optional[Fail]()

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        """The live row of `key` as committed, read without a lock."""
        try:
            var row = self.tx.value().peek(key)
            if row:
                return Optional[Versioned](versioned(row.value()))
            return Optional[Versioned]()
        except failure:
            self.failed = Optional[Fail](failure.copy())
            raise StoreError.failed(describe(failure.text))

    def scan_prefix(
        mut self, prefix: String
    ) raises StoreError -> List[Entry]:
        """The live rows under `prefix` as committed, in key order."""
        try:
            var rows = self.tx.value().read_prefix(prefix)
            var out = List[Entry]()
            for i in range(len(rows)):
                out.append(Entry(rows[i].key.copy(), versioned(rows[i].row)))
            return out^
        except failure:
            self.failed = Optional[Fail](failure.copy())
            raise StoreError.failed(describe(failure.text))


def claim_decide_in[
    D: ClaimDecider
](env: Env, claim: List[String], mut decide: D) raises Fail -> Claim:
    """One attempt of `Store.claim_decide`."""
    var tx = start(env)
    tx.hold_head()
    var locked = tx.lock_keys(claim)
    if locked != len(claim):
        return Claim.held()
    var reads = _TxReads(tx^)
    var decided = decide.decide(reads)
    var held = reads.tx.take()
    if reads.failed:
        raise reads.failed.value().copy()
    if not decided:
        return Claim.declined()
    var outcome = held.apply(decided.take())
    if outcome.is_err():
        return Claim.conflict(outcome.conflict())
    var commit = held.flush().settle(outcome.commit())
    commit_tx(env.pool, held, 1)
    return Claim.committed(commit^)
