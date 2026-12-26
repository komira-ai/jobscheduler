# =============================================================================
# boot.mojo: the raise at boot while another server writes the tables.
#
# The port of crates/js-jobs/src/suite/boot.rs: each row is raised in a
# transaction of its own, a row another writer changed before its commit is
# read again and decided again alone, and a raise wider than one store batch
# takes one batch per group.
#
# Differences from the Rust code:
# - The second server of the first check is the hook of `Hook`: the closure
#   that rewrites the queued job, starts the placed one, places and runs the
#   queued one and sweeps the ended one is one `Hook` chain
#   (docs of HOOKS.md, site suite/boot.rs:59), run before the next commit; its
#   own asserts are checks of its steps.
# - A `Duration` is `UInt64` nanoseconds; `PAST_A_WEEK_NS` is `PAST_A_WEEK`.
# - A store error where Rust unwraps raises an `Error` naming the step; a store
#   error where Rust compares a `Result` is part of the assertion's message.
# - The unraised jobs of the second check are listed by their ids' text.
# =============================================================================

from js_jobs.ids import IdSource
from js_jobs.keys import job as job_key
from js_jobs.record_rows import JobRecord
from js_jobs.result import BOOT_GRACE_NS
from js_jobs.states import JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.written import GROUP
from js_state import Store, StoreTime
from js_state_conformance import Backend
from js_types import JobId

from .common_marks import now
from .fixtures import exited, host, share
from .harness import rig as make_rig
from .hooks import Hook
from .say import check, debug_list, expect_eq

# Seven days and an hour: past the retention end of a job ended at the start.
comptime PAST_A_WEEK_NS: UInt64 = (7 * 24 * 60 * 60 + 3600) * 1_000_000_000


def _stored[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Optional[JobRecord]:
    """The job `id` as stored, if it is."""
    try:
        return jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))


def _floor_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Optional[StoreTime]:
    """The deadline floor of the job `id`; none when it is not stored or has
    none."""
    var job = _stored(jobs, id)
    if job is None:
        return Optional[StoreTime]()
    return job.value().deadline_floor.copy()


def _is_floor(got: Optional[StoreTime], floor: StoreTime) -> Bool:
    """Whether `got` is `floor`."""
    return got is not None and got.value() == floor


def _raised[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], boot: StoreTime, name: String, what: String
) raises -> Int:
    """How many rows `raise_at_boot` raised at `boot`; a store error is the
    failed assertion `<name>: <what>`."""
    try:
        return jobs.raise_at_boot(boot)
    except e:
        raise Error(name + ": " + what + " (left: Err(" + String(e) + "))")


def _pad3(n: Int) -> String:
    """`n` in decimal, at least three digits wide (`{n:03}`)."""
    var text = String(n)
    while text.byte_length() < 3:
        text = String("0") + text
    return text^


