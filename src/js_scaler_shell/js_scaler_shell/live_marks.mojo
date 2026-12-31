# =============================================================================
# live_marks.mojo: the scale-down marks the scaler puts through the live effects,
# kept in the job store's row `hostmark/<host>` when the server holds a job store.
#
# The port of crates/js-lease-server/src/scaler/live_marks.rs. Every server's
# placement pass refuses a host whose row is there, and each tick puts the rows on
# the registry, so the registry's marks are their cache. A row is written once the
# registry has accepted the call, at the version read (or absent), and the read and
# the write are made again once when another writer changed the row between them. A
# write that fails, or loses twice, is logged: the registry holds a mark the rows do
# not, and the next tick's mirror puts it back to what the rows hold.
# =============================================================================

from js_jobs import IdSource, JobStore, JobStoreError, ScaleMark
from js_state import Store, Version
from js_types import HostId

from .effects import Call
from .journal import Journal

# How many times a row is read and written before the write is given up.
comptime TRIES = 2


def row_of(call: Call) -> Optional[Optional[ScaleMark]]:
    """The mark a registry call leaves on the row: `Some(Some(mark))` to put
    `mark`, `Some(None)` to take the row off, `None` for a call that is no mark."""
    if call == Call.Drain or call == Call.Retire:
        return Optional[Optional[ScaleMark]](Optional[ScaleMark](ScaleMark.Draining))
    if call == Call.ReleaseHost or call == Call.MarkEnding:
        return Optional[Optional[ScaleMark]](Optional[ScaleMark](ScaleMark.Releasing))
    if call == Call.Undrain:
        return Optional[Optional[ScaleMark]](Optional[ScaleMark]())
    return Optional[Optional[ScaleMark]]()


def _write_once[
    S: Store, I: IdSource
](jobs: JobStore[S, I], host: HostId, want: Optional[ScaleMark]) raises JobStoreError -> Bool:
    """One read and one write of the row of `host`: whether `want` (a mark, or
    none to take the row off) is in the store after it, `false` when the row
    changed between the read and the write. A releasing row is never lowered to
    draining."""
    var read = jobs.read_host_mark(host)
    if want:
        var mark = want.value()
        if read:
            var held = read.value().mark
            if mark == ScaleMark.Draining and held == ScaleMark.Releasing:
                return True
            if held == mark:
                return True
            return jobs.mark_host(host, mark, Optional[Version](read.value().version))
        return jobs.mark_host(host, mark, None)
    if read:
        return jobs.unmark_host(host, read.value().version)
    return True


def keep_mark[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    host: HostId,
    want: Optional[ScaleMark],
    journal: Journal,
):
    """Writes the row of `host` as `want` says: the mark the registry took, or
    none after an undrain or a remove. A failed write is logged and left to the
    next tick's mirror."""
    for _ in range(TRIES):
        try:
            if _write_once(jobs, host, want):
                return
        except error:
            journal.warn(
                "cannot write the host's mark row; the next tick puts the"
                " registry back to the rows host="
                + host.as_str()
                + " error="
                + String(error)
            )
            return
    journal.warn(
        "the host's mark row changed under two writes; the next tick puts the"
        " registry back to the rows host="
        + host.as_str()
    )


def forget_removed[
    S: Store, I: IdSource
](jobs: JobStore[S, I], host: HostId, journal: Journal):
    """After the registry removed `host` (its machine read back gone): deletes the
    host's `node/` row, at the version read, and then its mark row, so no server
    counts the machine in its pool's cap or offers it a job while the row would
    still read live. A row that changed between the read and the delete is read
    again, once; a failure is logged. While the row stays, the job pass reads the
    host present and its live jobs stay as they are."""
    var forgot = False
    try:
        for _ in range(TRIES):
            var row = jobs.read_node(host)
            if not row:
                forgot = True
                break
            if jobs.forget_node(host, row.value().version):
                forgot = True
                break
        if not forgot:
            journal.warn(
                "the removed host's row changed under two deletes; while it"
                " stays, the host's jobs are not settled host="
                + host.as_str()
            )
    except error:
        journal.warn(
            "cannot delete the removed host's row; while it stays, the host's"
            " jobs are not settled host="
            + host.as_str()
            + " error="
            + String(error)
        )
    keep_mark(jobs, host, Optional[ScaleMark](), journal)
