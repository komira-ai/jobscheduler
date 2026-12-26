# js_config

The server's configuration, in Mojo (`docs/design/mojo-jobscheduler.md`, step J25): the port of js-lease-server's
flags (on komira's `cli_flags`), its `--config` file and its pool file (`--agent-pool-config`, on komira's `toml`).
Every flag and key of the Rust release is known, and every refusal and warning is the Rust release's, word for word.
A refusal of a flag or a key names it, and the process exits with status 2, the status of a bad flag. A part this
release does not serve yet (an elastic pool, a `[budget]` that holds a provider kind, `[[machine_provider]]`, `[[platform]]`, a live-log sink, an
alert webhook, a Postgres store) is refused by name, the same way, so a server whose configuration asks for one stays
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