def a_boot_raise_that_other_writers_beat_reads_each_row_again_alone[
    B: Backend
](backend: B) raises:
    """A raise whose first commit four rows of another writer beat (a queued
    job rewritten as it was, a placed job moved to starting, a queued job
    placed and run, an ended job deleted by the other server's sweep) commits
    the untouched row in that batch, reads the four again alone and decides
    each on what it holds now: the rewritten and the starting jobs get their
    floors, the running job and the deleted one get nothing, and the other
    writer's changes stand. Nothing is refused and a second raise at the same
    boot writes nothing. Catches a raise that refuses or starts over when one
    row changes under it (on a busy store that never ends), one that
    overwrites the other writer's change, and one that raises a row it did not
    read again."""
    var name = String(
        "a_boot_raise_that_other_writers_beat_reads_each_row_again_alone"
    )
    var rig = make_rig(backend)
    var gone = rig.running("ba-gone")
    try:
        _ = rig.jobs.end_job(gone, exited(0))
    except e:
        raise Error("ends: " + String(e))
    rig.clock.advance_ns(PAST_A_WEEK_NS)
    var calm = rig.queue("ba-calm")
    var raced = rig.queue("ba-raced")
    var moved = rig.placed("ba-moved")
    var run = rig.queue("ba-run")
    var boot = now(rig)
    var floor = boot.saturating_add(BOOT_GRACE_NS)

    var swept = List[JobId]()
    swept.append(gone.copy())
    rig.store[].before_next(
        Hook.rewrite_now(job_key(raced))
        .then(Hook.transition(moved, JobState.Placed, JobState.Starting))
        .then(Hook.place(run, host("host-b"), share()))
        .then(Hook.transition(run, JobState.Placed, JobState.Starting))
        .then(Hook.transition(run, JobState.Starting, JobState.Running))
        .then(Hook.delete_swept(swept))
    )

    expect_eq(
        _raised(
            rig.jobs,
            boot,
            name,
            (
                "the untouched job and the two still waiting after the other"
                " server's writes were not each raised once"
            ),
        ),
        3,
        name,
        (
            "the untouched job and the two still waiting after the other"
            " server's writes were not each raised once"
        ),
    )
    var floored = List[JobId]()
    floored.append(calm.copy())
    floored.append(raced.copy())
    floored.append(moved.copy())
    for i in range(len(floored)):
        check(
            _is_floor(_floor_of(rig.jobs, floored[i]), floor),
            name,
            floored[i].as_str() + " has no floor of the boot plus the grace",
        )
    var started = _stored(rig.jobs, moved)
    check(
        started is not None and started.value().state == JobState.Starting,
        name,
        "the raise undid the other server's start",
    )
    var ran = _stored(rig.jobs, run)
    check(ran is not None, name, "the job the other server ran is gone")
    check(
        ran.value().state == JobState.Running
        and ran.value().deadline_floor is None,
        name,
        (
            "the job the other server ran was raised from what was read"
            " before"
        ),
    )
    check(
        _stored(rig.jobs, gone) is None,
        name,
        "the ended job the other server deleted was written again",
    )
    expect_eq(
        _raised(
            rig.jobs,
            boot,
            name,
            "the raise left work for a second one at the same boot",
        ),
        0,
        name,
        "the raise left work for a second one at the same boot",
    )


def a_boot_raise_wider_than_a_batch_takes_a_batch_per_group[
    B: Backend
](backend: B) raises:
    """A raise of more rows than one store batch carries commits each row in a
    transaction of its own, one store batch (one sync) per `GROUP` rows, and
    raises every one. Catches a raise that sends one batch of every waiting job
    (a transaction that locks them all at once), and one that commits a row a
    round trip."""
    var name = String("a_boot_raise_wider_than_a_batch_takes_a_batch_per_group")
    var rig = make_rig(backend)
    var rows = 2 * GROUP + 1
    var ids = List[JobId]()
    for n in range(rows):
        ids.append(rig.queue(String("bw-") + _pad3(n)))
    var boot = now(rig)
    var before = rig.store[].commit_stats()

    expect_eq(
        _raised(rig.jobs, boot, name, "not every queued job was raised"),
        rows,
        name,
        "not every queued job was raised",
    )
    var after = rig.store[].commit_stats()
    var txns = after.txns - before.txns
    var syncs = after.syncs - before.syncs
    check(
        txns == UInt64(rows) and syncs == 3,
        name,
        (
            "the raise was not a transaction a row, three store batches for "
            + String(rows)
            + " rows (left: ("
            + String(txns)
            + ", "
            + String(syncs)
            + "), right: ("
            + String(rows)
            + ", 3))"
        ),
    )
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var unraised = List[String]()
    for i in range(len(ids)):
        if not _is_floor(_floor_of(rig.jobs, ids[i]), floor):
            unraised.append(ids[i].as_str())
    check(
        len(unraised) == 0,
        name,
        "jobs left without a floor: " + debug_list(unraised),
    )
