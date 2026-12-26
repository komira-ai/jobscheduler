# =============================================================================
# marks_b.mojo: the checks of the mark table, second half: the boot raises a
# mark's deadline, `end_and_unmark` ends a job and deletes its mark both or
# neither, `delete_mark` removes the mark it read, a mark's hello wait is
# written once, and a mark that loses to an end or to another mark is stale.
#
# The port of the last five checks of crates/js-jobs/src/suite/marks.rs
# (`marks_are_raised_at_boot`, `end_and_unmark_deletes_both_or_neither`,
# `delete_mark_removes_the_mark_it_read`, `a_marks_hello_wait_is_written_once`,
# `a_mark_that_loses_to_an_end_or_another_mark_is_stale`). The first five are
# in marks_a.mojo.
#
# Differences from the Rust code:
# - A failed assertion raises an `Error` whose text starts with the check's
#   name; an assertion that Rust writes without a message gets one here that
#   says what was compared.
# - A hook that Rust builds as a closure over `rig.other()` is a `Hook` (hooks
#   .mojo): `Hook.put_mark` and `Hook.end_job` open their own second writer
#   when they run (HOOKS.md).
# - Rust's `after` (the commit counters) is `counted`, as `after` is the
#   function of common_marks.mojo.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.error import JobStoreError
from js_jobs.keys import mark as mark_key
from js_jobs.record_rows import MarkRecord
from js_jobs.result import BOOT_GRACE_NS, JobEnd
from js_jobs.states import JobState
from js_state import StoreTime
from js_state_conformance import Backend

from .common_attempts import job_of
from .common_marks import after, full_mark, marked, now, rewrite, state_of
from .common_whole import injected
from .fixtures import cancelled, exited, host, job_id, secs, whole_host_spec
from .harness import rig as make_rig
from .hooks import Hook
from .marks_calls import (
    delete_mark_err,
    delete_mark_ok,
    end_job_ok,
    end_unmark_err,
    end_unmark_ok,
    expect_mark,
    get_mark_ok,
    holds_sevens,
    later_field,
    mark_of,
    put_mark_err,
    put_mark_ok,
    raise_ok,
    same_bytes,
    value_at,
    wait_err,
    wait_ok,
    with_later_field,
    written_value,
)
from .say import check, expect_eq, expect_opt_eq


def marks_are_raised_at_boot[B: Backend](backend: B) raises:
    """At boot a mark whose deadline is before the boot plus `BOOT_GRACE_NS` is
    raised to that instant, in a transaction of its own in the store batch of
    the job floors (one sync), and a later deadline, the mark's other fields
    and its exclusions' ends are left as they are; a second raise at the same
    boot writes nothing; and a raise whose commit of a mark another writer
    beats reads the mark again and raises it in the same call, so a boot that
    has only that mark to raise writes it once."""
    var name = String("marks_are_raised_at_boot")
    var rig = make_rig(backend)
    var pair = marked(rig, "bm-early")
    var early = pair[0].copy()
    var early_mark = pair[1].copy()
    var late = rig.queue_spec("bm-late", whole_host_spec())
    var late_mark = MarkRecord.new(
        late.copy(), host("host-b"), now(rig), after(now(rig), 86_400)
    )
    _ = put_mark_ok(rig.jobs, late_mark, name, "marks")
    rig.clock.advance_ns(secs(3600))
    var boot = now(rig)
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var late_row = rig.raw(mark_key(late))
    var commits = rig.store[].commit_stats()

    var raised_count = raise_ok(
        rig.jobs,
        boot,
        name,
        "the two queued jobs and the early mark were not each written",
    )
    expect_eq(
        raised_count,
        3,
        name,
        "the two queued jobs and the early mark were not each written",
    )
    var counted = rig.store[].commit_stats()
    check(
        counted.txns == commits.txns + 3 and counted.syncs == commits.syncs + 1,
        name,
        "the boot raise was not a transaction a row in one store batch",
    )
    var raised = early_mark.copy()
    raised.deadline = floor
    expect_mark(
        get_mark_ok(rig.jobs, early, name, "reads the early mark"),
        raised,
        name,
        "the early deadline is not the boot plus the grace, or more changed",
    )
    check(
        _opt_eq(rig.raw(mark_key(late)), late_row),
        name,
        "a later deadline was written",
    )
    expect_eq(
        raise_ok(rig.jobs, boot, name, "a second raise wrote"),
        0,
        name,
        "a second raise wrote",
    )
    expect_eq(
        rig.store[].commit_stats(),
        counted,
        name,
        "a raise with nothing to write committed",
    )

    var lapsed = raised.copy()
    lapsed.deadline = boot
    _ = put_mark_ok(rig.jobs, lapsed, name, "marks")
    var key = mark_key(early)
    rig.store[].before_next(rewrite(rig, key))
    var version = rig.raw(key)
    expect_eq(
        raise_ok(
            rig.jobs,
            boot,
            name,
            "a raise over a mark another writer changed did not read it again"
            " and write it",
        ),
        1,
        name,
        "a raise over a mark another writer changed did not read it again and"
        " write it",
    )
    var landed = rig.raw(key)
    check(
        version is not None
        and landed is not None
        and not (landed.value().version == version.value().version),
        name,
        "the other writer's rewrite of the mark did not land",
    )
    expect_mark(
        get_mark_ok(rig.jobs, early, name, "reads the early mark"),
        raised,
        name,
        "the mark read again was not raised to the boot plus the grace",
    )
    expect_eq(
        raise_ok(rig.jobs, boot, name, "a raise leaves work"),
        0,
        name,
        "the raise of the mark read again left work for the next boot",
    )


