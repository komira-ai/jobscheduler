# =============================================================================
# test_wake.mojo: which wakes a transaction asks for, and the notices that carry
# them.
#
# The port of crates/js-jobs/src/wake_tests.rs (all three tests).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import Cond, Notice, Txn, Version
from js_types import HostId, JobId

from js_jobs import keys
from js_jobs.wake import (
    HOST_CHANNEL,
    QUEUE_CHANNEL,
    Wake,
    channels,
    wakes_of,
)


def _host(id: String) raises -> HostId:
    return HostId.new(id)


def _notice(channel: String, payload: String) -> Notice:
    return Notice(channel=channel, payload=payload)


def test_a_queued_job_a_free_and_a_new_message_ask_for_their_wakes() raises:
    """A queued entry put, an on-host entry deleted and a new dispatch message
    each ask for their wake, each wake once however many operations ask for it.
    Catches a submit, a free or a dispatch message that wakes no one."""
    var txn = (
        Txn()
        .put(String(keys.QUEUED) + "job-1", List[UInt8](), Cond.any())
        .put(String(keys.QUEUED) + "job-2", List[UInt8](), Cond.any())
        .delete(String(keys.ON_HOST) + "host-b/job-3", Cond.any())
        .put(
            String(keys.DISPATCH) + "host-a/1-ab-start",
            String("m"),
            Cond.absent(),
        )
        .put(
            String(keys.DISPATCH) + "host-b/2-cd-stop",
            String("m"),
            Cond.absent(),
        )
    )
    var wakes = wakes_of(txn).keys()
    assert_equal(len(wakes), 3)
    assert_true(wakes[0] == Wake.queue())
    assert_true(wakes[1] == Wake.host(_host("host-a")))
    assert_true(wakes[2] == Wake.host(_host("host-b")))


def test_what_queues_frees_and_dispatches_nothing_asks_for_nothing() raises:
    """What changes no queue and writes no new message asks for nothing: a
    placement's own entries (the queued entry deleted, an on-host entry put), a
    claim's rewrite of a message at its version, an ack's delete, a new row
    outside the dispatch queue, a check, a message key whose host is not a host
    id, and a key under the queue that names no message. Catches wakes for
    every write (each claim would wake the poll that made it) and a host wake
    for a key that names no host."""
    var txn = (
        Txn()
        .delete(String(keys.QUEUED) + "job-1", Cond.any())
        .put(String(keys.ON_HOST) + "host-a/job-1", List[UInt8](), Cond.any())
        .put(
            String(keys.DISPATCH) + "host-a/1-ab-start",
            String("m"),
            Cond.version(Version(UInt64(3))),
        )
        .delete(String(keys.DISPATCH) + "host-a/1-ab-start", Cond.any())
        .put(keys.job(JobId.parse("job-1")), String("j"), Cond.absent())
        .put(
            String(keys.DISPATCH) + "not a host/1-ab-stop",
            String("m"),
            Cond.absent(),
        )
        .put(String(keys.DISPATCH) + "host-a", String("m"), Cond.absent())
        .check("hostbook/host-a", Cond.absent())
    )
    var wakes = wakes_of(txn)
    assert_true(wakes.is_empty(), String(len(wakes)) + " wakes")


def test_a_wake_survives_its_notice_and_other_notices_ask_for_none() raises:
    """Each wake's notice is read back as the same wake, and a notice of another
    channel, or of the host channel with no host id, asks for none. Catches a
    channel or payload that the sender and the listener spell differently."""
    var queue = Wake.queue()
    var host = Wake.host(_host("host-a"))
    assert_true(Wake.of(queue.notice()).value() == queue)
    assert_true(Wake.of(host.notice()).value() == host)
    assert_true(queue.notice() == _notice(QUEUE_CHANNEL, ""))
    assert_true(host.notice() == _notice(HOST_CHANNEL, "host-a"))
    assert_true(not Wake.of(_notice("elsewhere", "host-a")))
    assert_true(not Wake.of(_notice(HOST_CHANNEL, "not a host")))
    var names = channels()
    assert_equal(len(names), 2)
    assert_equal(names[0], QUEUE_CHANNEL)
    assert_equal(names[1], HOST_CHANNEL)


def main() raises:
    test_a_queued_job_a_free_and_a_new_message_ask_for_their_wakes()
    test_what_queues_frees_and_dispatches_nothing_asks_for_nothing()
    test_a_wake_survives_its_notice_and_other_notices_ask_for_none()
    print("test_wake: PASS")
