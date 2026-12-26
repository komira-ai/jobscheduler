# =============================================================================
# marks_a.mojo: the checks of the mark table, first half: the table is additive
# to a store written without it, a mark round-trips, a later build's field is
# kept only on its host, only a queued whole-host job takes a mark, and a mark
# row this build cannot read is refused or left.
#
# The port of the first five checks of crates/js-jobs/src/suite/marks.rs
# (`marks_are_additive_to_an_existing_store`,
# `a_mark_round_trips_with_its_exclusions_and_made`,
# `a_mark_keeps_a_later_builds_field_only_on_its_host`,
# `only_a_queued_whole_host_job_takes_a_mark`,
# `a_mark_row_this_build_cannot_read_is_refused_or_left`). The other five are
# in marks_b.mojo; the helpers other check files use are in common_marks.mojo,
# the private ones in marks_calls.mojo.
#
# Differences from the Rust code:
# - A failed assertion raises an `Error` whose text starts with the check's
#   name; an assertion that Rust writes without a message gets one here that
#   says what was compared.
# - The restart of `a_mark_round_trips_with_its_exclusions_and_made` is
#   `Rig.restart(backend)`, which replaces the rig's job store by one over the
#   restarted store, as Rust builds one by hand.
# - Rust's `assert_eq!(call, Err(e))` is a comparison of the error the call
#   raised (`<op>_err` of marks_calls.mojo) with `e`.
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.keys import MARK, mark as mark_key
from js_jobs.record import Booked
from js_jobs.record_rows import MarkRecord
from js_jobs.states import Exclusion, JobState
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_marks import after, full_mark, marked, now
from .fixtures import cancelled, exited, host, job_id, whole_host_spec
from .harness import rig as make_rig
from .marks_calls import (
    delete_mark_ok,
    end_job_ok,
    end_unmark_ok,
    expect_mark,
    expect_marks,
    get_mark_err,
    get_mark_ok,
    holds_sevens,
    indexes_agree,
    later_field,
    mark_of,
    marks_err,
    marks_ok,
    put_mark_err,
    put_mark_ok,
    raise_err,
    raise_ok,
    same_bytes,
    unmarked_rows,
    value_at,
    view,
    with_later_field,
    written_value,
)
from .say import check, expect_eq, expect_opt_eq


def marks_are_additive_to_an_existing_store[B: Backend](backend: B) raises:
    """A store written without marks (jobs queued, placed and ended,
    allocations booked and releasing) opens with nothing written, holds no
    mark, lists its jobs and allocations as before, and then accepts a mark,
    which leaves every job, allocation and index row as it was."""
    var name = String("marks_are_additive_to_an_existing_store")
    var rig = make_rig(backend)
    var whole = rig.queue_spec("ad-whole", whole_host_spec())
    _ = rig.placed("ad-placed")
    var ended = rig.running("ad-ended")
    _ = end_job_ok(rig.jobs, ended, exited(0), name, "ends")
    var seen = view(rig.jobs, name)
    var before = rig.snapshot()
    var holds_one = False
    for i in range(len(before.rows)):
        if before.rows[i].key.startswith(String(MARK)):
            holds_one = True
    check(not holds_one, name, "a store written without marks holds one")

    var reopened = rig.other()
    expect_eq(rig.snapshot(), before, name, "the open wrote")
    check(view(reopened, name) == seen, name, "the open reads otherwise")
    check(
        len(marks_ok(reopened, name, "lists the marks")) == 0,
        name,
        "a mark appeared",
    )
    check(
        get_mark_ok(reopened, whole, name, "reads the mark") is None,
        name,
        "a mark appeared",
    )

    var rows = unmarked_rows(rig)
    var mark = MarkRecord.new(
        whole.copy(), host("host-a"), now(rig), after(now(rig), 60)
    )
    var put = put_mark_ok(
        reopened, mark, name, "the store did not accept a mark"
    )
    check(put == mark, name, "the store did not accept a mark")
    expect_mark(
        get_mark_ok(reopened, whole, name, "reads the mark"),
        mark,
        name,
        "the mark put is not the mark read",
    )
    var wanted = List[MarkRecord]()
    wanted.append(mark.copy())
    expect_marks(
        marks_ok(reopened, name, "lists the marks"),
        wanted,
        name,
        "the marks are not the one put",
    )
    check(
        unmarked_rows(rig) == rows,
        name,
        "the mark wrote a job, allocation or index row",
    )
    check(
        view(reopened, name) == seen,
        name,
        "the mark changed what a list reads",
    )
    check(
        indexes_agree(reopened, name),
        name,
        "the indexes no longer agree with the tables",
    )


