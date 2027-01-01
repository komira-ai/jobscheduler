# js_state

The state store of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, steps J9 and J10): the port of the Rust
crate `js-state`. The scheduler writes every change through the `Store` trait: compare-and-set
per key with a version (C1), atomic transactions over several keys (C2), counters that never go back (C3), keys a
time to live expires by the store's own clock (C4), ordered prefix scans and a change feed a poller resumes without
skipping a row (C5), acknowledgements that survive a restart (C6), group commit (C7) and bounded range scans that page
with a resume token (C8). The suite that holds a back end to those clauses is `js_state_conformance`.

Three back ends implement it: `Fake`, in memory, the executable spec (built with a `Flaw`, it breaks one clause on
purpose, so the suite can show it fails); `js_state.sqlite.SqliteStore`, one SQLite file in WAL mode with one
writer, which reads and writes the files the Rust store does; and `js_state.postgres.PostgresStore`, on komira's
`db_postgres`, which reads and writes the tables and rows the Rust Postgres back end does (`kv`, `feed`, `counters`
and `head`, with the same migrations, which also create `writer_generation`), with LISTEN/NOTIFY, `sslmode` and the
session time limits. A
store's calls take it immutably, so threads share one store. Time is the store's clock: komira's `ManualClock` in
tests, `SystemClock` in a server.

The examples below are built and run as tests with the package.

## A compare-and-set

A key created only when absent, then updated only at the version read:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Txn

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
assert_true(store.txn(Txn().put("jobs/1", "queued", Cond.absent())).is_ok())
assert_true(store.txn(Txn().put("jobs/1", "again", Cond.absent())).is_err())
var row = store.get("jobs/1").value().copy()
assert_true(store.txn(Txn().put("jobs/1", "running", Cond.version(row.version))).is_ok())
assert_equal(len(store.scan_prefix("jobs/")), 1)
```

## The change feed

Every put and delete is one row of the feed, in revision order, and a poller resumes from the cursor it was given:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Revision, Txn

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
_ = store.txn(Txn().put("a", "1", Cond.any()).put("b", "2", Cond.any()))
_ = store.txn(Txn().delete("a", Cond.any()))
var page = store.changes(Revision.ZERO, 2)
assert_equal(len(page.rows), 2)
var rest = store.changes(page.cursor, 10)
assert_equal(len(rest.rows), 1)
assert_true(rest.rows[0].event.is_delete())
```

## Opening a state file

`SqliteStore.open` opens the file, creating it when absent, and moves its epoch one past the last open's, so a daemon
that sees a new epoch knows the leases of the old one are dead. One store holds a file at a time: a second open is
refused as locked while the first lives, and once the first is gone the file opens again and its revisions go on:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.tempfile import mkdtemp
from clock import ManualClock
from js_state import Cond, Revision, Txn
from js_state.sqlite import Options, SqliteStore

var path = mkdtemp() + "/state.db"
var store = SqliteStore[ManualClock].open(path, ManualClock(), Options.default())
assert_equal(store.epoch(), UInt64(1))
var first = store.txn(Txn().put("jobs/1", "queued", Cond.absent()))
assert_true(first.is_ok())
assert_true(first.commit().revision == Revision(UInt64(1)))
var text = String("queued")
var want = List[UInt8]()
want.extend(Span(text.as_bytes()))
assert_true(store.get("jobs/1").value().value == want)

var locked = False
try:
    _ = SqliteStore[ManualClock].open(path, ManualClock(), Options.default())
except e:
    locked = e.is_locked()
assert_true(locked)

# A value lives to its last use, so the first store is dropped by hand.
_ = store^
var again = SqliteStore[ManualClock].open(path, ManualClock(), Options.default())
assert_equal(again.epoch(), UInt64(2))
assert_true(again.get("jobs/1").value().value == want)
var next = again.txn(Txn().put("jobs/2", "queued", Cond.absent()))
assert_true(next.commit().revision == Revision(UInt64(2)))
```

## A backup

`backup(db, out)` writes a consistent copy of `db` to `out`, which must not exist, while the store goes on writing: one
read transaction, so the copy holds exactly the commits up to some revision. The copy is one file, and the returned
`Summary` is what `check_backup` reads from it (the epoch, the head revision and the number of keys), which is the
check a restore makes first:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.tempfile import mkdtemp
from clock import ManualClock
from js_state import Cond, Txn
from js_state.sqlite import Options, SqliteStore, backup, check_backup

var dir = mkdtemp()
var store = SqliteStore[ManualClock].open(
    dir + "/state.db", ManualClock(), Options.default()
)
_ = store.txn(Txn().put("a", "1", Cond.any()))
_ = store.txn(Txn().put("b", "2", Cond.any()))

var summary = backup(dir + "/state.db", dir + "/backup.db")
assert_equal(String(summary), "Summary { epoch: 1, head: 2, keys: 2 }")
assert_true(check_backup(dir + "/backup.db") == summary)
```

