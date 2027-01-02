# js_config

The server's configuration, in Mojo (`docs/design/mojo-jobscheduler.md`, step J25): the port of js-lease-server's
flags (on komira's `cli_flags`), its `--config` file and its pool file (`--agent-pool-config`, on komira's `toml`).
Every flag and key of the Rust release is known, and every refusal and warning is the Rust release's, word for word.
A refusal of a flag or a key names it, and the process exits with status 2, the status of a bad flag. A part this
release does not serve yet (an elastic pool, a `[budget]` that holds a provider kind, `[[machine_provider]]`, `[[platform]]`, a live-log sink, an
alert webhook) is refused by name, the same way, so a server whose configuration asks for one stays
on the Rust release.

A duration is a `UInt64` of milliseconds. A module per part, and a name is imported from its module.

The examples below are built and run as tests with the package.

## A start's command line

`configure` reads the arguments after the program's name into a `ServerConfig`, or refuses them with a `Refused`:
the text to print, the exit status, and whether it goes to standard output (the help and the version) or to
standard error. `HostFiles` reads the token, client and pool files from the host, each secret one only when it is the
server's own private file.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_config.program import configure
from js_config.secret import HostFiles

var args = List[String]()
args.append("--bogus")
var status = -1
var to_stdout = True
var text = String()
try:
    _ = configure(args, "1.2.3", HostFiles())
except e:
    status = e.exit_status
    to_stdout = e.to_stdout
    text = e.text.copy()
assert_equal(status, 2)
assert_false(to_stdout)
assert_true(text.startswith("error: unexpected argument '--bogus' found"))
```

## A pool file

`parse_pool_file` reads the text of a pool file into the pool's settings, with the defaults of the wire: a heartbeat
every 5 seconds and a host lost after 15 seconds of silence.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_config.pool_file import parse_pool_file

var file = parse_pool_file(
    "name = \"mac\"\nclass = \"mac-host\"\nmax_machines = 4\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n"
)
assert_equal(file.pool.name.as_str(), "mac")
assert_equal(file.pool.max_machines.value(), UInt64(4))
assert_equal(file.pool.heartbeat_interval_ms, UInt64(5000))
assert_equal(file.pool.grace_ms, UInt64(15000))
```

## A refusal

A `StartupError` names the flag or the place of the field at fault, and the reason. The process prints it after
`js-lease-server: ` and exits with `EXIT_REFUSED`.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_config.refusal import EXIT_REFUSED, StartupError

assert_equal(String(StartupError.at("server.listen", "required")), "server.listen: required")
assert_equal(String(StartupError.new("--tick", "must be a positive duration")), "--tick: must be a positive duration")
assert_equal(EXIT_REFUSED, 2)
```

## The store setting

`--store` (or `server.store`) names a file of one line: `sqlite:<absolute path>` (taken only with the SQLite gate,
`--allow-sqlite-store` or `server.allow_sqlite_store`), or `postgres://...` or `postgresql://...`. A `StoreSetting`
is the SQLite file (`sqlite_path`) or, when `is_postgres()`, the connection (`postgres`: js_state's `PostgresConfig`,
parsed at configuration time and named `js-lease-server`, so the caller opens the store with it as it is). A URL that
does not parse is refused as `--store: <file>: the connection URL does not parse`, and no refusal and no printing of
the setting ever shows the URL.

```mojo module
from std.testing import assert_equal, assert_true
from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_config.store import store_from_flags


struct One(SecretFiles, Copyable, Movable):
    var text: String

    def __init__(out self, text: String):
        self.text = text

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        var bytes = List[UInt8]()
        bytes.extend(self.text.as_bytes())
        return bytes^

    def read_plain(self, path: String) raises BadValue -> String:
        return self.text.copy()


def main() raises:
    var store = store_from_flags(String("/etc/js/store"), False, One("postgres://svc@db.example/state\n")).value().copy()
    assert_true(store.is_postgres())
    assert_equal(store.postgres.value().application_name(), "js-lease-server")

    var said = String()
    try:
        _ = store_from_flags(String("/etc/js/store"), False, One("postgres://svc@db.example:port/state\n"))
    except e:
        said = String(e)
    assert_equal(said, "--store: /etc/js/store: the connection URL does not parse")
```

## The store file the update hook reads

The hook runs as root and reads the server's store file as it is, not as the server's own start reads it.
`read_hook_store_file` gives the bytes of an owner-only regular file (at most `HOOK_STORE_MAX` of them), or refuses with
the system's words and never the content. `hook_store_target` reads the one line of those bytes into a `HookStore`: a
`sqlite:` file (the hook only probes it) or a Postgres URL, left for the hook's own package to parse.

```mojo module
from std.testing import assert_equal, assert_true
from std.tempfile import mkdtemp
from js_config.secret import read_hook_store_file
from js_config.store import HookStore, hook_store_target


def why_refused(path: String) -> String:
    try:
        _ = read_hook_store_file(path)
    except e:
        return e.reason.copy()
    return String("accepted")


def main() raises:
    assert_equal(why_refused(mkdtemp() + "/store"), "No such file or directory (os error 2)")

    var sqlite = List[UInt8]()
    sqlite.extend("sqlite:/var/lib/js/state.db\n".as_bytes())
    var target = hook_store_target(sqlite, "/etc/js/store")
    assert_true(target.is_sqlite)
    assert_equal(target.value, "/var/lib/js/state.db")

    var postgres = List[UInt8]()
    postgres.extend("postgres://svc@db.example/state\n".as_bytes())
    assert_true(hook_store_target(postgres, "/etc/js/store") == HookStore(False, "postgres://svc@db.example/state"))

    var refused = False
    try:
        _ = hook_store_target(List[UInt8](), "/etc/js/store")
    except e:
        refused = e.flag == "--store"
    assert_true(refused)
```