def a_mark_round_trips_with_its_exclusions_and_made[
    B: Backend
](backend: B) raises:
    """A mark reads back as written, with its host, deadline, `made`, tail end
    and every exclusion with its end, and so does one with none of the optional
    fields; the marks list in job id order; a second mark of the same job
    replaces the first; and every mark survives a restart."""
    var name = String("a_mark_round_trips_with_its_exclusions_and_made")
    var rig = make_rig(backend)
    var pair = marked(rig, "rt-1")
    var full_id = pair[0].copy()
    var full = pair[1].copy()
    expect_mark(
        get_mark_ok(rig.jobs, full_id, name, "reads the full mark"),
        full,
        name,
        "the full mark did not read back as written",
    )
    var bare_id = rig.queue_spec("rt-2", whole_host_spec())
    var bare = MarkRecord.new(
        bare_id.copy(), host("host-b"), now(rig), now(rig)
    )
    var echoed = put_mark_ok(rig.jobs, bare, name, "puts the bare mark")
    check(echoed == bare, name, "the bare mark was not echoed")
    expect_mark(
        get_mark_ok(rig.jobs, bare_id, name, "reads the bare mark"),
        bare,
        name,
        "the bare mark did not read back as written",
    )
    var listed = List[MarkRecord]()
    listed.append(full.copy())
    listed.append(bare.copy())
    expect_marks(
        marks_ok(rig.jobs, name, "lists the marks"),
        listed,
        name,
        "the marks are not listed in job id order",
    )

    rig.tick()
    var moved = full_mark(rig, full_id, "host-c")
    moved.deadline = after(now(rig), 900)
    var exclusions = OrderedMap[HostId, Exclusion]()
    _ = exclusions.insert(
        host("host-a"), Exclusion.backoff(after(now(rig), 5))
    )
    moved.exclusions = exclusions^
    var replaced = put_mark_ok(rig.jobs, moved, name, "puts the second mark")
    check(replaced == moved, name, "the second mark was not echoed")
    expect_mark(
        get_mark_ok(rig.jobs, full_id, name, "reads the second mark"),
        moved,
        name,
        "a second mark did not replace the first",
    )

    rig.restart(backend)
    var after_restart = List[MarkRecord]()
    after_restart.append(moved.copy())
    after_restart.append(bare.copy())
    expect_marks(
        marks_ok(rig.jobs, name, "lists the marks after the restart"),
        after_restart,
        name,
        "the marks did not survive a restart as written",
    )


def a_mark_keeps_a_later_builds_field_only_on_its_host[
    B: Backend
](backend: B) raises:
    """A field a later build added to a mark row is kept when the mark is
    written again on the same host, and not when it moves to another host,
    which makes a new mark."""
    var name = String("a_mark_keeps_a_later_builds_field_only_on_its_host")
    var rig = make_rig(backend)
    var pair = marked(rig, "lf-1")
    var id = pair[0].copy()
    var mark = pair[1].copy()
    var key = mark_key(id)
    var row = written_value(rig, key)
    rig.put_raw(key, with_later_field(row))

    var read_ = mark_of(rig.jobs, id, name)
    var plain = read_.copy()
    plain.carried = mark.carried.copy()
    check(plain == mark, name, "a row with a later field reads otherwise")
    var again = full_mark(rig, id, "host-a")
    again.deadline = after(mark.deadline, 1)
    _ = put_mark_ok(rig.jobs, again, name, "rewrites")
    check(
        holds_sevens(later_field(rig, key)),
        name,
        "a rewrite on the same host lost the later field",
    )
    _ = put_mark_ok(rig.jobs, read_, name, "rewrites what it read")
    check(
        holds_sevens(later_field(rig, key)),
        name,
        "a rewrite of the read mark lost it",
    )
    _ = put_mark_ok(
        rig.jobs, full_mark(rig, id, "host-b"), name, "moves"
    )
    check(
        later_field(rig, key) is None,
        name,
        "a mark on another host carried the old mark's field",
    )


