# =============================================================================
# statements.mojo: the statements every session of the Postgres store runs,
# prepared once per connection, and the C8 range shapes.
#
# The port of `Statements`, `UnderPrefix`, `Edge`, `RangeShape` and `now_sql`
# of crates/js-state/src/postgres/session.rs. The statement texts are Rust's,
# byte for byte: they are the contract of the rows the store reads and writes.
# Table names resolve through the session's `search_path`, which is the store's
# schema.
#
# Differences from the Rust code:
# - `claim` and `claim_waiting` (the statements of `PostgresStore::claim`) are
#   not prepared: this port has no `claim` (the decided claim, `claim_decide`,
#   locks its rows with `claim_keys`).
# - `notify` is a statement here: Rust sends a write's notices with
#   `Client::execute(&str)`, which prepares and drops the statement at each
#   call; komira's client has no way to drop one, so the statement is prepared
#   once per session.
# - `UnderPrefix.query` takes its extra parameters as a list of komira
#   `PgValue`s and runs on the session's `Conn`, which raises a `Fail`.
# - Prepared statements are komira's `PreparedStatement`; a parameter's type is
#   the one the server infers from the statement (the casts in the texts), and
#   an array is sent as its binary body.
# =============================================================================

from db_postgres.wire.pg_statement import PreparedStatement
from db_postgres.wire.pg_types import PgRows, PgValue

from ..scan import successor
from .conn import Conn
from .fail import Fail
from .rows import value_text

# The sending of notices (`listen.rs`): one `pg_notify` for each channel and
# payload, in order.
comptime SEND_SQL = (
    "SELECT pg_notify(c, p) FROM unnest($1::text[], $2::text[]) AS n(c, p)"
)


def now_sql(n: Int) -> String:
    """The time of the store's clock in microseconds since the Unix epoch, as
    SQL: the value of parameter `$n` when it is not NULL (a test's injected
    clock), else the database's own `clock_timestamp()` (`now()` is the
    transaction's start time, which a long batch would judge expiry by)."""
    return (
        String("COALESCE($")
        + String(n)
        + "::bigint, floor(extract(epoch from clock_timestamp()) * 1000000)"
        "::bigint)"
    )


# How the upper side of a C8 span is bounded (Rust's `Edge`); the lower side is
# always a key, so it is only included or excluded.
comptime EDGE_INCLUDED: Int = 0
comptime EDGE_EXCLUDED: Int = 1
comptime EDGE_OPEN: Int = 2

# The number of C8 statement shapes: two lower sides, three upper sides, two
# directions.
comptime RANGE_SHAPES: Int = 12


