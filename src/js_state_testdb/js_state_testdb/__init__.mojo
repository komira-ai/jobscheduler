"""`js_state_testdb`: a Postgres server of its own for a test program of the state store.

A farm action has no database server. The tests of the Postgres back end of `js_state` start one with
`TestServer.start`: the pinned PostgreSQL build this package's BUCK file unpacks, staged into the test's directory
(`test_data`), run on 127.0.0.1 with SCRAM-SHA-256, until the `TestServer` is destroyed. `create_database` makes an
empty database on it, and `config_url` names one as the store's URL.

This package is for tests: nothing outside a test depends on it.
"""

from .server import PASSWORD, POSTGRES_DIR, TestServer, USER
