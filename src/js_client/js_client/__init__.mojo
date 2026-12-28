"""The client of the job service and the loops over it: the port of the Rust
crate `js-client` that `js` uses. See README.md.

- `ServerUrl`: the checked `--server` address (`https://`, or `http://` for a
  loopback host only).
- `bearer`: the bearer token of an owner-only file.
- `JobError`: why a call failed, and whether it may have acted; `code_name`
  and `clean`.
- `JobClient`: one unary call at a time to one origin, with the calls of the
  job service; `JobCalls`, the calls the loops are written over; `JobWire`,
  those and `call` by path and bytes.
- `wait_for_terminal`, `follow_logs` and `submit_retrying`: the loops over
  `JobCalls`, with `Waiter`, `CancelWatch` and `LogSink`; `Outcome`,
  `WaitError`, `FollowError` and `Piece`.
- `dropped_policies`: what a submit's answer says the server dropped.

The public API takes and returns owned values; no pointers.
"""

from .client import REQUEST_LIMIT_SECONDS, JobClient, JobWire
from .dropped import DroppedPolicy, dropped_policies
from .error import (
    CODE_ABORTED,
    CODE_ALREADY_EXISTS,
    CODE_CANCELLED,
    CODE_DATA_LOSS,
    CODE_DEADLINE_EXCEEDED,
    CODE_FAILED_PRECONDITION,
    CODE_INTERNAL,
    CODE_INVALID_ARGUMENT,
    CODE_NOT_FOUND,
    CODE_OK,
    CODE_OUT_OF_RANGE,
    CODE_PERMISSION_DENIED,
    CODE_RESOURCE_EXHAUSTED,
    CODE_UNAUTHENTICATED,
    CODE_UNAVAILABLE,
    CODE_UNIMPLEMENTED,
    CODE_UNKNOWN,
    JobError,
    classify,
    classify_failure,
    clean,
    code_name,
    timed_out,
)
from .loops import (
    FOLLOW_BUSY,
    FOLLOW_IDLE,
    FOLLOW_LOST,
    FOLLOW_TRIES,
    POLL_EVERY_SECONDS,
    SUBMIT_PAUSE,
    SUBMIT_TRIES,
    CancelWatch,
    FollowError,
    JobCalls,
    LogSink,
    Outcome,
    Piece,
    WaitError,
    Waiter,
    follow_logs,
    submit_retrying,
    wait_for_terminal,
)
from .server_url import ServerUrl
from .token import MAX_TOKEN_FILE, bearer
