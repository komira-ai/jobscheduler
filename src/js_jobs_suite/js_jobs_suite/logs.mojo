# =============================================================================
# logs.mojo: the lengths of a job's live-log streams (docs/design/live-logs.md,
# section 2): written with the result that reports them, read back unchanged
# (after a restart too), absent from a result that reported none, kept in the
# row as a field an older build carries through a rewrite, and deleted with the
# job by the retention sweep.
#
# The port of crates/js-jobs/src/suite/logs.rs.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`.
# - The restart is `Rig.restart(backend)`, which takes the store out of the
#   rig, restarts it and opens a new job store over it, where Rust destructures
#   the rig, drops its job store and builds one by hand.
# - A `Duration` is a `UInt64` of nanoseconds: `Retention.DEFAULT.window_ns()`.
# - Rust's `(Vec<JobId>).sort()` is `sorted_ids`.
# =============================================================================

from js_jobs._eq import _list_eq, _opt_eq
from js_jobs.codec.fixtures import field_of
from js_jobs.codec.tags import JOB_RESULT_LOGS
from js_jobs.keys import job as job_key
from js_jobs.record_rows import JobRecord
from js_jobs.result import JobEnd, LogLengths, Retention
from js_state_conformance import Backend
from js_types import JobId

from .fixtures import output
from .harness import Rig, rig as open_rig
from .jobs_ops import end_ok, read_job, sorted_ids, tick_ok
from .say import check


def _lengths() -> LogLengths:
    """What the agent reported of a job that printed 2.5 MiB to standard output
    and 100 bytes to standard error, dropping nothing."""
    return LogLengths(
        stdout_bytes=2_621_440,
        stderr_bytes=100,
        stdout_dropped=0,
        stderr_dropped=0,
    )


def _exit_with(logs: Optional[LogLengths]) -> JobEnd:
    """An exit with code 0 whose output reported `logs`."""
    var out = output()
    out.logs = logs.copy()
    return JobEnd.exited(0, out^)


def _lengths_of(job: JobRecord) -> Optional[LogLengths]:
    """The log lengths the result of `job` holds, if it has a result."""
    if job.result is None:
        return Optional[LogLengths]()
    return job.result.value().logs.copy()


def _be_words(words: List[UInt64]) -> List[UInt8]:
    """`words` as big-endian bytes, one after the other."""
    var out = List[UInt8]()
    for i in range(len(words)):
        for shift in range(8):
            out.append(UInt8((words[i] >> UInt64(56 - 8 * shift)) & 0xFF))
    return out^


def the_log_lengths_are_kept_with_the_result_and_swept_with_it[
    B: Backend
](backend: B) raises:
    """A result that reports the lengths is read back with them, from the end's
    answer, from a read, and after the store restarts; one that reports none
    reads with none. The stored row holds them in the one field `RESULT_LOGS`,
    which a build from before the field keeps as a field it does not know
    (`unknown_fields_survive_every_rewrite`), so it reads and rewrites the row
    as it is. Past the retention end the sweep deletes the row, and the lengths
    with it."""
    var name = String(
        "the_log_lengths_are_kept_with_the_result_and_swept_with_it"
    )
    var rig = open_rig(backend)
    var with_logs = rig.running("with-logs")
    var without = rig.running("without-logs")
    var ended = end_ok(
        rig, name, "ends", with_logs, _exit_with(Optional[LogLengths](_lengths()))
    )
    check(
        _opt_eq(_lengths_of(ended), Optional[LogLengths](_lengths())),
        name,
        "the end lost them",
    )
    var bare = end_ok(rig, name, "ends", without, _exit_with(None))
    check(
        _lengths_of(bare) is None,
        name,
        "a result without them has some",
    )
    var written = rig.raw(job_key(with_logs))
    if written is None:
        raise Error(name + ": written")
    var row = written.value().value.copy()
    var words = List[UInt64]()
    words.append(2_621_440)
    words.append(100)
    words.append(0)
    words.append(0)
    check(
        _opt_eq(
            field_of(row, JOB_RESULT_LOGS),
            Optional[List[UInt8]](_be_words(words)),
        ),
        name,
        "the row does not hold them in their field",
    )
    var bare_written = rig.raw(job_key(without))
    if bare_written is None:
        raise Error(name + ": written")
    check(
        field_of(bare_written.value().value, JOB_RESULT_LOGS) is None,
        name,
        "a result without them wrote the field",
    )

    rig.restart(backend)
    var read_with = read_job(rig, name, with_logs)
    if read_with is None:
        raise Error(name + ": present")
    check(
        read_with.value() == ended,
        name,
        "the restart changed the record",
    )
    var read_without = read_job(rig, name, without)
    if read_without is None:
        raise Error(name + ": present")
    check(
        read_without.value() == bare,
        name,
        "the restart changed the bare one",
    )

    rig.clock.advance_ns(Retention.DEFAULT.window_ns())
    var swept = sorted_ids(tick_ok(rig, name, "sweeps"))
    var want = List[JobId]()
    want.append(with_logs.copy())
    want.append(without.copy())
    want = sorted_ids(want^)
    check(_list_eq(swept, want), name, "the sweep did not delete both")
    check(
        read_job(rig, name, with_logs) is None,
        name,
        "the lengths outlived the result",
    )
