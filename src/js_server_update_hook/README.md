# js_server_update_hook

`js-lease-server update-hook`, the lease server's side of the host updater's hook contract, in Mojo
(`docs/design/mojo-jobscheduler.md`, step J32). It ports `crates/js-lease-server/src/update_hook/`.

```text
js-lease-server update-hook [--name=value ...] <prepare|cutover|verify|rollback|cleanup> [<artifact>] --params <file>
```

The updater runs one step per process and reads two things: the exit status and the last line of standard output, a
JSON object. Exit 0 is success, 1 failure, 75 deferred (nothing irreversible happened, try later) and 76 halt (no
version can repair this). The verb is answered before the server's flags are parsed and before any listener: a hook is
a short-lived root process of the updater, not a server.

An update restarts the server in place. There is no cordon of any host, no drain and no standby: `prepare` reads,
`cutover` stops the unit, waits for the store's writer lock to be let go, moves the release link and starts the unit,
and `verify` waits for a new process to hold the writer lock and answer `/healthz`.

## Modules

| Module | What it holds |
|---|---|
| `js_server_update_hook.reason` | `Reason`, the closed set of the reasons the last line gives, and `Report`, hostkeeper_hook's line over them |
| `js_server_update_hook.paths` | `components`, `same_path`, `starts_with` and `parent`: the path rules the hook takes from Rust's `Path` |
| `js_server_update_hook.args` | `Invocation`, `Flags` and `ArgsError`: the command line; `healthz_address` |
| `js_server_update_hook.params` | `Params` and `ParamsError`: the `--params` table, read by komira's `toml` |
| `js_server_update_hook.declaration` | `Declaration`, `Timeouts`, `MIN_TIMEOUTS` and the wait constants: the updater's declaration and the bounds the step timeouts are held to |

The examples below are built and run as tests with the package.

## The command line

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_server_update_hook.args import Invocation, ArgsError

var words = List[String]()
for word in "--unit=js.service prepare /opt/releases/2.0.0 --params /run/p.toml".split(" "):
    words.append(String(word))
var invocation = Invocation.parse(words)
assert_equal(invocation.flags.unit_or_default(), "js.service")
assert_equal(String(invocation.step.name()), "prepare")
assert_equal(invocation.artifact.value(), "/opt/releases/2.0.0")
assert_equal(invocation.params, "/run/p.toml")

var refused = False
try:
    _ = Invocation.parse(List[String]())
except e:
    refused = e == ArgsError.missing_step()
assert_true(refused)
```

## The reasons

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_server_update_hook.reason import Reason, Report

var report = Report.failure(Reason.NOT_SERVING, "/healthz answered 503")
assert_equal(
    report.to_line(),
    '{"class":"release","detail":"/healthz answered 503","promotion_pending":false,"reason":"not_serving","reversible":true}',
)
```

## The verb as the process runs it

The program asks `is_verb` of its whole command line (its name first) before it reads a flag. `run` takes the steps from a
`StepHost` and writes the last line to one output and the words for a person to another; `run_machine` is the same over this
machine's ports, writing to standard output and standard error. A command line no step can be run from ends with status 1 and
a `bad_args` line.

```mojo module
from std.testing import assert_equal, assert_false, assert_true
from js_server_update_hook.args import Invocation
from js_server_update_hook.done import Done
from js_server_update_hook.params import Params
from js_server_update_hook.verb import StepHost, StringOutput, is_verb, run


struct NoSteps(StepHost):
    def __init__(out self):
        pass

    def step(mut self, invocation: Invocation, params: Params) -> Done:
        return Done.success()


def main() raises:
    var serve = List[String]()
    serve.append("js-lease-server")
    assert_false(is_verb(serve))

    var args = List[String]()
    args.append("js-lease-server")
    args.append("update-hook")
    args.append("--unit=js.service")
    assert_true(is_verb(args))
    var out = StringOutput()
    var err = StringOutput()
    var host = NoSteps()
    assert_equal(run(args, out, err, host), 1)
    assert_true('"reason":"bad_args"' in out.text)
    assert_true(err.text.startswith("js-lease-server update-hook: "))
```