## A restore

`restore(backup, dest)` replaces the state file `dest` with a copy of a backup. It is offline: it takes the file's lock,
so it is refused while a store holds `dest`. The epoch of the restored file is one past the larger of the backup's and
the replaced file's, and is returned, so a restored file cannot resume leases the replaced one issued; the next open
moves it once more:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.tempfile import mkdtemp
from clock import ManualClock
from js_state import Cond, Txn
from js_state.sqlite import Options, SqliteStore, backup, restore

var dir = mkdtemp()
var db = dir + "/state.db"
var store = SqliteStore[ManualClock].open(db, ManualClock(), Options.default())
_ = store.txn(Txn().put("kept", "1", Cond.any()))
_ = backup(db, dir + "/backup.db")
_ = store.txn(Txn().put("later", "2", Cond.any()))

var refused = False
try:
    _ = restore(dir + "/backup.db", db)
except e:
    refused = e.is_locked()
assert_true(refused)

_ = store^
assert_equal(restore(dir + "/backup.db", db), UInt64(2))
var reopened = SqliteStore[ManualClock].open(db, ManualClock(), Options.default())
assert_equal(reopened.epoch(), UInt64(3))
assert_true(Bool(reopened.get("kept")))
assert_false(Bool(reopened.get("later")))
```

## Counters and time to live

A `next` operation gives the next value of a counter, and values never go back, whether one transaction takes several or
a later one takes more. A `put_ttl` key lives for the given nanoseconds of the store's own clock and is then gone for
every read, and `reap_expired` removes it and writes its `Expire` row to the feed:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Revision, Txn

var clock = ManualClock()
var store = Fake.with_flaw(clock.copy(), Flaw.NONE)
var both = store.txn(Txn().next("seq").next("seq"))
var values = both.commit().counters.copy()
assert_equal(len(values), 2)
assert_true(values[1] > values[0])
var later = store.txn(Txn().next("seq"))
assert_true(later.commit().counters[0] > values[1])

var ttl = UInt64(10) * UInt64(1_000_000_000)
_ = store.txn(Txn().put_ttl("lease", "x", ttl, Cond.any()))
assert_true(Bool(store.get("lease")))
clock.advance_ns(ttl)
assert_false(Bool(store.get("lease")))
assert_equal(store.reap_expired(), 1)
var feed = store.changes(Revision.ZERO, 100).rows.copy()
assert_true(feed[len(feed) - 1].event.is_expire())
```

## Range scans, batched reads and trimming the feed

`scan_range` returns one page of the live keys under a prefix, within bounds, forward or reverse, with a `ResumeToken`
while more keys follow; `ScanRange.resume` turns the token into the next request. `get_many` reads several keys in key
order, `head` tells the newest feed revision, and `trim_feed` drops old feed rows, after which a poller whose cursor is
below the trim point is told it is stale instead of being given a feed with a hole:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_state import Bound, Cond, Fake, Flaw, Revision, ScanRange, Txn

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
_ = store.txn(
    Txn().put("k/a", "1", Cond.any()).put("k/b", "2", Cond.any()).put("k/c", "3", Cond.any())
)
var scan = ScanRange.new("k/", 2)
var page = store.scan_range(scan)
assert_equal(len(page.rows), 2)
assert_equal(page.rows[1].key, String("k/b"))
assert_equal(page.resume.value().key(), String("k/b"))
var last = store.scan_range(scan.resume(page.resume.value()))
assert_equal(len(last.rows), 1)
assert_false(Bool(last.resume))

var newest = store.scan_range(ScanRange.new("k/", 1).reverse())
assert_equal(newest.rows[0].key, String("k/c"))
var inner = store.scan_range(
    ScanRange.new("k/", 10).with_lower(Bound.excluded("k/a")).with_upper(Bound.included("k/b"))
)
assert_equal(len(inner.rows), 1)
assert_equal(inner.rows[0].key, String("k/b"))

assert_equal(len(store.get_many([String("k/c"), String("k/a"), String("none")])), 2)
assert_true(Bool(store.head()))
assert_equal(store.trim_feed(Revision(UInt64.MAX)), UInt64(3))
var stale = False
try:
    _ = store.changes(Revision.ZERO, 10)
except e:
    stale = e.is_stale_cursor()
