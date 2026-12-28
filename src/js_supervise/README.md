# js_supervise

The core of the per-run supervisor of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 2.2 and 2.3,
step J35): the port of the Rust crate `js-supervise`. A supervisor is a process of its own that runs one job to its end
and records how it ended, so that the job outlives the agent that started it. This package holds what every arm of a
supervisor shares, and it starts no process: the caller starts the supervisor (komira's `supervisor.LaunchedChild`, with
its standard output the write end of a pipe and in a process group of its own) and hands the child over.

- **The exit record** `exit.json` in the lease directory: `ExitRecord` (how the run ended, what each stream wrote, the
  wall clock it was written at), `write_record` (a staged file, mode 0600, synced, renamed, the directory synced) and
  `read_exit_record` (opened without following a link, a regular file of at most `MAX_RECORD` bytes). Its form is
  version 1, JSON, in the bytes the Rust writer makes (keys in the order of their names, no spaces, a tail in lowercase
  hexadecimal): the files under `crates/js-supervise/tests/fixtures/` are the same in both languages, and a reader
  ignores members it does not know and refuses another version.
- **The handshake** (`Supervised.handshake`): the supervisor writes `READY` to its standard output once it has made its
  files; the call returns when it has read the word, and a child that says something else, ends, or is silent for the
  limit is killed (its process group), reaped, and the start fails with a `HandshakeError`.
- **The process identity** `SupervisorId`: a pid and a start time, read through komira's `process_identity`, with
  `alive`, `reap`, `runs_as` and `supervises` (whether the process's command line names the lease as its fourth word).
- **The supervisor file** of a lease directory (`note_supervisor`, `recorded_supervisor`) and `end_supervisor`, which
  kills the supervisor's process group unless the supervisor has written its record.
- **The handle** `Supervised`: it reads the record. A run is over when the record is there; a supervisor that is gone and
  wrote none ended without one, which is a failed run.

What differs from the Rust crate: time is injected (a komira `Clock` for the handshake's deadline, a komira `Sleeper` for
`wait` and `force`, which Rust makes `async`), a limit is a count of milliseconds, the handshake waits on the
descriptor and starts no thread (a supervisor that is gone is collected by `try_end`), and `block_stop_signals` is not
ported: komira has no call that blocks signals. On macOS `supervises` raises an `IdentityError`, because komira has no
`sysctl(KERN_PROCARGS2)` call; every other function of the package answers there as it does on Linux.

The examples below are built and run as tests with the package.

## The exit record

A record is written whole and read back; a lease directory with none says so:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.os import listdir, remove, rmdir
from std.tempfile import mkdtemp

from js_supervise import ExitRecord, LogTail, RunEnd, StreamTail, exit_record_path, read_exit_record, write_record

var lease = mkdtemp()
assert_false(Bool(read_exit_record(lease)))
var out = List[UInt8]()
out.extend(Span("out\n".as_bytes()))
var record = ExitRecord(RunEnd.Exited(7), LogTail(StreamTail(out^, 4, False), StreamTail()), UInt64(1234))
write_record(lease, record)
assert_true(read_exit_record(lease).value() == record)
with open(exit_record_path(lease), "r") as f:
    assert_equal(
        f.read(),
        '{"end":{"exited":7},"finished_ms":1234,"stderr":{"file_cut":false,"tail":"","total":0},'
        + '"stdout":{"file_cut":false,"tail":"6f75740a","total":4},"version":1}',
    )
remove(exit_record_path(lease))
rmdir(lease)
```

A file that is not a record is refused, naming the file and why:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from std.os import remove, rmdir
from std.tempfile import mkdtemp

from js_supervise import exit_record_path, read_exit_record

var lease = mkdtemp()
with open(exit_record_path(lease), "w") as f:
    f.write('{"version":2}')
var why = String()
try:
    _ = read_exit_record(lease)
except e:
    why = String(e)
assert_equal(why, exit_record_path(lease) + ": the form version is Some(2), not 1")
remove(exit_record_path(lease))
rmdir(lease)
```

## A run that has not ended, and one that has

A handle adopted by a later process reads the record of its lease; a supervisor that is gone and wrote none is a failed
run. `wait` looks every `SUPERVISED_POLL_MS` through the sleeper it is given:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.os import remove, rmdir
from std.tempfile import mkdtemp

from retry import RecordingSleeper
from js_supervise import ExitRecord, GONE, LogTail, RunEnd, Supervised, SupervisorId, exit_record_path, write_record

var lease = mkdtemp()
var nobody = SupervisorId(UInt32.MAX, 0)  # no process has this pid
var run = Supervised.adopt(lease, nobody)
assert_true(run.try_end().value() == RunEnd.Failed(GONE))
write_record(lease, ExitRecord(RunEnd.Exited(0), LogTail(), UInt64(5)))
var sleeper = RecordingSleeper()
run.wait(sleeper)
assert_equal(len(sleeper.slept), 0)  # the record is there: nothing to wait for
assert_true(run.run_end() == RunEnd.Exited(0))
assert_equal(run.finished_ms().value(), UInt64(5))
remove(exit_record_path(lease))
rmdir(lease)
```

## The handshake

The caller starts the supervisor on a pipe and hands the child and the read end over. A child that says the ready word
passes; one that says nothing within the limit is killed and reaped, and the error says how long it waited:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from supervisor import ChildSpec, ChildStdio, Launch, LaunchedChild, SIGKILL
from supervisor.proc_ffi import proc_close, proc_pipe

from js_supervise import READY, READY_WAIT_MS, Supervised

var input_read = Int32(-1)
var input_write = Int32(-1)
var output_read = Int32(-1)
var output_write = Int32(-1)
assert_equal(Int(proc_pipe(input_read, input_write)), 0)
assert_equal(Int(proc_pipe(output_read, output_write)), 0)
var launch = Launch(ChildStdio(input_read, output_write, output_write))
launch.set_new_session()  # a process group of its own, which the handshake kills on failure
var child = LaunchedChild()
assert_true(child.spawn(ChildSpec.shell("read nothing"), launch) > 0)  # silent: never says the word
proc_close(input_read)
proc_close(output_write)
var why = String()
try:
    _ = Supervised.handshake(child, output_read, "/lease", READY, 0, ManualClock())
except e:
    why = String(e)
assert_equal(why, "the supervisor did not say it is ready within 0ns")
proc_close(input_write)
proc_close(output_read)
```