def end_and_unmark_deletes_both_or_neither[B: Backend](backend: B) raises:
    """An end with unmark of a marked job ends it and deletes its mark in one
    commit; a forced failure of the commit, a mark that changed before it, and
    a mark written before it for a job that had none each leave both as they
    were. A job that has already ended keeps its first end and loses its mark;
    one with no mark either writes nothing; an end the job cannot make, and an
    unknown job, are refused and write nothing."""
    var name = String("end_and_unmark_deletes_both_or_neither")
    var rig = make_rig(backend)
    var pair = marked(rig, "eu-marked")
    var id = pair[0].copy()
    var mark = pair[1].copy()
    var key = mark_key(id)
    var row = value_at(rig, key)
    rig.store[].before_next(rewrite(rig, key))
    var answer = end_unmark_err(rig.jobs, id, cancelled())
    expect_opt_eq(
        state_of(rig.jobs, id),
        Optional[JobState](JobState.Queued),
        name,
        "the job ended without its mark's delete",
    )
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "an end over a changed mark was not stale",
    )
    check(
        same_bytes(value_at(rig, key), row),
        name,
        "the mark was deleted without the end",
    )

    var before = rig.snapshot()
    rig.store[].fail_next()
    expect_opt_eq(
        end_unmark_err(rig.jobs, id, cancelled()),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit did not answer the store's error",
    )
    expect_eq(rig.snapshot(), before, name, "a failed commit wrote")
    expect_mark(
        get_mark_ok(rig.jobs, id, name, "reads the mark"),
        mark,
        name,
        "a failed commit changed the mark",
    )

    rig.tick()
    var commits = rig.store[].commit_stats().txns
    var ended = end_unmark_ok(rig.jobs, id, cancelled(), name, "ends")
    expect_eq(
        rig.store[].commit_stats().txns,
        commits + 1,
        name,
        "the end and the delete took other than one commit",
    )
    expect_eq(ended.state, JobState.Cancelled, name, "not cancelled")
    check(
        job_of(rig, id) == ended,
        name,
        "the stored job is not the one the end answered",
    )
    check(
        get_mark_ok(rig.jobs, id, name, "reads the mark") is None,
        name,
        "the mark is left",
    )

    var unmarked = rig.queue_spec("eu-unmarked", whole_host_spec())
    var raced = MarkRecord.new(
        unmarked.copy(), host("host-b"), now(rig), now(rig)
    )
    rig.store[].before_next(Hook.put_mark(raced))
    expect_opt_eq(
        end_unmark_err(rig.jobs, unmarked, cancelled()),
        Optional[JobStoreError](JobStoreError.stale(unmarked)),
        name,
        "an end that a new mark raced was not stale",
    )
    expect_opt_eq(
        state_of(rig.jobs, unmarked),
        Optional[JobState](JobState.Queued),
        name,
        "a raced end changed the job",
    )
    expect_mark(
        get_mark_ok(rig.jobs, unmarked, name, "reads the mark"),
        raced,
        name,
        "the raced mark is not the one the other writer made",
    )

    var plain = rig.queue_spec("eu-plain", whole_host_spec())
    var ended_plain = end_unmark_ok(
        rig.jobs, plain, cancelled(), name, "ends"
    )
    expect_eq(ended_plain.state, JobState.Cancelled, name, "not cancelled")
    check(rig.raw(mark_key(plain)) is None, name, "a mark was made")

    var kept_pair = marked(rig, "eu-kept")
    var kept = kept_pair[0].copy()
    var first = end_job_ok(
        rig.jobs, kept, cancelled(), name, "ends, mark kept"
    )
    rig.tick()
    commits = rig.store[].commit_stats().txns
    var second = end_unmark_ok(
        rig.jobs,
        kept,
        JobEnd.lost(),
        name,
        "an ended job did not keep its first end",
    )
    check(second == first, name, "an ended job did not keep its first end")
    expect_eq(
        rig.store[].commit_stats().txns,
        commits + 1,
        name,
        "the unmark of an ended job took other than one commit",
    )
    check(
        get_mark_ok(rig.jobs, kept, name, "reads the mark") is None,
        name,
        "its mark is left",
    )

    before = rig.snapshot()
    var third = end_unmark_ok(
        rig.jobs,
        kept,
        JobEnd.lost(),
        name,
        "an ended job without a mark did not answer its record",
    )
    check(
        third == first,
        name,
        "an ended job without a mark did not answer its record",
    )
    expect_eq(
        rig.snapshot(), before, name, "an ended job without a mark wrote"
    )

    var wrong = rig.queue_spec("eu-wrong", whole_host_spec())
    _ = put_mark_ok(
        rig.jobs,
        MarkRecord.new(wrong.copy(), host("host-c"), now(rig), now(rig)),
        name,
        "marks",
    )
    before = rig.snapshot()
    expect_opt_eq(
        end_unmark_err(rig.jobs, wrong, exited(0)),
        Optional[JobStoreError](
            JobStoreError.illegal_transition(
                wrong, JobState.Queued, JobState.Succeeded
            )
        ),
        name,
        "an end a queued job cannot make was not refused",
    )
    var missing = job_id("eu-missing")
    expect_opt_eq(
        end_unmark_err(rig.jobs, missing, cancelled()),
        Optional[JobStoreError](JobStoreError.not_found(missing)),
        name,
        "an unknown job was not refused",
    )
    expect_eq(rig.snapshot(), before, name, "a refused end wrote")


