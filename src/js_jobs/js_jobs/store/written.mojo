# =============================================================================
# written.mojo: `Written`, where a job store's writes of the job tables, and the
# store's committed head at the last commit that changed a job table, stood when
# it was asked (`written`), so a caller that read the tables can tell that they
# have not changed since without reading them again; and `Step`: what one
# commit of the job store's own moved them by, so a caller that knows what the
# commit wrote can bring the tables it read up to date without reading them
# again.
#
# The port of the types of crates/js-jobs/src/store/written.rs (`Written`,
# `Step`, `Stepped`, `is_table`, `FEED_PAGE`, `GROUP`). The writes themselves
# (`write_stepped`, `write_stamped`, `write_each`) and the readings
# (`written`, `tables_head`) are in `written_write.mojo`; the primitives they
# are built on (`write`, `write_node`, `commit`, `tell`, `DECLINED`, the row
# count) are in `_io.mojo`, and `Heads` is in `core.mojo`.
#
# A host's node row (`node/<host>`) is not a job table: every heartbeat writes
# its host's row, and those writes alone leave a reading as it was. Nor is a
# row of the learned sizes (`sizes/`), which a server writes after its passes.
#
# Differences from the Rust code:
#   - `Written` and `Step` have public fields (Rust keeps them private to the
#     module and builds them in its tests there; the store and the tests build
#     them here). `Revision.0` is `Revision.n`.
#   - Rust's `Stepped = Result<(Commit, Step), Conflict>` is `Stepped`: the
#     store's `Outcome` and the `Step` of a commit.
#   - `Written` and `Step` write a Debug-like text (`Written { instance: 1,
#     writes: 2, head: Some(Revision(3)) }`) so a failed assertion shows them.
# =============================================================================

from js_state import Commit, Conflict, Outcome, Revision

from .._eq import _opt_eq
from .._time import sat_add
from ..keys import NODE, SIZES

# How many rows of the store's feed one reading looks at past the head it last
# read: more than that since then counts as a change of the tables.
comptime FEED_PAGE: Int = 512

# How many transactions one store batch of `write_each` carries. Each is one
# row's (with its index entries), so a batch locks about this many rows for one
# round trip.
comptime GROUP: Int = 100


def is_table(key: String) -> Bool:
    """Whether a row of `key` is a job table's: not a host's node row, nor a
    row of the learned sizes (`sizes/`), which a pass does not read either."""
    return not (key.startswith(NODE) or key.startswith(SIZES))


def _debug_head(head: Optional[Revision]) -> String:
    if head:
        return String("Some(", head.value(), ")")
    return String("None")


