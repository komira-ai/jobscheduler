# js_job_service

The job service, in Mojo (`docs/design/mojo-jobscheduler.md`, step J28): the port of
`crates/js-lease-server/src/job_api`. It answers the 14 calls of `jobscheduler.v1.JobService`: six on jobs
(`SubmitJob`, `GetJob`, `ListJobs`, `CancelJob`, `GetResult`, `GetLogs`) and eight on the fleet (`ListHosts`,
`CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools`, `ListProviders`, `GetUsage`).

Calls are made on the typed methods of `JobService` or by path (`JobService.dispatch`), as `Optional[Caller]`: the
caller the bearer check named, or none. The gRPC binding is `js_job_service.grpc` (`JobGrpc`, komira's `GrpcDispatch`
over a service, behind the same bearer check on the `authorization` metadata); the JSON transport is the package
`js_gateway`'s.

## What differs from the Rust service

- gRPC: `JobGrpc` serves the unary calls of komira's h2 serve loop. A call that presents no client's token is
  UNAUTHENTICATED with an empty message (as the Rust layer answers a gRPC request), whatever path it names. A request
  of a content type other than `application/grpc...` (komira hands the h2 JSON types to the same seam) is not served
  over h2: 401 with no token, 415 with one. A body that is no single uncompressed envelope is INTERNAL with komira's
  text, not tonic's. A streaming request is UNIMPLEMENTED (no call streams).
- The fleet calls answer the operator gate (UNAUTHENTICATED, then PERMISSION_DENIED `operator-only`) and then
  UNIMPLEMENTED: the scheduler's registry is not in Mojo yet.
- `GetLogs` answers the state and the result's tails; with a stream it is FAILED_PRECONDITION `no-log-sink`: the
  service has no log store.
- Admission is an `Admission` trait the service is given; this package has no implementation that reads the fleet.
- A job's class comes from `Clients`, which the service is given; it is not changed while it runs.
- The calls on the job tables take a place of a gate of 32 places, waiting at most 10 s on the service's clock for one
  (the Rust service runs them on a blocking pool of the same size). A call that finds none is UNAVAILABLE.

| Module | What it holds |
|---|---|
| `js_job_service.service` | `JobService`: the 14 calls and `dispatch`, each gated, run, logged; the eight fleet calls (gate, then UNIMPLEMENTED) |
| `js_job_service.caller` | `Caller`, the role checks, `identify`, `bearer` |
| `js_job_service.bearer` | `Bearer`, the `http_server` middleware that puts the caller in the request's context |
| `js_job_service.grpc` | `JobGrpc`, the `GrpcDispatch` of a service: the caller from the `authorization` metadata, a refusal's status and details |
| `js_job_service.status` | `CallStatus`: a gRPC code, a message, the refusal and its details |
| `js_job_service.gate` | `Gate`, `Place`: the places of the calls on the job tables |
| `js_job_service.tables` | `Tables`: the job tables behind the gate, with the failures answered as the Rust service does |
| `js_job_service.submit` | `submit_job`, `Admission`, `SubmitCtx` |
| `js_job_service.read` | `get_job`, `get_result`, `get_logs`, `list_jobs` and the filters |
| `js_job_service.cancel` | `cancel_job` |
| `js_job_service.dispatch` | the path of each call, the decode of a request and the encode of a response |
| `js_job_service.log` | `CallLog`: the one line of a call |
| `js_job_service.validate`, `validate_fault`, `validate_host`, `validate_rig`, `validate_vm`, `rootfs`, `callback_check` | the checks of a submitted job |
| `js_job_service.view`, `view_spec`, `statuses` | a job as a client sees it |
| `js_job_service.testing` | what the tests build on |

The examples below are built and run as tests with the package.

## The calls

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_job_service.dispatch import SERVED_CALL_COUNT, SERVICE_PATH, rpc_of, served_calls

assert_equal(len(served_calls()), SERVED_CALL_COUNT)
assert_equal(rpc_of(String(SERVICE_PATH) + "GetJob").value(), "GetJob")
```

## The gRPC binding

`JobGrpc` over a service: a call that presents no client's token is UNAUTHENTICATED with an empty message, and a
client's call is made as that client (here a read of a job that does not exist, NOT_FOUND `unknown-job`).

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from connect import grpc_encode_unary
from http_core.codec.h2.hpack import HpackHeader
from http_core.transport.grpc_metadata import GrpcMetadata
from proto_codec import encode_proto
from js_jobs import JobStore, RandomIds
from js_proto.service import GetJobRequest
from js_state import Fake, Flaw
from js_job_service.dispatch import SERVICE_PATH
from js_job_service.grpc import JobGrpc
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import CEILING_NS, START_NS, TOKEN_CI, Fixed, clients

var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(START_NS), Flaw.NONE))
var jobs = ArcPointer[JobStore[Fake, RandomIds]](JobStore[Fake, RandomIds].new(store.copy(), RandomIds()))
var ctx = Optional[SubmitCtx[Fixed]](SubmitCtx[Fixed](CEILING_NS, Fixed(True)))
var service = ArcPointer[JobService[Fake, RandomIds, Fixed, ManualClock]](
    JobService[Fake, RandomIds, Fixed, ManualClock](jobs^, ManualClock(), ctx^)
)
var grpc = JobGrpc[Fake, RandomIds, Fixed, ManualClock, ManualClock](service^, clients(), ManualClock())

var message = encode_proto(GetJobRequest(job_id="j1"))
var body = grpc_encode_unary(Span(message))
var anonymous = List[HpackHeader]()
anonymous.append(HpackHeader(String("content-type"), String("application/grpc")))
var refused = grpc.dispatch_grpc(
    String(SERVICE_PATH) + "GetJob", String("application/grpc"), GrpcMetadata.from_request_headers(anonymous), body.copy()
)
assert_equal(Int(refused.grpc_status), 16)
assert_equal(refused.grpc_message, "")

var client = anonymous.copy()
client.append(HpackHeader(String("authorization"), "Bearer " + String(TOKEN_CI)))
var read = grpc.dispatch_grpc(
    String(SERVICE_PATH) + "GetJob", String("application/grpc"), GrpcMetadata.from_request_headers(client), body^
)
assert_equal(Int(read.grpc_status), 5)
assert_equal(read.grpc_message, "unknown-job")
```

## The line of a call

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_job_service.log import code_name, is_quiet_call

assert_equal(code_name(5), "NotFound")
assert_equal(is_quiet_call("GetJob"), True)
assert_equal(is_quiet_call("CancelJob"), False)
```
