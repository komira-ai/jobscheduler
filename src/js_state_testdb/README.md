# js_state_testdb

A Postgres server of its own for a test program of the state store (`docs/design/mojo-jobscheduler.md`, step J10).

A build farm action has no database server. The tests of the Postgres back end of `js_state` start one with
`TestServer.start()`: the pinned PostgreSQL build this package's BUCK file unpacks (`:postgres`), staged into the
test's directory as `postgres/` by the test's `test_data`. The server gets a cluster of its own in a new temporary
directory, one role, `USER`, with the throwaway password `PASSWORD`, SCRAM-SHA-256 as the only way in, and listens on
127.0.0.1 alone, at a port the kernel chose free. It is stopped when the `TestServer` is destroyed.
`create_database(name)` makes an empty database on it; `config(name)` is komira's client configuration of one and
`config_url(name)` its `postgres://` URL.

Each wait is on a condition and bounded by a count: the start waits until `postmaster.pid` says `ready`, the stop
until the server has exited. Nothing outside a test depends on this package.

The example below is built and run as a test with the package, against a server it starts.

## A server, a database and a query

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire.connection import PgConnection
from js_state_testdb import TestServer

var server = TestServer.start()
server.create_database("example")
assert_true(server.config_url("example").endswith("/example?sslmode=disable"))

var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
ref reactor = rt.reactor()
var conn = PgConnection.connect[BlockingRuntime[NoopSink]](reactor, server.config("example"))
var rows = conn.query[BlockingRuntime[NoopSink]](reactor, "SELECT current_database()")
assert_equal(rows.row(0).get_text(0), "example")
conn.close()
server.stop()
```
