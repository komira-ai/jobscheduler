# =============================================================================
# test_job_open_busy.mojo: a server opens its job store over a real Postgres
# store (src/js_state_testdb) while another server changes jobs without a
# pause, as the old instance of a start-first update does on a busy farm.
#
# The port of the test `a_server_opens_its_job_store_while_another_changes_
# jobs_without_a_pause` of crates/js-lease-server/src/job_store_busy_tests.rs.
#
# Nothing here waits on time. The opener's store reads its clock once at the
# start of every call, before it takes a connection or a lock, so the clock is
# where the serving server's writes are put: each reading first makes the
# serving server move one job one step through its life (place it, start it,
# run it, end it, or queue a new one in place of one that ended), and then
# answers the shared manual clock. Between any two calls of the open, a job has
# changed. The writer never pauses, and a count bounds it.
#
# The open finishes with changes still left to the writer, so it did not need
# the writer to stop; every change of the serving server committed at its first
# try; the open never scanned the whole job table; and every job that was
# waiting before the boot and still waits has its deadline floor of the boot
# plus the grace, each job ended at the boot its retention end raised to the
# same instant.
#
# Differences from the Rust test: the serving server's state lives behind an
# `ArcPointer` shared with the clock, whose `now_ns` cannot raise, so a change
# that fails is kept (`failed`) and asserted empty; the serving server's live
# jobs are a list scanned for the lowest id.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import Clock, ManualClock
from js_jobs import (
    BOOT_GRACE_NS,
    Booked,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    NewJob,
    RandomIds,
    Retention,
)
from js_jobs.codec.fixtures import full_spec
from js_jobs.keys import JOB
from js_jobs._log import LogSink
from js_state import StoreTime
from js_state.postgres import PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer
from js_types import HostId
from js_jobs_suite.interfere import Interfere, Read

from js_store.job_open import JobStoreSetup, open_kept

comptime _DB = "busy_test"
comptime _JOBS = 60
comptime _STEPS = 600
comptime _SECOND_NS = UInt64(1_000_000_000)

comptime _Plain = PostgresStore[ManualClock]


@fieldwise_init
struct _Live(Copyable, Movable):
    """A job the serving server holds that has not ended."""

    var id: String
    var state: JobState


struct _Serving(Movable):
    """The serving server: its own job store over its own connections to the
    database, and the jobs it holds that have not ended, with their states."""

    var jobs: JobStore[_Plain, RandomIds]
    var live: List[_Live]
    var left: Int
    """How many changes it may still make."""
    var made: Int
    """How many changes it made, each committed at its first try."""
    var queued: Int
    """How many jobs it has queued."""
    var failed: String
    """What the first change that failed said, empty when none failed."""

    def __init__(out self, var jobs: JobStore[_Plain, RandomIds]):
        self.jobs = jobs^
        self.live = List[_Live]()
        self.left = _STEPS
        self.made = 0
        self.queued = 0
        self.failed = String()

    def queue(mut self) raises:
        """Queues a new job."""
        var text = String("busy-") + _padded(self.queued)
        self.queued += 1
        var id = JobId.parse(text)
        _ = self.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](id.copy()),
                spec=full_spec(),
                priority=0,
                client=None,
            )
        )
        self.live.append(_Live(text^, JobState.Queued))

    def step(mut self) raises:
        """Moves its oldest live job (the lowest id, the first the open reads)
        one step: queued to placed, placed to starting, starting to running,
        running to ended; a job that ends is replaced by a new queued one, so
        the farm stays as busy. Each change is one commit, and must hold at its
        first try: the opener never makes the serving server lose a write."""
        var at = 0
        for i in range(len(self.live)):
            if self.live[i].id < self.live[at].id:
                at = i
        var taken = self.live.pop(at)
        var id = JobId.parse(taken.id)
        var next = JobState.Running
        if taken.state == JobState.Queued:
            _ = self.jobs.place(id, HostId.new("busy-host"), _booked())
            next = JobState.Placed
        elif taken.state == JobState.Placed:
            _ = self.jobs.transition(id, taken.state, JobState.Starting)
            next = JobState.Starting
        elif taken.state == JobState.Starting:
            _ = self.jobs.transition(id, taken.state, JobState.Running)
            next = JobState.Running
        else:
            _ = self.jobs.end_job(id, JobEnd.lost())
            next = JobState.Lost
        self.made += 1
        if next.is_ended():
            self.queue()
        else:
            self.live.append(_Live(taken.id.copy(), next))


def _padded(n: Int) -> String:
    """`n` as five digits."""
    var text = String(n)
    while text.byte_length() < 5:
        var joined = String("0") + text
        text = joined^
    return text^


def _booked() -> Booked:
    """What one placement books."""
    return Booked.shape(1000, UInt64(1) << 30, 0, 0, 0)


