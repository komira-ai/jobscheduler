# =============================================================================
# store_read.mojo: the reads of the Postgres store, each a `Call` that runs on
# one session (`run.mojo` runs it once more on a new connection when the first
# was gone), and the conversions between the rows and the values of the
# `Store` trait.
#
# The port of the read side of crates/js-state/src/postgres/mod.rs (`get`,
# `get_many`, `scan_prefix`, `scan_range`, `changes`, `head`, `now`, `to_time`,
# `from_time`, `versioned`) and of `PostgresStore::send` of listen.rs.
#
# - C5. `changes` reads the committed head, then the rows up to it, then the
#   feed's floor, and returns the head as its cursor: nothing at or below it
#   can still commit.
# - C8. `scan_range` is one statement for the span's shape, which asks for one
#   row past the limit to learn whether a resume token is due.
#
# Differences from the Rust code:
# - A feed row of a kind this build does not know is skipped, and the cursor
#   still passes it, as in Rust; Rust also logs a warning, and nothing is
#   logged here.
# - A notice that could not be sent is dropped, as in Rust; Rust also logs it
#   (`the notices of a commit were not sent: ...`), and nothing is logged here.
# - A NULL value of a `put` feed row reads as an empty value, as in Rust.
# =============================================================================

from db_postgres.wire.pg_types import PgValue

from ..clock import StoreTime
from ..scan import KeySpan, ScanRange
from ..types import (
    Change,
    Changes,
    Entry,
    Event,
    Notice,
    Revision,
    Version,
    Versioned,
)
from .fail import Fail
from .rows import (
    cell_int2,
    cell_int8,
    cell_opt_bytes,
    cell_text,
    value_int8,
    value_over,
    value_text,
    value_texts,
)
from .run import Call
from .session import Session
from .statements import (
    EDGE_EXCLUDED,
    EDGE_INCLUDED,
    EDGE_OPEN,
    RangeShape,
)
from .tx import Row, micros


def to_time(us: Int64) -> StoreTime:
    """The store time of `us` microseconds since the Unix epoch (a negative
    count reads as the origin)."""
    if us <= 0:
        return StoreTime.ZERO
    var n = UInt64(us)
    if n > UInt64.MAX // 1000:
        return StoreTime(UInt64.MAX)
    return StoreTime(n * 1000)


def from_time(time: StoreTime) -> Int64:
    """`time` in whole microseconds since the origin, saturating."""
    return micros(time.ns)


def versioned(row: Row) -> Versioned:
    """The value, version and expiry of a stored row."""
    var number = UInt64(0)
    if row.version > 0:
        number = UInt64(row.version)
    var expires = Optional[StoreTime]()
    if row.expires_us:
        expires = Optional[StoreTime](to_time(row.expires_us.value()))
    return Versioned(row.value.copy(), Version(number), expires^)


struct GetCall(Call):
    """`Store.get`: the live row of a key."""

    var key: String
    var over: Optional[Int64]
    var found: Optional[Versioned]

    def __init__(out self, key: String, over: Optional[Int64]):
        self.key = key.copy()
        self.over = over
        self.found = Optional[Versioned]()

    def run(mut self, mut session: Session) raises Fail:
        self.found = Optional[Versioned]()
        var params = List[PgValue]()
        params.append(value_text(self.key))
        params.append(value_over(self.over))
        var rows = session.conn.query_prepared(session.st.get, params)
        if rows.__len__() > 0:
            self.found = Optional[Versioned](versioned(Row.read(rows, 0, 0)))