struct Written(Copyable, Movable, Equatable, Writable):
    """Where the writes of one job store to its job tables, and the store under
    it, stood when it was asked (`written`): two that are equal were taken from
    the same job store with no write of its tables in between and, when the
    store tells its head, with no commit to a job table by anyone in between
    (commits of node rows alone aside), so its tables held the same rows at
    both. Taken from two job stores, they are never equal."""

    # The job store's number among those this process made.
    var instance: UInt64
    # How many writes of its job tables it had sent to its store.
    var writes: UInt64
    # The store's committed head revision at the last commit that changed a job
    # table, as far as the feed told, when the store tells a head
    # (`Store.head`): what another server's commit to a job table moves.
    var head: Optional[Revision]

    def __init__(
        out self, instance: UInt64, writes: UInt64, var head: Optional[Revision]
    ):
        """A reading."""
        self.instance = instance
        self.writes = writes
        self.head = head^

    def same_job_store(self, other: Written) -> Bool:
        """Whether `other` was taken from the same job store as this reading:
        only then can a reader that holds tables read from one follow them with
        that job store's changes (`table_changes`)."""
        return self.instance == other.instance

    def __eq__(self, other: Self) -> Bool:
        return (
            self.instance == other.instance
            and self.writes == other.writes
            and _opt_eq(self.head, other.head)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Written { instance: 1, writes: 2, head: Some(Revision(3))
        }`."""
        writer.write(
            "Written { instance: ",
            self.instance,
            ", writes: ",
            self.writes,
            ", head: ",
            _debug_head(self.head),
            " }",
        )


struct Step(Copyable, Movable, Equatable, Writable):
    """One commit a job store sent (`insert_queued` gives the one that recorded
    a job), with where it left the job store's writes and the store's head."""

    # The job store's number among those this process made.
    var instance: UInt64
    # How many writes it had counted before this one.
    var writes: UInt64
    # The highest revision the commit wrote.
    var revision: Revision
    # How many rows the commit wrote, each at a revision of its own; empty when
    # its transaction held an operation other than a put, which may take a
    # revision and write no row, so the revisions it took are not known.
    var rows: Optional[UInt64]

    def __init__(
        out self,
        instance: UInt64,
        writes: UInt64,
        var revision: Revision,
        var rows: Optional[UInt64],
    ):
        """A step."""
        self.instance = instance
        self.writes = writes
        self.revision = revision^
        self.rows = rows^

    def after(self, at: Written) -> Optional[Written]:
        """What `written` reads just after this step's commit, when `at` is
        the reading it follows: one of the same job store, with every write
        before this one counted and none after, and with the store's head at
        the revision just below the commit's first. It relies on what the
        store's head promises (`Store.head`): every revision at or below it has
        committed, and a commit's rows take consecutive revisions that the head
        passes at once when the commit lands (Postgres moves it under a lock at
        the commit). So no other commit can come between such a reading and
        this one; the tables at the answer are those at `at` with this
        commit's rows written, and nothing else. (The in-memory fake's
        `Fake.prepare`, a test's second writer, moves the head before its
        commit lands, and so breaks that promise.)

        Empty when `at` is not that reading, when the commit's transaction held
        an operation other than a put, and when the store does not tell its
        head: its count of this job store's writes alone cannot rule out a
        write committed between `at` and this one and counted after it."""
        if not self.rows:
            return Optional[Written]()
        var rows = self.rows.value()
        if rows > self.revision.n:
            return Optional[Written]()
        var first = self.revision.n - rows
        var before = Written(
            self.instance,
            self.writes,
            Optional[Revision](Revision(first)),
        )
        if not (at == before):
            return Optional[Written]()
        return Optional[Written](
            Written(
                self.instance,
                sat_add(self.writes, 1),
                Optional[Revision](self.revision.copy()),
            )
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.instance == other.instance
            and self.writes == other.writes
            and self.revision == other.revision
            and _opt_eq(self.rows, other.rows)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Step { instance: 1, writes: 2, revision: Revision(3), rows:
        Some(1) }`."""
        writer.write(
            "Step { instance: ",
            self.instance,
            ", writes: ",
            self.writes,
            ", revision: ",
            self.revision,
            ", rows: ",
        )
        if self.rows:
            writer.write("Some(", self.rows.value(), ")")
        else:
            writer.write("None")
        writer.write(" }")


struct Stepped(Copyable, Movable):
    """What one write of the job store answers (Rust's
    `Result<(Commit, Step), Conflict>`): the store's outcome, and the `Step` of
    the commit when it committed."""

    # The store's answer: committed, or the conflict that kept it from
    # committing (already judged by `refuse_moved`).
    var outcome: Outcome
    # The step of the commit; empty for a conflict.
    var step: Optional[Step]

    def __init__(out self, var outcome: Outcome, var step: Optional[Step]):
        """The answer."""
        self.outcome = outcome^
        self.step = step^

    def is_ok(self) -> Bool:
        """Whether the write committed."""
        return self.outcome.is_ok()

    def commit(self) -> Commit:
        """The commit of a write that committed."""
        return self.outcome.commit()

    def conflict(self) -> Conflict:
        """The conflict of a write that did not commit."""
        return self.outcome.conflict()