struct _Busy(Clock, Copyable, Movable):
    """The opener's store clock: each reading first makes the serving server
    change one job, while it has changes left, then answers `clock`."""

    var clock: ManualClock
    var serving: ArcPointer[_Serving]

    def __init__(out self, clock: ManualClock, serving: ArcPointer[_Serving]):
        self.clock = clock.copy()
        self.serving = serving.copy()

    def now_ns(self) -> UInt64:
        ref serving = self.serving[]
        if serving.left > 0:
            serving.left -= 1
            try:
                serving.step()
            except e:
                if serving.failed.byte_length() == 0:
                    serving.failed = String(e)
        return self.clock.now_ns()


def _record(jobs: JobStore[PostgresStore[_Busy], RandomIds], id: JobId) raises -> JobRecord:
    return jobs.get_job(id).value().copy()


def test_a_server_opens_its_job_store_while_another_changes_jobs_without_a_pause(
    server: TestServer,
) raises:
    """The open finishes with changes left to the serving server, every change
    of the serving server committed at its first try, the open scanned no job
    table, each job waiting at the boot that waits still has the boot's floor,
    each job ended at the boot has its retention end raised to it, and a
    reading with no change left changes no job."""
    var config = PostgresConfig.parse(server.config_url(_DB))
    _ = apply(config, embedded(), latest())
    var clock = ManualClock()
    clock.advance_ns(3600 * _SECOND_NS)
    var tables = ArcPointer[_Plain](_Plain.open(config).with_clock(clock.copy()))
    var jobs = JobStore[_Plain, RandomIds].new(tables, RandomIds()).with_retention(
        Retention.new(60 * _SECOND_NS)
    )
    var serving = ArcPointer[_Serving](_Serving(jobs^))
    for _ in range(_JOBS):
        serving[].queue()
    # A first stretch of work, so the open meets jobs in every state: ended
    # ones (whose retention end the raise moves), a running one, and waiting
    # ones.
    for _ in range(_JOBS // 2):
        serving[].step()
    var before = serving[].made
    var at_boot_ids = List[JobId]()
    var at_boot_states = List[JobState]()
    for n in range(serving[].queued):
        var id = JobId.parse(String("busy-") + _padded(n))
        at_boot_states.append(serving[].jobs.get_job(id).value().state)
        at_boot_ids.append(id^)

    var opener = ArcPointer[Interfere[PostgresStore[_Busy]]](
        Interfere[PostgresStore[_Busy]](
            PostgresStore[_Busy].open(config).with_clock(_Busy(clock, serving))
        )
    )
    var setup = JobStoreSetup(
        String("--job-listen"),
        Retention.DEFAULT,
        100_000,
        Retention.ALLOCATION_DEFAULT,
    )
    var boot = StoreTime(clock.now_ns())
    var opened = open_kept(opener.copy(), RandomIds(), setup, LogSink())

    # The writer stops here: the checks below read through the opener's store,
    # whose clock would otherwise change jobs under them.
    var left = serving[].left
    serving[].left = 0
    var made = serving[].made
    assert_equal(serving[].failed, String(), "a change of the serving server failed")
    assert_true(
        left > 0,
        "the open needed the serving server to stop: all "
        + String(made - before)
        + " changes made before it finished",
    )
    var reads = opener[].take_reads()
    var scans = 0
    for i in range(len(reads)):
        if reads[i] == Read.scan(String(JOB)):
            scans += 1
    # The open reads the live rows by their entries, never the whole job table.
    assert_equal(scans, 0, "the open scanned the job table")

    # Each job waiting at the boot that waits still has the boot's floor, and
    # each job ended at the boot has its retention end raised to the same
    # instant.
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var waiting_checked = 0
    var ended_checked = 0
    for i in range(len(at_boot_ids)):
        var job = opened.jobs[].get_job(at_boot_ids[i]).value().copy()
        var then = at_boot_states[i]
        var then_waits = (
            then == JobState.Queued
            or then == JobState.Placed
            or then == JobState.Starting
        )
        var now_waits = (
            job.state == JobState.Queued
            or job.state == JobState.Placed
            or job.state == JobState.Starting
        )
        if then_waits and now_waits:
            waiting_checked += 1
            assert_true(Bool(job.deadline_floor), "waiting job without the floor")
            assert_true(job.deadline_floor.value() == floor, "waiting job without the floor")
        if then.is_ended():
            ended_checked += 1
            assert_true(Bool(job.retention_ends), "ended job without a retention end")
            assert_true(
                job.retention_ends.value() == floor,
                "ended job without the raised retention end",
            )
    assert_true(waiting_checked > 0 and ended_checked > 0, "no waiting or no ended job to judge")

    # The checks read the clock with no change left, and changed nothing.
    assert_equal(serving[].made, made, "a reading with no change left changed a job")


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    test_a_server_opens_its_job_store_while_another_changes_jobs_without_a_pause(server)
    print("test_job_open_busy: PASS")
