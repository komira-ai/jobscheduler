"""`js_supervise`: the core of a per-run supervisor, in Mojo (docs/design/mojo-jobscheduler.md, sections 2.2, 2.3 and 3,
step J35).

The port of the Rust crate `js-supervise` (crates/js-supervise): a process of its own runs one job to its end and records
how it ended, so that the job outlives the agent that started it. This package holds what every arm of a supervisor
shares and starts no process: the exit record `exit.json` (`ExitRecord`, `write_record`, `read_exit_record`, the form
version 1 in the bytes the Rust writer makes), the handshake with its ready word (`Supervised.handshake`, `READY`), the
supervisor's process identity (`SupervisorId`: a pid and a start time), the file of a lease directory that names its
supervisor (`note_supervisor`, `recorded_supervisor`), the handle that reads how a run ended (`Supervised`) and
`end_supervisor`.

The process is komira's: the caller starts the supervisor with komira's `supervisor.LaunchedChild`, and time enters as
a komira `Clock` and `Sleeper` the caller passes in. `block_stop_signals` is not ported: komira has no call that blocks
signals (see README.md).

The public API takes and returns owned values only; no pointers.
"""

from .command_line import arguments, names_lease, split_nul
from .codec import decode_record, encode_record, hex_text, unhex
from .exit_file import load_record_fd, read_exit_record, write_record
from .identity import IdentityError, SupervisorId, darwin_runs_as, no_argument_area
from .lease_file import note_supervisor, parse_unsigned, recorded_supervisor
from .record import (
    ExitRecord,
    ExitRecordError,
    GONE,
    LogTail,
    MAX_RECORD,
    MAX_TAIL_RECORDED,
    READY,
    READY_WAIT_MS,
    RunEnd,
    SUPERVISED_POLL_MS,
    StreamTail,
    exit_record_path,
    staged_record_path,
    supervisor_path,
)
from .supervised import HandshakeError, Supervised, duration_text, end_supervisor
