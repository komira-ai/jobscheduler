# js_agent_service

The agent service of the lease server, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 2.2 and 3.2, step J27):
the agent routes for a server with no job tables, served over HTTP/1.1 and TLS with the host certificate. The port of
`crates/js-lease-server/src/agent_api.rs`, `agent_api/{dispatch,limit,refused}.rs`, `rate.rs`, `tls.rs` and the
agent listener of `listener.rs`.

| Module | What it holds |
|---|---|
| `js_agent_service.routes` | `Routes`, the trait a listener serves (`serve(request, host)`); `AgentRoutes`: hello, heartbeat and the dispatch poll over js_registry's `Registry`; `Request` (method, path, query, `Authorization` value, body), `BODY_LIMIT` |
| `js_agent_service.refused` | `Reply`, and the status and body of each refusal |
| `js_agent_service.limit` | `HelloLimiter`, the hello rate limit of each host's credential, and `retry_after` |
| `js_agent_service.listener` | `AgentListener[R: Routes, C]`: the TLS listener over any `Routes`, its connections and their limits |

The routes, each answered only to a client that presented a host certificate (else 401
`host-certificate-required`, before anything else):

| Route | Answer |
|---|---|
| `POST /v1/agent/hello` | the registry's `Welcome`, not cacheable; 429 `rate-limited` with `Retry-After` past the host's burst |
| `POST /v1/agent/heartbeat` | the registry's reply |
| `POST /v1/agent/dispatch` | the session checked as a heartbeat's, then 409 `dispatch-not-served`: no job tables serve it |

A body over 64 KiB is 413 `body-too-large`; one that does not decode is 400 with the route's code, never echoing it;
a message about another host than the certificate's is 403 `certificate-host-mismatch`; a refusal of the registry is
its status (400, 403, 409 or 503) and its code. Another path is 404 and another method 405, with no body.

The listener (`AgentListener.start`) takes its place in the server's drain (`js_server.drain.Drain.admit`) for each
connection, and holds at most `max_connections` at once: a connection past that waits in the kernel's backlog. It
starts one accept thread and a lane of `max_connections` connection threads, and adds none after. It checks the
handshake, the head, the body and the answer against their timeouts (`Limits`) on the clock it is given, closes a
connection after its `max_requests`-th answer, closes an idle connection once the drain began, stops accepting at the
first connection after the drain began (which closes with no answer) and closes every connection once the drain cut
what still runs. With a client CA, a client certificate must chain to it (the handshake's check) and be a
host certificate (`js_server.host_cert`): one that is not is closed with no answer; started with no client CA, the
listener asks for no certificate. `reload` serves a new certificate
and key to the connections accepted after it.

A listener on a port the kernel picks, serving komira's `localhost` certificate to the clients of a test host CA
(`js_server.testing.HostCa`, issued in memory and written to a temporary file); a reload to another certificate, and
the drain and stop that end it:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from async_rt.reactor.socket_setup import inet_loopback_be
from clock import ManualClock
from js_agent_service.listener import AgentListener
from js_agent_service.routes import AgentRoutes
from js_config.config import HelloLimit, Limits
from js_registry import SequentialSessions
from js_registry.testing import TestPlacer, fixture
from js_server.drain import Drain
from js_server.testing import HostCa
from std.pathlib import Path
from std.tempfile import mkdtemp

var client_ca = mkdtemp() + "/host_ca.pem"
Path(client_ca).write_text(HostCa.new().ca.cert_pem())
var fx = fixture(4)
var drain = Drain()
var listener = AgentListener[AgentRoutes[TestPlacer, SequentialSessions, ManualClock], ManualClock].start(
    AgentRoutes[TestPlacer, SequentialSessions, ManualClock](fx.registry, HelloLimit(60, 1000), fx.clock.copy()),
    drain,
    Limits.default(),
    fx.clock.copy(),
    inet_loopback_be(),
    UInt16(0),
    Path("tls/leaf_cert.pem").read_text(),
    Path("tls/leaf_key.pem").read_text(),
    client_ca,
)
assert_true(listener.port() > 0)
listener.reload(Path("tls/other_leaf_cert.pem").read_text(), Path("tls/other_leaf_key.pem").read_text())
drain.begin()
listener.stop()
drain.cut()
_ = drain.finish(ManualClock(), UInt64.MAX)
```

Not ported here, for the steps that serve them: the job routes and everything that needs the job tables (the
dispatch poll's messages, per-job results, logs, usage), the own-host routes (`/v1/hosts/{host}`, the cordon), the
binding file of agent state and the server's start that binds the listener to `--agent-listen`.

The examples below are built and run as tests with the package.

## A refusal's answer

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_agent_service.refused import refused
from js_registry import Refusal

var reply = refused(Refusal.StaleEpoch())
assert_equal(reply.status, 409)
assert_equal(reply.body, '{"error":"stale-epoch"}')
```

## The hello limit

A burst of 2 hellos every 10 s: the third waits the whole interval, said in whole seconds.

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from clock import ManualClock
from js_agent_service.limit import HelloLimiter, retry_after
from js_config.config import HelloLimit
from js_registry import Credential
from js_types.ids import HostId

var limiter = HelloLimiter[ManualClock](HelloLimit(2, 10_000), ManualClock())
var who = Credential.of_host_certificate(HostId.new("farm-1"))
assert_false(Bool(limiter.admit(who)))
assert_false(Bool(limiter.admit(who)))
assert_equal(retry_after(limiter.admit(who).value()), UInt64(10))
```