struct RangeShape(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The shape of a C8 statement: whether the span's lower key is included,
    how its upper side is bounded (`EDGE_*`), and which way the scan walks.
    Each shape has its own prepared statement, so the planner sees plain range
    conditions on the primary key and walks its index from the right end."""

    var lower_included: Bool
    var upper: Int
    var reverse: Bool

    def __init__(out self, lower_included: Bool, upper: Int, reverse: Bool):
        self.lower_included = lower_included
        self.upper = upper
        self.reverse = reverse

    @staticmethod
    def at(place: Int) -> RangeShape:
        """The shape whose statement sits at `place` of the prepared ranges
        (Rust's `RangeShape::ALL[place]`)."""
        return RangeShape(
            (place // 6) == 0, (place // 2) % 3, (place % 2) == 1
        )

    def index(self) -> Int:
        """Where this shape's statement sits in `Statements.ranges`: the
        inverse of `at`."""
        var lower = 0
        if not self.lower_included:
            lower = 1
        var back = 0
        if self.reverse:
            back = 1
        return lower * 6 + self.upper * 2 + back

    def sql(self, now: String) -> String:
        """The statement of this shape: `$1` the clock override is inside
        `now`, `$2` the limit, `$3` the lower key, `$4` the upper key when
        that side is bounded."""
        var lower = ">"
        if self.lower_included:
            lower = ">="
        var conditions = String(
            "(expires_us IS NULL OR expires_us > "
        ) + now + ") AND key " + lower + " $3"
        if self.upper == EDGE_INCLUDED:
            conditions += " AND key <= $4"
        elif self.upper == EDGE_EXCLUDED:
            conditions += " AND key < $4"
        var order = "ASC"
        if self.reverse:
            order = "DESC"
        return (
            String("SELECT key, value, version, expires_us FROM kv WHERE ")
            + conditions
            + " ORDER BY key "
            + order
            + " LIMIT $2"
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lower_included == other.lower_included
            and self.upper == other.upper
            and self.reverse == other.reverse
        )


struct UnderPrefix(Copyable, Movable):
    """A statement over the keys under a prefix, prepared in the two forms the
    prefix's span takes in the key column's `"C"` (byte) order: `key >= prefix
    AND key < successor`, where the successor is the least string past every
    key under the prefix, and `key >= prefix` alone for a prefix with none (the
    empty prefix, or one of only the largest character). The conditions bound
    the primary key's index on each side the span has, so the server walks only
    the prefix's keys, in a generic plan too."""

    # The prefix's successor is the last parameter.
    var bounded: PreparedStatement
    # The same statement without the upper bound and its parameter.
    var open: PreparedStatement

    def __init__(
        out self, var bounded: PreparedStatement, var open: PreparedStatement
    ):
        self.bounded = bounded^
        self.open = open^

    def query(
        self, mut conn: Conn, prefix: String, rest: List[PgValue]
    ) raises Fail -> PgRows:
        """Runs the form `prefix` needs with the parameters `$1` the prefix,
        then `rest`, then the prefix's successor when it has one."""
        var upper = successor(prefix)
        var params = List[PgValue]()
        params.append(value_text(prefix))
        for i in range(len(rest)):
            params.append(rest[i].copy())
        if upper:
            params.append(value_text(upper.value()))
            return conn.query_prepared(self.bounded, params)
        return conn.query_prepared(self.open, params)


def _prepare_under(
    mut conn: Conn, upper: Int, text: String
) raises Fail -> UnderPrefix:
    """Both forms of a statement under a prefix: `text` holds `{under}` where
    the condition on the key goes (Rust's `sql` closure); the prefix's
    successor is the parameter numbered `upper`."""
    var bounded = conn.prepare(
        text.replace("{under}", "key >= $1 AND key < $" + String(upper))
    )
    var open = conn.prepare(text.replace("{under}", "key >= $1"))
    return UnderPrefix(bounded^, open^)


struct Statements(Movable):
    """The statements every session runs, prepared once per connection."""

    # `$1` key, `$2` clock override: `value, version, expires_us` of a live
    # key.
    var get: PreparedStatement
    # `$1` keys, `$2` clock override: `key, value, version, expires_us` of each
    # of those keys that is live, in key order.
    var get_many: PreparedStatement
    # `$1` prefix, `$2` clock override (and `$3` the prefix's successor):
    # `key, value, version, expires_us` of the live keys under the prefix, in
    # key order.
    var scan: UnderPrefix
    # C8, one statement per `RangeShape` at `RangeShape.index`: `$1` clock
    # override, `$2` limit, `$3` the lower key, `$4` the upper key when that
    # side is bounded: `key, value, version, expires_us` of the live keys in
    # the span, in the shape's direction.
    var ranges: List[PreparedStatement]
    # `$1` clock override: the store's time.
    var now: PreparedStatement
    # The commit head, read without a lock.
    var head_read: PreparedStatement
    # `$1` how many revisions to take: moves the commit head past them and
    # returns the new head (the tail runs it under `LOCK TABLE head`).
    var head_move: PreparedStatement
    # `$1` keys, in key order: inserts a placeholder row for each key with
    # none, which reserves it, and locks the row of each key with one (`ON
    # CONFLICT DO UPDATE ... WHERE false` locks the conflicting row and changes
    # nothing); returns the keys it reserved.
    var reserve: PreparedStatement
    # `$1` keys, `$2` clock override: `key, value, version, expires_us` and the
    # store's time, of every one of those keys this transaction sees.
    var load: PreparedStatement
    # The tail's writes in one statement: `$1` to `$4` the feed rows'
    # revisions, keys, kinds and values; `$5` to `$8` the rows' keys, values,
    # versions and expiries; `$9` the keys whose rows (or placeholders) go.
    var write: PreparedStatement
    # `$1` counter: its new value.
    var counter: PreparedStatement
    # `$1` how many: that many values of the revision sequence, in order (only
    # the sequence flaw uses it).
    var seq: PreparedStatement
    # `$1` now: the keys the clock has expired, locked.
    var due: PreparedStatement
    # `$1` after, `$2` upper bound, `$3` limit: feed rows.
    var changes: PreparedStatement
    # `$1` the revision to trim through: deletes the feed rows at or below the
    # lesser of it and the committed head (every revision at or below it has
    # committed); how many rows go.
    var trim: PreparedStatement
    # The feed's floor: one below its oldest row, or the head when it has none.
    var floor: PreparedStatement
    # `$1` keys, `$2` now: the live rows of those keys, locked, skipping rows
    # another transaction holds.
    var claim_keys: PreparedStatement
    # `$1` channels, `$2` payloads: one `pg_notify` each.
    var notify: PreparedStatement

    def __init__(
        out self,
        var get: PreparedStatement,
        var get_many: PreparedStatement,
        var scan: UnderPrefix,
        var ranges: List[PreparedStatement],
        var now: PreparedStatement,
        var head_read: PreparedStatement,
        var head_move: PreparedStatement,
        var reserve: PreparedStatement,
        var load: PreparedStatement,
        var write: PreparedStatement,
        var counter: PreparedStatement,
        var seq: PreparedStatement,
        var due: PreparedStatement,
        var changes: PreparedStatement,
        var trim: PreparedStatement,
        var floor: PreparedStatement,
        var claim_keys: PreparedStatement,
        var notify: PreparedStatement,
    ):
        self.get = get^
        self.get_many = get_many^
        self.scan = scan^
        self.ranges = ranges^
        self.now = now^
        self.head_read = head_read^
        self.head_move = head_move^
        self.reserve = reserve^
        self.load = load^
        self.write = write^
        self.counter = counter^
        self.seq = seq^
        self.due = due^
        self.changes = changes^
        self.trim = trim^
        self.floor = floor^
        self.claim_keys = claim_keys^
        self.notify = notify^

    @staticmethod
    def prepare(mut conn: Conn) raises Fail -> Statements:
        """Prepares every statement on `conn`."""
        var now = now_sql(2)
        var ranges = List[PreparedStatement]()
        for place in range(RANGE_SHAPES):
            ranges.append(conn.prepare(RangeShape.at(place).sql(now_sql(1))))
        var get = conn.prepare(
            "SELECT value, version, expires_us FROM kv WHERE key = $1 AND"
            " (expires_us IS NULL OR expires_us > " + now + ")"
        )
        var get_many = conn.prepare(
            "SELECT key, value, version, expires_us FROM kv WHERE key ="
            " ANY($1::text[]) AND (expires_us IS NULL OR expires_us > "
            + now
            + ") ORDER BY key"
        )
        var scan = _prepare_under(
            conn,
            3,
            "SELECT key, value, version, expires_us FROM kv WHERE {under} AND"
            " (expires_us IS NULL OR expires_us > " + now + ") ORDER BY key",
        )
        var now_st = conn.prepare("SELECT " + now_sql(1))
        var head_read = conn.prepare("SELECT rev FROM head")
        var head_move = conn.prepare(
            "UPDATE head SET rev = rev + $1 RETURNING rev"
        )
        var reserve = conn.prepare(
            "INSERT INTO kv (key, value, version, expires_us) SELECT k,"
            " ''::bytea, 0, NULL FROM unnest($1::text[]) WITH ORDINALITY AS"
            " u(k, n) ORDER BY n ON CONFLICT (key) DO UPDATE SET version ="
            " kv.version WHERE false RETURNING key"
        )
        var load = conn.prepare(
            "SELECT key, value, version, expires_us, "
            + now
            + " FROM kv WHERE key = ANY($1::text[])"
        )
        var write = conn.prepare(
            "WITH fed AS (INSERT INTO feed (rev, key, kind, value) SELECT *"
            " FROM unnest($1::int8[], $2::text[], $3::int2[], $4::bytea[])),"
            " put AS (INSERT INTO kv (key, value, version, expires_us) SELECT"
            " * FROM unnest($5::text[], $6::bytea[], $7::int8[], $8::int8[])"
            " ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, version"
            " = EXCLUDED.version, expires_us = EXCLUDED.expires_us), gone AS"
            " (DELETE FROM kv WHERE key = ANY($9::text[])) SELECT 1"
        )
        var counter = conn.prepare(
            "INSERT INTO counters (name, value) VALUES ($1, 1) ON CONFLICT"
            " (name) DO UPDATE SET value = counters.value + 1 RETURNING value"
        )
        var seq = conn.prepare(
            "SELECT nextval('rev_seq') FROM generate_series(1, $1::int8) ORDER"
            " BY 1"
        )
        var due = conn.prepare(
            "SELECT key FROM kv WHERE expires_us IS NOT NULL AND expires_us <="
            " $1 ORDER BY key FOR UPDATE"
        )
        var changes = conn.prepare(
            "SELECT rev, key, kind, value FROM feed WHERE rev > $1 AND rev <="
            " $2 ORDER BY rev LIMIT $3"
        )
        var trim = conn.prepare(
            "DELETE FROM feed WHERE rev <= least($1::bigint, (SELECT rev FROM"
            " head))"
        )
        var floor = conn.prepare(
            "SELECT coalesce((SELECT min(rev) FROM feed) - 1, (SELECT rev FROM"
            " head))"
        )
        var claim_keys = conn.prepare(
            "SELECT key, value, version, expires_us FROM kv WHERE key ="
            " ANY($1::text[]) AND (expires_us IS NULL OR expires_us > $2)"
            " ORDER BY key FOR UPDATE SKIP LOCKED"
        )
        var notify = conn.prepare(SEND_SQL)
        return Statements(
            get^,
            get_many^,
            scan^,
            ranges^,
            now_st^,
            head_read^,
            head_move^,
            reserve^,
            load^,
            write^,
            counter^,
            seq^,
            due^,
            changes^,
            trim^,
            floor^,
            claim_keys^,
            notify^,
        )
