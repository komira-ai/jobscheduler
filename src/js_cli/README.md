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

## Where it differs from the Rust program

- Signals: komira reports one flag for SIGINT and SIGTERM, so a real `js job run` sees one signal (as SIGINT); SIGHUP
  is not caught and a second signal is not told from the first. The behaviour after a signal is tested with scripted
  signals.
- A write error to a descriptor has komira's text, not Rust's `io::Error` text.
- The client's deviations are those of `js_client` (see its README).
