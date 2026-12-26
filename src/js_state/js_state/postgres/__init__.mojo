"""`js_state.postgres`: the Postgres back end of the state store, in Mojo
(docs/design/mojo-jobscheduler.md, step J10).

The port of the module `postgres` of the Rust crate `js-state`
(crates/js-state/src/postgres): `PostgresStore`, which implements the `Store`
trait of `js_state` on a Postgres database through komira's `db_postgres`
client, the tables, migrations and rows of the Rust back end (the store keeps
kv, feed, counters and head, and the migrations also create
writer_generation, which no release reads; the rows are byte-compatible both
ways),
`PostgresConfig` (the URL, `sslmode` and `sslrootcert`, the schema, the pool's
size and the session `Timeouts`), LISTEN/NOTIFY (`Listener`, `Heard`, and
`Store.notify`), and, in `js_state.postgres.schema`, the installer's step
(`apply`, `current`, `embedded`) and its refusals.

The modules: `config` and `url` (the configuration), `fail` (how an error of
the client is read and told), `codec` (binary array bodies), `statements`,
`session`, `pool`, `run`, `tx`, `claim`, `pending`, `store` and `store_read`
(the store), `listen`, `schema`, `lint` and `migrations`. This package
re-exports the names a caller of the store uses; the schema runner's names are
imported from `js_state.postgres.schema`. The root package `js_state` does not
import it, as it does not import `js_state.sqlite`.

The public API holds no unsafe pointer: the store, its loans and a held
transaction share the session pool through an `ArcPointer`.
"""

from .config import (
    ConfigError,
    DEFAULT_MAX_CONNECTIONS,
    DEFAULT_SCHEMA,
    PostgresConfig,
    Timeouts,
    TlsMode,
)
from .listen import Heard, Listener
from .pending import Pending
from .store import Flaw, PostgresStore
