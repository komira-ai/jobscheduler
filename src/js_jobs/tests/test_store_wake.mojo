# =============================================================================
# test_store_wake.mojo: what the job store tells the other servers of its store
# after its commits (`Wake`): the notices a placement, a cancel, a free and the
# backfill send, read from a recording store over the in-memory fake.
#
# The ported tests of crates/js-jobs/src/store/wake_tests.rs, under their Rust
# names, on a `_Core` over `RecordingStore[Fake]`.
#
# Deferred (they need the suite's `Interfere` hooks, which this package's tests
# cannot import; they are in the `js_jobs_suite` package):
#   - a_submit_wakes_the_queue_and_a_write_that_did_not_happen_wakes_nothing
#     (`fail_after`).
#   - a_submit_that_loses_its_race_tells_nothing_of_its_own (`before_next`).
#
# Differences from the Rust code:
#   - The job store is a `_Core`, and each `JobStore` method the Rust test
#     calls is the free function of its topic module. The backfill of the last
#     test is `open_indexes` on a second core over the same store (what
#     `JobStore::new` does after its schema step).
#   - A refused claim is checked with a helper that answers whether
#     `place_claimed` raised.
#   - The suite's `share()` and `exited(0)` are written here: a shape of 2000
#     millicores, 1 GiB of memory, 4 GiB of disk and 1 accelerator, and an exit
#     with code 0 and no output (the notices do not depend on the output).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Notice, RecordingStore, Txn
from js_types import HostId, JobId

from js_jobs import keys
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import RandomIds
from js_jobs.record import Booked
from js_jobs.result import JobEnd, Output
from js_jobs.states import EndReason, JobState
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.ending import end_job
from js_jobs.store.indexing import open_indexes
from js_jobs.store.jobs import NewJob
from js_jobs.store.jobs_insert import insert_queued
from js_jobs.store.jobs_moves import free, place, request_cancel, transition
from js_jobs.store.whole import Placement, place_claimed
from js_jobs.wake import Wake

comptime Recorded = RecordingStore[Fake]
comptime Core = _Core[Recorded, RandomIds]