def delete_mark_removes_the_mark_it_read[B: Backend](backend: B) raises:
    """A delete removes a mark at the version read and says it did; with no
    mark it writes nothing; a mark that changed before its commit is stale and
    kept."""
    var name = String("delete_mark_removes_the_mark_it_read")
    var rig = make_rig(backend)
    var pair = marked(rig, "dm-1")
    var id = pair[0].copy()
    var key = mark_key(id)
    rig.store[].before_next(rewrite(rig, key))
    var row = value_at(rig, key)
    expect_opt_eq(
        delete_mark_err(rig.jobs, id),
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a delete over a changed mark was not stale",
    )
    check(same_bytes(value_at(rig, key), row), name, "deleted")
    check(
        delete_mark_ok(rig.jobs, id, name, "deletes"), name, "not deleted"
    )
    check(
        get_mark_ok(rig.jobs, id, name, "reads the mark") is None,
        name,
        "the mark is left",
    )
    var before = rig.snapshot()
    check(
        not delete_mark_ok(rig.jobs, id, name, "deletes again"),
        name,
        "a second delete",
    )
    expect_eq(rig.snapshot(), before, name, "a delete of nothing wrote")
    expect_opt_eq(
        state_of(rig.jobs, id),
        Optional[JobState](JobState.Queued),
        name,
        "the delete changed the job",
    )


