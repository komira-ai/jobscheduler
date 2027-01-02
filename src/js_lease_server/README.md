# js_lease_server

The program `js-lease-server` in Mojo (`docs/design/mojo-jobscheduler.md`, step J32). The library `js_lease_server`
holds all of it; the binary `js-lease-server` (`main.mojo`) only forwards `main` to `main_program`.

It is a first slice of the Rust program: the command line, the update hook, the readiness, health and metrics routes,
the signals and the drain. What it does not serve is refused by name at the start (`refuse.mojo`), so a server whose
configuration asks for it stays on the Rust release.

## What it serves

| Flag | Route | Answer |
|---|---|---|
| `--ready-listen` | `GET /readyz`, `GET /readyz/sizes` | `starting`, `ready`, `draining`; `nothing to teach` |
| `--listen` | `GET /healthz` | `ok` |
| `--metrics-listen` | `GET /metrics` | the text format: the process, the work and `js_build_info` |
| the verb `update-hook` | | the host's updater steps (`js_server_update_hook`) |

## What it refuses, by name

`job-store` (the verb), `--job-listen`, `server.agent_listen`, `--tls-cert`, `--agent-client-ca`, `--store`,
and an IPv6 address of `--listen`, `--job-listen`, `--metrics-listen` or `--ready-listen`. Each is refused
as `js-lease-server: <flag>: <what> is not served by this release yet; the Rust release of js-lease-server serves it`
with status 2, and stdout stays empty.

## Differences from the Rust program

- There is no agent service, job service, store, tick loop or placement pass: `/healthz` is `ok` while the process runs,
  and `/metrics` holds no job or host family. The agents' routes on `--listen` answer 404.
- `--usage-db`, `--usage-off` and the other usage settings are accepted and have no effect: the program keeps no usage.
- One thread steps every listener (komira's `HttpServer` is a poll loop).
- The scrape's peer is the listener's own address: komira's server does not give a handler the peer of a connection,
  and `--metrics-listen` is refused unless its address is private.
- komira never clears the SIGHUP flag, so a reload is asked for once per process; without TLS it logs that there is
  nothing to reload.

## Modules

| Module | What it holds |
|---|---|
| `program` | `run_with`, the program over its arguments, streams, files, signals, hook and clock; `main_program` |
| `serve` | `start` binds the listeners and writes `ready on` and `listening on`; `serve` runs the loop and the drain |
| `routes` | `ListenRoutes`, `ReadyRoutes`, `MetricsRoutes` |
| `plain_port` | `PlainPort`, a plain HTTP/1.1 listener stepped by its caller |
| `gate` | the phases of the readiness route |
| `refuse` | the refusals by name |
| `signals` | `SignalSource`, `SystemSignals`, `ScriptedSignals` |
| `log` | the leveled lines on standard error |
| `testing` | the in-memory files, the scripted hook and the loopback client of the tests |

## Example

A start that asks for the job service is refused by name:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from clock import MonotonicClock
from js_server_update_hook.verb import StringOutput
from js_lease_server import run_with
from js_lease_server.signals import ScriptedSignals
from js_lease_server.testing import MemoryFiles, ScriptedHook, start_args

var extra = List[String]()
extra.append("--job-listen")
extra.append("127.0.0.1:0")
var signals = ScriptedSignals(0)
var out = StringOutput()
var err = StringOutput()
var status = run_with(start_args(extra), String("1.0.0"), MemoryFiles(), signals, ScriptedHook(), MonotonicClock(), out, err)
assert_equal(status, 2)
assert_equal(out.text, "")
assert_equal(
    err.text,
    "js-lease-server: --job-listen: the job service is not served by this release yet; the Rust release of js-lease-server serves it\n",
)
```
