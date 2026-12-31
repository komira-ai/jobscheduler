"""`js_job_surface`: the calls of the job service and the command table of `js`, in Mojo (docs/design/mojo-jobscheduler.md, D12).

The Rust generator js-job-surface (crates/js-job-surface) renders, from the job service's descriptor set, the same
calls and the same command table the Rust client and `js` are built from, as Mojo values; the build writes the two
files and compiles this package from them, beside the hand-written modules of this directory. Pure: it reads no
clock and opens no socket.

Modules:
  - table.mojo    : the types, `Call`, `Command`, `Flag`, `Kind`, `Choice`
                    and the `Idempotency` codes (hand-written).
  - calls.mojo    : `calls()`, the calls of `jobscheduler.v1.JobService`,
                    each with its gRPC path (generated).
  - commands.mojo : `commands()`, the command table of `js`, one command
                    per call (generated).

The public API takes and returns owned values only (`String`, `List`, `Optional`, the integers, the structs); no
pointers.
"""

from .calls import calls
from .commands import commands
from .table import Call, Choice, Command, Flag, Idempotency, Kind