def a_marks_hello_wait_is_written_once[B: Backend](backend: B) raises:
    """A mark's hello wait (`JobStore.wait_for_hello`) is written once and
    never moved later: the first call writes it with the mark's other fields
    and a later build's field as they were; a second, with a later time, by
    another writer, writes nothing; a call naming another host, or a job with
    no mark, writes nothing; a mark another writer changed between the read and
    the commit is stale and keeps no wait; and a rewrite of the mark without
    the wait (a pass took the mark back) clears it."""
    var name = String("a_marks_hello_wait_is_written_once")
    var rig = make_rig(backend)
    var pair = marked(rig, "hw-1")
    var id = pair[0].copy()
    var mark = pair[1].copy()
    var key = mark_key(id)
    var row = written_value(rig, key)
    rig.put_raw(key, with_later_field(row))
    var read_ = mark_of(rig.jobs, id, name)
    var a = host("host-a")
    var by = after(now(rig), 15)
    check(
        wait_ok(rig.jobs, id, a, by, name, "the first wait was not written"),
        name,
        "the first wait was not written",
    )
    var waiting = mark_of(rig.jobs, id, name)
    expect_opt_eq(
        waiting.hello_by,
        Optional[StoreTime](by),
        name,
        "the wait is not the one given",
    )
    var without_wait = waiting.copy()
    without_wait.hello_by = None
    check(without_wait == read_, name, "more than the wait changed")
    check(mark.hello_by is None, name, "a new mark waits")
    check(
        holds_sevens(later_field(rig, key)),
        name,
        "a later build's field was lost",
    )

    var unmarked = rig.queue_spec("hw-2", whole_host_spec())
    var other = rig.other()
    var before = rig.snapshot()
    check(
        not wait_ok(
            other,
            id,
            a,
            after(by, 10),
            name,
            "another writer's wait",
        ),
        name,
        "another writer moved the wait",
    )
    check(
        not wait_ok(
            rig.jobs, id, host("host-b"), by, name, "a wait on another host"
        ),
        name,
        "a wait was written over another host's mark",
    )
    check(
        not wait_ok(
            rig.jobs, unmarked, a, by, name, "a wait for an unmarked job"
        ),
        name,
        "a wait was written for a job with no mark",
    )
    expect_eq(
        rig.snapshot(), before, name, "a wait that changes nothing wrote"
    )
    check(rig.raw(mark_key(unmarked)) is None, name, "a mark was made")

    var raced_pair = marked(rig, "hw-3")
    var raced = raced_pair[0].copy()
    rig.store[].before_next(rewrite(rig, mark_key(raced)))
    expect_opt_eq(
        wait_err(rig.jobs, raced, a, by),
        Optional[JobStoreError](JobStoreError.stale(raced)),
        name,
        "a wait over a changed mark was not stale",
    )
    var kept = mark_of(rig.jobs, raced, name)
    check(kept.hello_by is None, name, "a stale wait was written")

    var taken_back = waiting.copy()
    taken_back.hello_by = None
    _ = put_mark_ok(rig.jobs, taken_back, name, "rewrites")
    var cleared = mark_of(rig.jobs, id, name)
    check(
        cleared.hello_by is None, name, "a mark taken back kept its wait"
    )
    check(
        holds_sevens(later_field(rig, key)),
        name,
        "the rewrite lost a later build's field",
    )


def a_mark_that_loses_to_an_end_or_another_mark_is_stale[
    B: Backend
](backend: B) raises:
    """A mark whose job ended, or whose row another mark took, between its
    reads and its commit is stale and writes nothing: no mark is left on a job
    that has ended."""
    var name = String("a_mark_that_loses_to_an_end_or_another_mark_is_stale")
    var rig = make_rig(backend)
    var ending = rig.queue_spec("ms-ending", whole_host_spec())
    rig.store[].before_next(Hook.end_job(ending, cancelled()))
    var mark = MarkRecord.new(
        ending.copy(), host("host-a"), now(rig), now(rig)
    )
    expect_opt_eq(
        put_mark_err(rig.jobs, mark),
        Optional[JobStoreError](JobStoreError.stale(ending)),
        name,
        "a mark over an ended job was not stale",
    )
    check(rig.raw(mark_key(ending)) is None, name, "a mark was left")
    expect_opt_eq(
        state_of(rig.jobs, ending),
        Optional[JobState](JobState.Cancelled),
        name,
        "the other writer's end did not land",
    )

    var taken = rig.queue_spec("ms-taken", whole_host_spec())
    var first = MarkRecord.new(
        taken.copy(), host("host-b"), now(rig), now(rig)
    )
    rig.store[].before_next(Hook.put_mark(first))
    var second = MarkRecord.new(
        taken.copy(), host("host-c"), now(rig), now(rig)
    )
    expect_opt_eq(
        put_mark_err(rig.jobs, second),
        Optional[JobStoreError](JobStoreError.stale(taken)),
        name,
        "a mark over a new mark was not stale",
    )
    expect_mark(
        get_mark_ok(rig.jobs, taken, name, "reads the mark"),
        first,
        name,
        "the mark left is not the other writer's",
    )

    var key = mark_key(taken)
    rig.store[].before_next(rewrite(rig, key))
    expect_opt_eq(
        put_mark_err(rig.jobs, second),
        Optional[JobStoreError](JobStoreError.stale(taken)),
        name,
        "a mark over a changed mark was not stale",
    )