def _opened() -> Core:
    """A core over a recording store over the in-memory fake."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var recording = ArcPointer[Recorded](RecordingStore(fake^))
    return Core(recording^, RandomIds(), SCHEMA_VERSION)


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _job_id(text: String) raises -> JobId:
    return JobId.parse(text)


def _share() -> Booked:
    """A share of a host: 2000 millicores, 1 GiB, 4 GiB of disk, 1
    accelerator."""
    return Booked.shape(2000, UInt64(1) << 30, UInt64(1) << 32, 1, 0)


def _wakes(core: Core) raises -> List[Wake]:
    """The wakes the notices sent since the last call asked for, in the order
    sent."""
    var notices = core.store[].notices()
    core.store[].clear()
    var wakes = List[Wake]()
    for i in range(len(notices)):
        var wake = Wake.of(notices[i])
        assert_true(Bool(wake), "a job store's notice")
        wakes.append(wake.value().copy())
    return wakes^


def _submit(core: Core, text: String) raises -> Bool:
    """Submits the job `text`; whether it was recorded by this call."""
    var job = NewJob(
        id=Optional[JobId](_job_id(text)),
        spec=full_spec(),
        priority=0,
        client=None,
    )
    return insert_queued(core, job).created


def _placed(core: Core, text: String) raises -> JobId:
    assert_true(_submit(core, text))
    var id = _job_id(text)
    _ = place(core, id, _host("host-a"), _share())
    return id^


def _running(core: Core, text: String) raises -> JobId:
    var id = _placed(core, text)
    _ = transition(core, id, JobState.Placed, JobState.Starting)
    _ = transition(core, id, JobState.Starting, JobState.Running)
    _ = _wakes(core)
    return id^


def _refused(core: Core, job: JobId, host: HostId) -> Bool:
    """Whether `place_claimed` of `job` on `host` raised."""
    try:
        _ = place_claimed(core, job, host, _share(), Placement(), None)
        return False
    except:
        return True


def test_a_placement_tells_its_host_and_a_refused_claim_tells_nothing() raises:
    """A placement, by a plain commit or a claim, tells the host it was placed
    on, and does not wake the queue; a claim that is refused tells nothing.
    Catches a placement whose start reaches a poll held on another server only
    at its recheck."""
    var core = _opened()
    _ = _placed(core, "job-1")
    var first = _wakes(core)
    assert_equal(len(first), 2)
    assert_true(first[0] == Wake.queue())
    assert_true(first[1] == Wake.host(_host("host-a")))
    assert_true(_submit(core, "job-2"))
    _ = _wakes(core)
    var b = _host("host-b")
    var job = _job_id("job-2")
    _ = place_claimed(core, job, b, _share(), Placement(), None)
    var claimed = _wakes(core)
    assert_equal(len(claimed), 1)
    assert_true(claimed[0] == Wake.host(b.copy()))
    assert_true(_refused(core, job, b), "the job is placed already")
    assert_equal(len(_wakes(core)), 0)


def test_a_cancel_wakes_the_queue_and_tells_the_host_of_its_stop() raises:
    """A cancel wakes the queue whatever the job's state: a running job's also
    tells its host, whose stop it wrote, first; a second cancel, which writes
    nothing, tells nothing. Catches a cancel whose stop waits for the host's
    recheck, and a queue not woken by a cancel."""
    var core = _opened()
    var running = _running(core, "job-1")
    _ = request_cancel(core, running)
    var first = _wakes(core)
    assert_equal(len(first), 2)
    assert_true(first[0] == Wake.host(_host("host-a")))
    assert_true(first[1] == Wake.queue())
    _ = request_cancel(core, running)
    assert_equal(len(_wakes(core)), 0)
    assert_true(_submit(core, "job-2"))
    _ = _wakes(core)
    _ = request_cancel(core, _job_id("job-2"))
    var queued = _wakes(core)
    assert_equal(len(queued), 1)
    assert_true(queued[0] == Wake.queue())


def test_a_free_wakes_the_queue() raises:
    """The end of a job its host reported tells no one (the host stopped it, and
    its allocation is still releasing), and the free of that allocation wakes
    the queue: the room is back. Catches a free that waits for another server's
    tick to be placed into."""
    var core = _opened()
    var id = _running(core, "job-1")
    _ = end_job(core, id, JobEnd.exited(0, Output()))
    assert_equal(len(_wakes(core)), 0)
    _ = free(core, id, EndReason.Exited)
    var freed = _wakes(core)
    assert_equal(len(freed), 1)
    assert_true(freed[0] == Wake.queue())


def test_the_backfill_of_a_queued_entry_wakes_the_queue() raises:
    """The backfill that indexes a queued job the index does not hold wakes the
    queue in its batch: the job is placeable now. Catches a batch of commits
    that tells nothing."""
    var core = _opened()
    assert_true(_submit(core, "job-1"))
    var entry = String(keys.QUEUED) + "job-1"
    var removed = core.store[].txn(Txn().delete(entry.copy(), Cond.any()))
    assert_true(removed.is_ok(), "the entry is gone")
    _ = _wakes(core)
    var reopened = Core(core.store.copy(), RandomIds(), SCHEMA_VERSION)
    open_indexes(reopened)
    var woken = _wakes(core)
    assert_equal(len(woken), 1)
    assert_true(woken[0] == Wake.queue())
    assert_true(Bool(core.store[].get(entry)), "the entry is back")


def test_every_notice_sent_is_a_wake() raises:
    """The notices are the wakes' own: what the store is asked to send reads
    back as the wake. Catches a notice of the job store that a server's
    listener cannot read."""
    var core = _opened()
    _ = _placed(core, "job-1")
    var notices = core.store[].notices()
    assert_equal(len(notices), 2)
    assert_true(notices[0] == Wake.queue().notice())
    assert_true(notices[1] == Wake.host(_host("host-a")).notice())


def main() raises:
    test_a_placement_tells_its_host_and_a_refused_claim_tells_nothing()
    test_a_cancel_wakes_the_queue_and_tells_the_host_of_its_stop()
    test_a_free_wakes_the_queue()
    test_the_backfill_of_a_queued_entry_wakes_the_queue()
    test_every_notice_sent_is_a_wake()
    print("test_store_wake.mojo: PASS")
