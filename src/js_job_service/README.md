# js_job_service

The job service, in Mojo (`docs/design/mojo-jobscheduler.md`, step J28): the port of
`crates/js-lease-server/src/job_api`. It answers the 14 calls of `jobscheduler.v1.JobService`: six on jobs
(`SubmitJob`, `GetJob`, `ListJobs`, `CancelJob`, `GetResult`, `GetLogs`) and eight on the fleet (`ListHosts`,
`CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools`, `ListProviders`, `GetUsage`).

Calls are made on the typed methods of `JobService` or by path (`JobService.dispatch`), as `Optional[Caller]`: the
caller the bearer check named, or none. The gRPC and JSON transports are the package `js_gateway`'s.

## What differs from the Rust service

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

## The line of a call

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_job_service.log import code_name, is_quiet_call

assert_equal(code_name(5), "NotFound")
assert_equal(is_quiet_call("GetJob"), True)
assert_equal(is_quiet_call("CancelJob"), False)
```
