# js_lease_server

The program `js-lease-server` in Mojo (`docs/design/mojo-jobscheduler.md`, step J32). The library `js_lease_server`
holds all of it; the binary `js-lease-server` (`main.mojo`) only forwards `main` to `main_program`.

With the job service (`--job-listen`, or `server.job_listen`) it is the whole server, the composition root of steps
J26 to J31 (J32a): the store (Postgres or SQLite) and the job tables in it, the lanes of J26 sized at the start, the
agent routes over the job tables, the job port (the gateway and gRPC behind the bearer check), the tick loop and the
passes (placement, the bindings, the cordons), the callbacks, `/readyz`, `/healthz` and `/metrics`, the update hook,
the signals and the drain (`jobs.mojo`, `running.mojo`). Without it, it serves the readiness, health and metrics
routes only (`serve.mojo`). What it does not serve is refused by name at the start (`refuse.mojo`), so a server
whose configuration asks for it stays on the Rust release.

## What it serves

| Flag | Route | Answer |
|---|---|---|
| `--ready-listen` | `GET /readyz`, `GET /readyz/sizes` | `starting`, `ready`, `draining`; `nothing to teach` |
| `--listen` | `GET /healthz` | `ok`; with the job service, 503 `tick loop stopped` once the tick loop has stopped |
| `--listen` (job service on) | `POST /v1/agent/hello`, `POST /v1/agent/heartbeat` | the agent routes over the job tables; over TLS, with the host's client certificate; over plain HTTP, 401 `host-certificate-required` |
| `--listen` (job service on) | `POST /v1/agent/dispatch` | 409 `dispatch-not-served` (the long poll is not ported) |
| `--job-listen` | the gateway's routes and gRPC over HTTP/2 with prior knowledge | the job service, behind the bearer check |
| `--job-listen` (with `--tls-cert`) | the gateway's routes over TLS (HTTP/1.1) | the job service, behind the bearer check; no gRPC |
| `--metrics-listen` | `GET /metrics` | the text format; with the job service, the job and host families too |
| the verb `update-hook` | | the host's updater steps (`js_server_update_hook`) |

The start line of a server with the job service names the size of each lane, as J26 writes it:
`INFO js-lease-server: starting <version>: workers N, store 8, listen 1, pass 1`.

## What it refuses, by name

`job-store` (the verb); an IPv6 address of `--listen`, `--job-listen`, `--metrics-listen` or `--ready-listen`;
`server.agent_listen`; `--tls-cert` without `--agent-client-ca`; and, without the job service, `--tls-cert`,
`--agent-client-ca` and `--store`. Each is refused as `js-lease-server: <flag>: <what> is not served by this release
yet; the Rust release of js-lease-server serves it` with status 2, and stdout stays empty.

## Differences from the Rust program

- There is no in-memory store (Rust has none either); a SQLite store whose lock another process holds refuses the
  start at once, where Rust waits for the lock while `/readyz` answers `waiting`.
- Not ported: the status, operator, orphan, brake, absent-host and usage routes; the dispatch long poll, held
  replies and log grants; the store's health (`/healthz` does not answer `store unreachable`); the LISTEN reader of
  the other servers' notices (the Listen lane is idle); the poke of the placement poller after a submit (a job is
  placed by the next heartbeat's pass or the next tick); `/readyz/sizes` teaching.
- The lines the job tables, the store and the passes log (`LogSink`) are not filtered by `--log-level`.
- The job port is served on a thread of its own, one request at a time, and the plain HTTP listeners on the thread
  that watches the signals, one request at a time (komira's `HttpServer` is a poll loop); Rust serves each
  connection on a task of its own.
- Over TLS the job port serves the gateway on HTTP/1.1 and not gRPC: komira's server serves TLS only to its router,
  so the TLS job port is the agent listener's TLS stack, whose ALPN offers HTTP/1.1 (`job_routes`); the start logs
  `WARN the job port over TLS serves the gateway (HTTP/1.1) only`. Rust offers HTTP/2 (gRPC) and HTTP/1.1 there.
- The scrape's peer is the listener's own address: komira's server does not give a handler the peer of a connection,
  and `--metrics-listen` is refused unless its address is private.
- The scrape of a program with `--job-listen` writes its own work as zero: no blocking tasks, no queue-status
  writes, no Postgres tally and no head holds (`Work::now`, crates/js-lease-server/src/metrics/work.rs:33-40).
- komira never clears the SIGHUP flag, so a TLS reload is asked for once per process; without TLS it logs that there
  is nothing to reload.

## Modules

| Module | What it holds |
|---|---|
| `agent_routes` | `ProgramRoutes` (the agent routes over the job tables and `/healthz`), `PlainRoutes`, `Ticking` |
| `agents` | `Parts`, `tick`, the poller's `Agents`, `TickCall` (the store lane) and `PollWork` (the Pass lane) |
| `gate` | the phases of the readiness route |
| `job_routes` | `GatewayRoutes`: the gateway behind the bearer check, as routes of the TLS listener (the job port over TLS) |
| `job_thread` | `JobThread`: the job port on the thread `job-port`, drained there when it is stopped |
| `jobs` | `serve_with_jobs`: the readiness listener, the store and the job tables |
| `log` | the leveled lines on standard error |
| `plain_port` | `PlainPort`, a plain HTTP/1.1 listener stepped by its caller |
| `program` | `run_with`, the program over its arguments, streams, files, signals, hook and clock; `main_program` |
| `refuse` | the refusals by name |
| `routes` | `ListenRoutes`, `ReadyRoutes`, `MetricsRoutes`, `JobMetricsRoutes` |
| `running` | `Running`: the lanes, the agent side, the listeners, the callbacks, the loop and the drain |
| `serve` | the server without the job service: `start` binds the listeners; `serve` runs the loop and the drain |
| `signals` | `SignalSource`, `SystemSignals`, `ScriptedSignals` |
| `testing` | the in-memory files, the scripted hook and the loopback client of the tests |
| `version` | `VERSION`, what `--version` prints |

## Example

A start that asks for a store but not for the job service is refused by name:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from clock import MonotonicClock
from js_server_update_hook.verb import StringOutput
from js_lease_server import run_with
from js_lease_server.signals import ScriptedSignals
from js_lease_server.testing import MemoryFiles, ScriptedHook, start_args

var extra = List[String]()
extra.append("--store")
extra.append("/p/store")
extra.append("--allow-sqlite-store")
var signals = ScriptedSignals(0)
var out = StringOutput()
var err = StringOutput()
var status = run_with(start_args(extra), String("1.0.0"), MemoryFiles(), signals, ScriptedHook(), MonotonicClock(), out, err)
assert_equal(status, 2)
assert_equal(out.text, "")
assert_equal(
    err.text,
    "js-lease-server: --store: a store without the job service is not served by this release yet; the Rust release of js-lease-server serves it\n",
)
```
