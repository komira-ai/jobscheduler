# js_client

The client of the job service, in Mojo (`docs/design/mojo-jobscheduler.md`, step J4): the port of the parts of the Rust
crate `js-client` that `js` uses, `server_url.rs`, `token.rs` and `jobs/{mod,wire,error,loops,dropped}.rs`. It is
the runtime layer: it dials sockets, on komira's `grpc` and `http_client`. The agent's HTTP client (`client.rs`,
`identity.rs`, `address.rs`) is not part of it.

- `ServerUrl.parse`: the `--server` rule: `https://`, or `http://` for a loopback host only, no user, path or query.
- `bearer`: the token of an owner-only file (mode 0600 or 0400, regular, owned by the user running the program).
- `JobError`: why a call failed and whether it may have acted; `classify` and `classify_failure` decide it.
- `JobClient`: one unary call at a time to one origin, with the calls of the job service (`JobCalls`).
- `wait_for_terminal`, `follow_logs`, `submit_retrying`: the loops over `JobCalls`, with every pause asked of a
  `Waiter`; `dropped_policies`: what a submit's answer says the server dropped.

The examples below are built and run as tests with the package.

## The server address

An address that sends a token in clear to another host is refused, with the message the Rust client writes (the text
quoted as Rust's `{:?}` quotes it). `base` is what a route is put after:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_client import JobError, ServerUrl

var local = ServerUrl.parse("http://localhost:8080/")
assert_equal(local.base, "http://localhost:8080")
assert_equal(local.port, 8080)
assert_true(not local.https)

var message = String()
try:
    _ = ServerUrl.parse("http://example.com")
except e:
    assert_equal(e.kind, JobError.FLAG)
    message = e.message()
assert_equal(
    message,
    '--server: "http://example.com" is plain http to a host off the loopback: a bearer token never crosses a network in clear, use https://',
)
```

## Why a call failed

A call's failure says whether the request may have taken effect. komira's gRPC client reports a failure as text, so
`classify_failure` reads it: a `[grpc:N] message` text is a status the server answered after the request was written,
a dial or TLS failure was raised before the first byte, and any other transport text is a lost answer. The token the
server repeats in a message is written `<token>`:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_client import classify_failure

var base = "https://jobs.example"
var refused = classify_failure(base, "tok-1", 30, "[grpc:5] no job for tok-1")
assert_equal(refused.message(), "no job for <token> (not-found)")
assert_false(refused.may_have_acted())

var down = classify_failure(base, "tok-1", 30, "TcpStream.connect: connect failed (errno=111)")
assert_equal(down.message(), "cannot reach https://jobs.example: TcpStream.connect: connect failed (errno=111)")
assert_true(down.again())

var lost = classify_failure(base, "tok-1", 30, "HttpError[IO_ERROR]: h2 driver write returned EOF")
assert_true(lost.may_have_acted())
```

## Connecting

`JobClient.connect` checks the flags first, in order (the server, the token file, the `--ca-cert` of an `https://`
server) and dials nothing; a missing token file is refused by name:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_client import JobClient, JobError

var message = String()
try:
    _ = JobClient.connect("http://localhost:7070", "/nonexistent/token", Optional[String](), 30)
except e:
    assert_equal(e.kind, JobError.FLAG)
    message = e.message()
assert_equal(message, "--token-file: /nonexistent/token cannot be read: No such file or directory (os error 2)")
```

## The loops

The loops make their calls through `JobCalls` and ask a `Waiter` for every pause, so nothing reads a clock. This job
is read running, then succeeded, and the wait pauses once, for two seconds:

```mojo module
from std.testing import assert_equal

from js_proto.job import Job, JobState
from js_proto.service import (
    CancelJobRequest, CancelJobResponse, GetJobRequest, GetJobResponse, GetLogsRequest, GetLogsResponse,
    GetResultRequest, GetResultResponse, SubmitJobRequest, SubmitJobResponse,
)
from proto_codec import decode_proto

from js_client import CancelWatch, JobCalls, JobError, Outcome, Waiter, wait_for_terminal


struct Reads(JobCalls, Movable):
    var reads: Int

    def __init__(out self):
        self.reads = 0

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        self.reads += 1
        var answer = Optional[GetJobResponse]()
        try:
            var job = decode_proto[Job](List[UInt8]())
            job.state = JobState(JobState.JOB_STATE_RUNNING if self.reads < 2 else JobState.JOB_STATE_SUCCEEDED)
            answer = Optional[GetJobResponse](GetJobResponse(Optional[Job](job^)))
        except e:
            raise JobError.unreached(String(e))
        return answer.take()

    def submit_job(mut self, request: SubmitJobRequest) raises JobError -> SubmitJobResponse:
        raise JobError.unreached("not used")

    def cancel_job(mut self, request: CancelJobRequest) raises JobError -> CancelJobResponse:
        raise JobError.unreached("not used")

    def get_result(mut self, request: GetResultRequest) raises JobError -> GetResultResponse:
        raise JobError.unreached("not used")

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        raise JobError.unreached("not used")


struct Pauses(Waiter, Movable):
    var seconds: List[Int]

    def __init__(out self):
        self.seconds = List[Int]()

    def wait(mut self, seconds: Int):
        self.seconds.append(seconds)


struct NoCancel(CancelWatch, Movable):
    def __init__(out self):
        pass

    def requested(mut self) -> Bool:
        return False


def main() raises:
    var calls = Reads()
    var pauses = Pauses()
    var cancel = NoCancel()
    var outcome = wait_for_terminal(calls, pauses, "j-1", cancel)
    assert_equal(outcome.name(), "succeeded")
    assert_equal(outcome.code, 0)
    assert_equal(len(pauses.seconds), 1)
    assert_equal(pauses.seconds[0], 2)
```

## What a submit's answer says was dropped

A server released before the retry policy and the callback skips them; its answer's spec carries neither, and
`dropped_policies` says which were lost:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_proto.job import Callback, JobSpec, RetryPolicy
from js_proto.service import SubmitJobRequest, SubmitJobResponse
from js_client import dropped_policies
from proto_codec import decode_proto

var spec = decode_proto[JobSpec](List[UInt8]())
spec.retry = Optional[RetryPolicy](decode_proto[RetryPolicy](List[UInt8]()))
var sent = SubmitJobRequest(Optional[JobSpec](spec^))
var dropped = dropped_policies(sent, decode_proto[SubmitJobResponse](List[UInt8]()))
assert_equal(len(dropped), 1)
assert_equal(dropped[0].field(), "retry")
```

## Where it differs from the Rust client

- komira's gRPC client gives a failure as text and does not say whether the request was written, so a call's
  failure is classified from that text (`classify_failure`): a dial, TLS or setup failure is `UNREACHED`, a
  `[grpc:N]` status and any other transport text come after the write. Rust counts the HTTP/2 HEADERS frames its
  connection accepted.
- komira does not give the caller a status's details (`grpc-status-details-bin`), so a refusal's reason is the
  status message with control characters removed; the Rust client reads `<refusal code>: <detail>` from the
  details. The server sends the detail as the message.
- The statuses tonic makes itself (an answer too large, compressed, or that does not decompress) have no
  counterpart here.
- The limit of a call is komira's request timeout (`HttpClient.with_request_timeout_us`), as one bound on the whole
  call; it is no longer than komira's two minutes. A call that exceeds it reads as `no answer from <base> within
  <N>s after the request was sent`.
- `wait_for_terminal` asks a `CancelWatch` after each read that finds the job live and, when a cancel is wanted,
  sends `CancelJob` at once instead of pausing; the Rust loop races a future against the pause.
- The `<why>` after `is not a URL: ` is this reader's own word for the fault.
- A token file is read through `/dev/fd/<n>` of the descriptor that was checked.

## Build files

`buck2 build //src/js_client:js_client` runs every test of `tests/` and the examples above, and makes the package
only when they all pass. `coverage_held` holds its line coverage at komira's 99% target.