struct ManyCall(Call):
    """`Store.get_many`: one statement for all of the keys, so the rows are one
    snapshot of committed state."""

    var keys: List[String]
    var over: Optional[Int64]
    var found: List[Entry]

    def __init__(out self, keys: List[String], over: Optional[Int64]):
        self.keys = keys.copy()
        self.over = over
        self.found = List[Entry]()

    def run(mut self, mut session: Session) raises Fail:
        self.found = List[Entry]()
        var params = List[PgValue]()
        params.append(value_texts(self.keys))
        params.append(value_over(self.over))
        var rows = session.conn.query_prepared(session.st.get_many, params)
        for i in range(rows.__len__()):
            self.found.append(
                Entry(cell_text(rows, i, 0), versioned(Row.read(rows, i, 1)))
            )


struct ScanCall(Call):
    """`Store.scan_prefix`: the live rows under a prefix."""

    var prefix: String
    var over: Optional[Int64]
    var found: List[Entry]

    def __init__(out self, prefix: String, over: Optional[Int64]):
        self.prefix = prefix.copy()
        self.over = over
        self.found = List[Entry]()

    def run(mut self, mut session: Session) raises Fail:
        self.found = List[Entry]()
        var rest = List[PgValue]()
        rest.append(value_over(self.over))
        var rows = session.st.scan.query(session.conn, self.prefix, rest)
        for i in range(rows.__len__()):
            self.found.append(
                Entry(cell_text(rows, i, 0), versioned(Row.read(rows, i, 1)))
            )


def _edge_of(span: KeySpan) -> Int:
    """How the span's upper side is bounded."""
    if span.upper.is_included():
        return EDGE_INCLUDED
    if span.upper.is_excluded():
        return EDGE_EXCLUDED
    return EDGE_OPEN


struct RangeCall(Call):
    """`Store.scan_range`: one statement of the span's shape."""

    var shape: RangeShape
    var over: Optional[Int64]
    var take: Int64
    var lower: String
    # The upper key, when that side is bounded.
    var upper: Optional[String]
    var found: List[Entry]

    def __init__(
        out self,
        shape: RangeShape,
        over: Optional[Int64],
        take: Int64,
        lower: String,
        upper: Optional[String],
    ):
        self.shape = shape
        self.over = over
        self.take = take
        self.lower = lower.copy()
        self.upper = upper.copy()
        self.found = List[Entry]()

    def run(mut self, mut session: Session) raises Fail:
        self.found = List[Entry]()
        var params = List[PgValue]()
        params.append(value_over(self.over))
        params.append(value_int8(self.take))
        params.append(value_text(self.lower))
        if self.upper:
            params.append(value_text(self.upper.value()))
        var rows = session.conn.query_prepared(
            session.st.ranges[self.shape.index()], params
        )
        for i in range(rows.__len__()):
            self.found.append(
                Entry(cell_text(rows, i, 0), versioned(Row.read(rows, i, 1)))
            )


def range_call(
    span: KeySpan, scan: ScanRange, over: Optional[Int64]
) -> RangeCall:
    """The call that reads `scan`, whose span is `span`."""
    var limit = scan.limit
    if limit < 1:
        limit = 1
    var take = Int64.MAX
    if limit < Int(Int64.MAX):
        take = Int64(limit) + 1
    var upper = Optional[String]()
    if not span.upper.is_unbounded():
        upper = Optional[String](span.upper.key())
    return RangeCall(
        RangeShape(
            span.lower_included, _edge_of(span), scan.direction.is_reverse()
        ),
        over,
        take,
        span.lower_key,
        upper,
    )