def only_a_queued_whole_host_job_takes_a_mark[B: Backend](backend: B) raises:
    """A mark for a job that does not exist, that does not need the whole
    host, or that is not queued (placed, or ended) is refused with the reason,
    and nothing is written."""
    var name = String("only_a_queued_whole_host_job_takes_a_mark")
    var rig = make_rig(backend)
    var share = rig.queue("om-share")
    var placed = rig.queue_spec("om-placed", whole_host_spec())
    try:
        _ = rig.jobs.place(placed, host("host-a"), Booked.whole_host())
    except e:
        raise Error(name + ": placed: " + String(e))
    var ended = rig.queue_spec("om-ended", whole_host_spec())
    _ = end_job_ok(rig.jobs, ended, cancelled(), name, "cancelled")
    var missing = job_id("om-missing")
    var before = rig.snapshot()
    var ids = List[JobId]()
    var errors = List[JobStoreError]()
    ids.append(missing.copy())
    errors.append(JobStoreError.not_found(missing))
    ids.append(share.copy())
    errors.append(JobStoreError.not_whole_host(share))
    ids.append(placed.copy())
    errors.append(
        JobStoreError.unexpected_state(placed, JobState.Queued, JobState.Placed)
    )
    ids.append(ended.copy())
    errors.append(
        JobStoreError.unexpected_state(
            ended, JobState.Queued, JobState.Cancelled
        )
    )
    for i in range(len(ids)):
        var mark = MarkRecord.new(
            ids[i].copy(), host("host-b"), now(rig), now(rig)
        )
        expect_opt_eq(
            put_mark_err(rig.jobs, mark),
            Optional[JobStoreError](errors[i].copy()),
            name,
            "a mark for " + ids[i].as_str() + " was not refused for its reason",
        )
    expect_eq(rig.snapshot(), before, name, "a refused mark wrote")


def a_mark_row_this_build_cannot_read_is_refused_or_left[
    B: Backend
](backend: B) raises:
    """A mark row a later build wrote is unknown to a read and to a mark that
    would replace it, left out of the list, and left as it is by the boot; a
    delete and an end with unmark remove it. A row that does not parse, or
    names another job than its key, is corrupt to a read, to the list and to
    the boot."""
    var name = String("a_mark_row_this_build_cannot_read_is_refused_or_left")
    var rig = make_rig(backend)
    var pair = marked(rig, "ur-good")
    var good = pair[0].copy()
    var mark = pair[1].copy()
    var newer = rig.queue_spec("ur-newer", whole_host_spec())
    var newer_key = mark_key(newer)
    var later_row = List[UInt8]()
    later_row.append(LATER_FORMAT)
    rig.put_raw(newer_key, later_row)
    var unknown = JobStoreError.unknown_row(newer_key)
    expect_opt_eq(
        get_mark_err(rig.jobs, newer),
        Optional[JobStoreError](unknown.copy()),
        name,
        "a read",
    )
    var before = rig.snapshot()
    var replace = MarkRecord.new(
        newer.copy(), host("host-b"), now(rig), now(rig)
    )
    expect_opt_eq(
        put_mark_err(rig.jobs, replace),
        Optional[JobStoreError](unknown^),
        name,
        "a put over it",
    )
    expect_eq(rig.snapshot(), before, name, "a refused put wrote")
    var only_good = List[MarkRecord]()
    only_good.append(mark.copy())
    expect_marks(
        marks_ok(rig.jobs, name, "lists the marks"),
        only_good,
        name,
        "the list did not leave the later row out",
    )
    var boot = after(now(rig), 3600)
    _ = raise_ok(rig.jobs, boot, name, "raises the rest")
    check(
        same_bytes(value_at(rig, newer_key), Optional[List[UInt8]](later_row.copy())),
        name,
        "the boot wrote a later build's mark",
    )
    check(
        delete_mark_ok(rig.jobs, newer, name, "a delete"),
        name,
        "a delete",
    )
    check(rig.raw(newer_key) is None, name, "the delete left the row")

    var cut = List[UInt8]()
    cut.append(FORMAT)
    cut.append(0)
    rig.put_raw(mark_key(good), cut)
    var corrupt = JobStoreError.corrupt(
        mark_key(good), DecodeError.truncated()
    )
    expect_opt_eq(
        get_mark_err(rig.jobs, good),
        Optional[JobStoreError](corrupt.copy()),
        name,
        "a read",
    )
    expect_opt_eq(
        marks_err(rig.jobs),
        Optional[JobStoreError](corrupt.copy()),
        name,
        "the list",
    )
    expect_opt_eq(
        raise_err(rig.jobs, boot),
        Optional[JobStoreError](corrupt^),
        name,
        "the boot",
    )
    var finished = end_unmark_ok(rig.jobs, good, cancelled(), name, "ends")
    expect_eq(
        finished.state, JobState.Cancelled, name, "the end did not cancel the job"
    )
    check(
        rig.raw(mark_key(good)) is None,
        name,
        "the end left the row",
    )

    var other_pair = marked(rig, "ur-copied")
    var copied = other_pair[0].copy()
    var other = rig.queue_spec("ur-other", whole_host_spec())
    var row = written_value(rig, mark_key(copied))
    rig.put_raw(mark_key(other), row)
    expect_opt_eq(
        get_mark_err(rig.jobs, other),
        Optional[JobStoreError](
            JobStoreError.corrupt(mark_key(other), DecodeError.wrong_key())
        ),
        name,
        "a row under another job's key was taken for that job's",
    )
