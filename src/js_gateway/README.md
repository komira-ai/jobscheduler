# js_gateway

The REST-and-JSON gateway of the job service, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.2 and step J28):
the port of `crates/js-api-gateway`. `Gateway` is a komira `http_server` dispatcher over a `JobService`
(`js_job_service`): it serves the 14 routes of `jobscheduler.v1.JobService` under `/v1/` (the `google.api.http` options
of `service.proto`), turns each request into the call's request message from its path, its query string and its JSON
body, calls the service as the caller the `Bearer` middleware left in the request's context, and answers the response
as JSON with the route's status, or an error `{"error", "field", "reason"}` that never holds a value of the request.

## The modules

| Module | What it holds |
| --- | --- |
| `gateway` | `Gateway`, the dispatcher: `dispatch_with_ctx` serves as the context's caller, `dispatch` with none; `answer_as` serves a request another listener read, as the caller it checked. |
| `serve` | The router: `Template`, the match of a path (a custom verb and more literals first), 404 and 405 with `Allow`, the 64 KiB `BODY_LIMIT`, the call and its response with the keys in order. |
| `input`, `check` | A request message from the path, the query and the body: the checks (set by the path, set twice, exact integers), the decoding, the field to blame, and the id checks. |
| `text`, `jsonx` | Percent-decoding with the UTF-8 rule, the job id grammar, members in key order, exact 64-bit integers. |
| `answer` | The error table: `Answer`, `Answer.of_status`, `answer_of`. |
| `table`, `rpc` | The types of the generated tables and `RpcCalls`, the call by route. |
| `routes`, `calls` | Generated in the build, not files of this directory: the routes, the message schema and the decoding probe, and `ServiceCalls`, the calls over a `JobService`. |
| `testing` | `StubCalls` and `Harness`, a recording service and the router over it, for tests. |

## An error answer

The error table of the Rust crate's documentation, one row per answer; a refusal of a submit is answered by its code,
any other status by its gRPC code and message (the message is never written to the answer):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from connect import GRPC_STATUS_NOT_FOUND
from js_job_service.status import CallStatus
from js_gateway import Answer, answer_of

var answer = Answer.of_status(CallStatus(GRPC_STATUS_NOT_FOUND, String("unknown-job")))
assert_equal(answer.status, 404)
assert_equal(answer.body(), '{"error":"unknown-job"}')
assert_equal(Int(answer_of(CallStatus.unknown_job()).status), 404)
```

## A request another listener read

`answer_as` serves a request that a listener of its own read and whose bearer it checked, as the caller that check
named: here the client `ci` submits a job and reads it back.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_jobs import JobStore, RandomIds
from js_state import Fake, Flaw
from js_job_service.caller import identify
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import CEILING_NS, START_NS, TOKEN_CI, Fixed, clients
from js_gateway import Gateway

var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(START_NS), Flaw.NONE))
var jobs = ArcPointer[JobStore[Fake, RandomIds]](JobStore[Fake, RandomIds].new(store.copy(), RandomIds()))
var ctx = Optional[SubmitCtx[Fixed]](SubmitCtx[Fixed](CEILING_NS, Fixed(True)))
var service = ArcPointer[JobService[Fake, RandomIds, Fixed, ManualClock]](
    JobService[Fake, RandomIds, Fixed, ManualClock](jobs^, ManualClock(), ctx^)
)
var gateway = Gateway[Fake, RandomIds, Fixed, ManualClock](service^)

var ci = identify(clients(), String(TOKEN_CI).as_bytes())
var spec = String(
    '{"spec":{"jobId":"j1","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
    + '"command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":600}}'
)
var submitted = gateway.answer_as(ci, "POST", "/v1/jobs", "", List[UInt8](spec.as_bytes()))
assert_equal(Int(submitted.status), 201)
var read = gateway.answer_as(ci, "GET", "/v1/jobs/j1", "", List[UInt8]())
assert_equal(Int(read.status), 200)
```

## Differences from the Rust crate

- The proto3 JSON mapping is komira's `proto_codec`, not prost-reflect's. `decodes` in `routes.mojo` asks it whether a
  member decodes on its own, which is how the field to blame is found; where the two read a value differently the
  request is taken or refused by komira's rule.
- The body is parsed whole before its objects are compared, so a body that repeats a member and then has a syntax fault
  is `not valid JSON`, where the Rust crate answers `gives a member twice`.
- A body is already buffered when the dispatcher runs, so the Rust "the body could not be read" answer does not exist.
- A `CallStatus` carries its refusal, not details bytes, so a status whose details do not decode cannot exist.

## Build files

`BUCK` builds the package with komira's `mojo_library` from the hand-written modules of `js_gateway/` and from the two
generated ones, which are build outputs and not files of this directory: `//crates/js-api-gateway:mojo_routes` runs
js-api-gateway's command `js-api-gateway-mojo` (`src/mojo.rs`) over the job service's descriptor set
(`//crates/js-proto:proto_descriptors`, the set the Rust builds read) and writes `routes.mojo` and `calls.mojo`, which
the package is compiled from. A change to the `.proto` files or to the generator reaches them in the same build; there
is nothing to regenerate. To read them, build that target (`buck2 build //crates/js-api-gateway:mojo_routes
--show-output`).

`buck2 build //src/js_gateway:js_gateway` runs every test of `tests/` and the examples above, and makes the package
only when they all pass. `test_golden.mojo` reads the Rust crate's golden files (`crates/js-api-gateway/tests/golden`),
staged under `golden/`. `coverage_held` holds the line coverage of the hand-written modules at komira's 99% target;
the two generated modules open with komira's mark of a generated file, and komira's coverage leaves them out.