struct ChangesCall(Call):
    """`Store.changes`: the head, the feed rows after a revision up to it, and
    the feed's floor."""

    var after: Int64
    var take: Int64
    var sequence: Bool
    # The head every revision up to which has committed (the largest number
    # under the sequence flaw, which has none).
    var head: Int64
    # The floor of the feed (0 under the sequence flaw).
    var floor: Int64
    # How many feed rows the statement answered, the unknown kinds included.
    var count: Int
    # The revision of the last feed row read, skipped ones included.
    var last: Int64
    var rows: List[Change]

    def __init__(out self, after: Int64, take: Int64, sequence: Bool):
        self.after = after
        self.take = take
        self.sequence = sequence
        self.head = 0
        self.floor = 0
        self.count = 0
        self.last = after
        self.rows = List[Change]()

    def run(mut self, mut session: Session) raises Fail:
        self.rows = List[Change]()
        self.count = 0
        self.last = self.after
        # The head first: every revision up to it has committed, so the rows
        # read next include all of them.
        if self.sequence:
            self.head = Int64.MAX
        else:
            var head = session.conn.query_prepared(
                session.st.head_read, List[PgValue]()
            )
            self.head = cell_int8(head, 0, 0)
        var params = List[PgValue]()
        params.append(value_int8(self.after))
        params.append(value_int8(self.head))
        params.append(value_int8(self.take))
        var feed = session.conn.query_prepared(session.st.changes, params)
        for i in range(feed.__len__()):
            var rev = cell_int8(feed, i, 0)
            self.last = rev
            self.count += 1
            var kind = cell_int2(feed, i, 2)
            var event = Event.expire()
            if kind == 0:
                var value = cell_opt_bytes(feed, i, 3)
                if value:
                    event = Event.put(value.take())
                else:
                    event = Event.put(List[UInt8]())
            elif kind == 1:
                event = Event.delete()
            elif kind != 2:
                # A newer release wrote it: skip it, and the cursor still
                # passes it.
                continue
            var number = UInt64(0)
            if rev > 0:
                number = UInt64(rev)
            self.rows.append(
                Change(Revision(number), cell_text(feed, i, 1), event^)
            )
        # The floor after the rows: a trim that commits between the two can
        # only make this read stale, never let it return a feed with a hole.
        if self.sequence:
            self.floor = 0
        else:
            var floor = session.conn.query_prepared(
                session.st.floor, List[PgValue]()
            )
            self.floor = cell_int8(floor, 0, 0)


struct HeadCall(Call):
    """`Store.head`: the committed head."""

    var head: Int64

    def __init__(out self):
        self.head = 0

    def run(mut self, mut session: Session) raises Fail:
        var rows = session.conn.query_prepared(
            session.st.head_read, List[PgValue]()
        )
        self.head = cell_int8(rows, 0, 0)


struct NowCall(Call):
    """`Store.now` without an injected clock: the database's clock."""

    var us: Int64

    def __init__(out self):
        self.us = 0

    def run(mut self, mut session: Session) raises Fail:
        var params = List[PgValue]()
        params.append(value_over(Optional[Int64]()))
        var rows = session.conn.query_prepared(session.st.now, params)
        self.us = cell_int8(rows, 0, 0)


struct SendCall(Call):
    """`Store.notify`: one `pg_notify` for each notice, in one statement."""

    var channels: List[String]
    var payloads: List[String]

    def __init__(out self, notices: List[Notice]):
        self.channels = List[String]()
        self.payloads = List[String]()
        for i in range(len(notices)):
            self.channels.append(notices[i].channel.copy())
            self.payloads.append(notices[i].payload.copy())

    def run(mut self, mut session: Session) raises Fail:
        var params = List[PgValue]()
        params.append(value_texts(self.channels))
        params.append(value_texts(self.payloads))
        _ = session.conn.execute_prepared(session.st.notify, params)


def changes_of(call: ChangesCall, after: Revision, limit: Int) -> Changes:
    """The page the rows of `call` make: a page that is not full has reached
    the head; a full one resumes after its last row read, a skipped one
    included."""
    var last = UInt64(0)
    if call.last > 0:
        last = UInt64(call.last)
    if call.count < limit and not call.sequence:
        var head = UInt64(0)
        if call.head > 0:
            head = UInt64(call.head)
        var cursor = Revision(head)
        if after.n > head:
            cursor = after
        return Changes(call.rows.copy(), cursor)
    var cursor = Revision(last)
    if call.count == 0:
        cursor = after
    return Changes(call.rows.copy(), cursor)
