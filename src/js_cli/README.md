# js_cli

The `js` command line, in Mojo (`docs/design/mojo-jobscheduler.md`, step J4): the port of the Rust crate `js-cli`. The
library `js_cli` holds all of it; the binary `js` (`main.mojo`) only forwards `main` to `main_program`.

- `run_with(args, stdout, stderr, services)`: the whole program over its arguments (those after the program's name),
  two `Output` streams and the `Services` it takes from outside; it returns the exit status and raises nothing.
- `Services`: the client of a command (`connect`), the pause of a loop (`waiter`), the signals of `job run`
  (`signals`), standard input (`stdin_text`), the files of the file system (`read_text`) and the random bytes of a
  drawn job id (`fill`). `SystemServices` is the real one; `ScriptedServices` answers from lists, for tests.
- `Output`: `FdOutput` writes to a descriptor, `MemoryOutput` to a buffer a copy of it shares.
- `parse_command_line`, `help_text`: the command line as clap reads it, and its help text byte for byte.
- `build_request`: the request of a command from its flags (and `--request`), merged and encoded once.
- `answer_text`, `answer_json`: an answer as text lines or proto3 JSON.
- `Failure`: the one line a failed command prints and the exit status it ends with.

The examples below are built and run as tests with the package.

## Running a command

A command over scripted services: the server answers `GetJob` once, and `js job get` prints the job as lines:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_proto.service import GetJobResponse
from js_cli import MemoryOutput, Reply, ScriptedClient, ScriptedServices, run_with

var replies = List[Reply]()
replies.append(Reply.of[GetJobResponse]('{"job":{"id":"j-1","state":"JOB_STATE_RUNNING"}}'))
var client = ScriptedClient()
client.script("GetJob", replies^)
var services = ScriptedServices()
services.clients.append(client^)

var args = List[String]()
for word in "job get --job-id j-1 --server http://localhost:7070 --token-file token".split(" "):
    args.append(String(word))
var stdout = MemoryOutput()
var stderr = MemoryOutput()
var status = run_with(args, stdout.copy(), stderr.copy(), services)
assert_equal(status, 0)
assert_equal(stdout.text(), "job.id: j-1\njob.state: running\n")
assert_equal(stderr.text(), "")
```

## A failure

A command that fails prints one line on stderr and exits with the status of its kind; here a missing `--server`:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_cli import MemoryOutput, ScriptedServices, run_with

var args = List[String]()
args.append("job")
args.append("list")
var stdout = MemoryOutput()
var stderr = MemoryOutput()
var services = ScriptedServices()
assert_equal(run_with(args, stdout.copy(), stderr.copy(), services), 2)
assert_equal(stderr.text(), "js: --server: is required\n")
```

## Build files

`buck2 build //src/js_cli:js_cli` builds the library and runs the tests and the examples above; `//src/js_cli:js` builds
the program. `test_data` carries the Rust program's goldens (the help texts and the command table) and komira's
throwaway TLS certificates for the stand-in server test.

`js --version` prints `js <version>`, the define `JS_VERSION` the program's build gives: the release's version in a
release (`-c js.release_version=X.Y.Z`), otherwise the workspace version of Cargo.toml, which the Rust program prints.

## The release

The release ships the program as komira ships one (`docs/design/mojo-jobscheduler.md`, step J5): `//src/js_cli:js_bundle`
is komira's bundle of it, the launcher `bin/js`, the program as `lib/glibc-hwcaps/x86-64-v3/libjs.so` and the libraries
it needs (Mojo's runtime and the C++ runtime) under `lib/`; `//src/js_cli:js_tarball` packs it as
`js-<version>-linux-x86_64.tar.gz`. The program links those libraries dynamically and ships them, where the Rust
programs of the release are static; it needs glibc 2.34 or newer and an x86-64-v3 CPU.

- `//src/js_cli:js_release` is the archive the release attaches: the tarball, written only once `js-mojo-release`
  (`crates/js-mojo-release`) passed it: every library an ELF file of it needs beyond glibc's is in it, every run path
  stays inside it, and its `bin/js --version` prints `js <version>` with an empty environment.
- `//src/js_cli:client_cases` runs the job service's client cases with this program against the real Rust
  `js-lease-server`, started with the install page's command line, beside the Rust `js`, whose answers are the
  reference: the same exit statuses, the same output (times aside) and the same failure lines, but for the refusal
  code the client cannot read (below).

The farm lane of a pull request builds both (`//:mojo`); the release builds `js_release` with its version and attaches
the archive next to the Rust `js` archives.

## Where it differs from the Rust program

- Signals: komira reports one flag for SIGINT and SIGTERM, so a real `js job run` sees one signal (as SIGINT); SIGHUP
  is not caught and a second signal is not told from the first. The behaviour after a signal is tested with scripted
  signals.
- A write error to a descriptor has komira's text, not Rust's `io::Error` text.
- The client's deviations are those of `js_client` (see its README).