assert_true(stale)
```

## The wall clock

`SystemClock` reads the Unix epoch and never goes back, so an expiry kept on disk means the same after a restart. A
`SqliteStore` on it expires a key by the real time:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from std.tempfile import mkdtemp
from js_state import Cond, StoreTime, SystemClock, Txn
from js_state.sqlite import Options, SqliteStore

var clock = SystemClock()
var first = StoreTime.of(clock)
assert_true(first.ns > UInt64(1_700_000_000) * UInt64(1_000_000_000))
assert_true(StoreTime.of(clock) >= first)

var store = SqliteStore[SystemClock].open(mkdtemp() + "/state.db", clock.copy(), Options.default())
var ttl = UInt64(3600) * UInt64(1_000_000_000)
assert_true(store.txn(Txn().put_ttl("lease", "x", ttl, Cond.any())).is_ok())
assert_true(Bool(store.get("lease")))
```

## A store several frontends share

`share` marks the generation row of a store with `shared-writers`, so frontends that do not fence one another open it
together, and a build that takes generations refuses to start on it. Sharing twice writes nothing the second time:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Fake, Flaw, GENERATION, share, shared_writers

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
share(store)
var head = store.head().value()
share(store)
assert_true(store.get(String(GENERATION)).value().value == shared_writers())
assert_true(store.head().value() == head)
```

## The writer lock

`WriterLock.acquire` takes the lock of a state file once, without waiting, so a process can know it is the only writer
before it does anything else; a second acquire is refused as held. `SqliteStore.open_locked` adopts the lock, so the file
stays locked from before the open until the store is dropped, with no gap another process could take it in, and
`StoreLock.is_held` says whether anything holds a file's lock now:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.tempfile import mkdtemp
from clock import ManualClock
from js_state import WriterLock
from js_state.sqlite import Options, SqliteStore, StoreLock

var path = mkdtemp() + "/state.db"
assert_false(StoreLock.is_held(path))
var lock = WriterLock.acquire(path)
assert_true(StoreLock.is_held(path))

var held = False
try:
    _ = WriterLock.acquire(path)
except e:
    held = e.is_held()
assert_true(held)

var store = SqliteStore[ManualClock].open_locked(path, lock^, ManualClock(), Options.default())
assert_true(StoreLock.is_held(path))
# Mojo ends a value after its last use: the store holds the lock until here.
assert_equal(store.epoch(), UInt64(1))
_ = store^
assert_false(StoreLock.is_held(path))
```

## A Postgres configuration

`PostgresConfig.parse` reads the `postgres://` URL of the Postgres back end: the host, port, user and database, and
`sslmode`. The schema, the pool's size and the session time limits start at the Rust back end's defaults, and every
new session sets the server's limits with `Timeouts.session_sql()`. The URL names one host on TCP. A Unix socket,
several hosts, or a verify mode with no root certificate are refused by name, before any connection:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_state.postgres import PostgresConfig, TlsMode

var config = PostgresConfig.parse("postgres://svc@db.example:5433/state?sslmode=require")
assert_equal(config.host(), "db.example")
assert_equal(config.port(), UInt16(5433))
assert_equal(config.dbname().value(), "state")
assert_true(config.tls_mode() == TlsMode.REQUIRE)
assert_equal(config.schema(), "kbf_state")
assert_equal(
    config.timeouts().session_sql(),
    "SET statement_timeout = 30000; SET idle_in_transaction_session_timeout = 60000",
)

var socket = False
try:
    _ = PostgresConfig.parse("postgres:///state?host=/run/postgresql")
except e:
    socket = e.is_unix_socket()
assert_true(socket)

var no_root = False
try:
    _ = PostgresConfig.parse("postgres://db.example/state?sslmode=verify-full")
except e:
    no_root = e.is_no_root_cert()
assert_true(no_root)
```

## Who is serving, for the update hook

The hook asks who holds a store without taking it. For a SQLite file, `recorded_holder` reads the token in the lock file
beside it (none when there is no lock file), and `live_holder` drops a token that is empty or names a process that does not
exist. For Postgres, `js_state.postgres.serving.probe` reads the oldest session under the server's application name from
`pg_stat_activity`; it needs a database, so no example here runs it, and a failure of it is a `ProbeFailed` whose text carries
neither the URL nor the password.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.tempfile import mkdtemp
from js_state.postgres.serving import ProbeFailed
from js_state.sqlite.`guard` import live_holder, recorded_holder

assert_false(Bool(live_holder("")))
assert_false(Bool(live_holder("4194305@1700000000000000")))
assert_equal(live_holder("not-a-pid").value(), "not-a-pid")
assert_false(Bool(recorded_holder(mkdtemp() + "/state.db")))
assert_equal(String(ProbeFailed("the server refused (SQLSTATE 28P01)")), "the server refused (SQLSTATE 28P01)")
```
