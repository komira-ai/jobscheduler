# =============================================================================
# test_requeue.mojo: requeues as the scheduler reports them for the log: the
# lease given up, its worker, and why; and memory sizes written in GiB.
#
# The ported tests of crates/js-sched/src/requeue.rs, in its order:
# `each_reason_reads_differently`, `only_lost_leases_count_toward_the_cap`,
# `sizes_read_in_gib`. Then tests of what the Rust tests leave unrun: each
# reason's words in full, how each reason ends its run (`run_end`), more
# sizes at the rounding edges, and the equality Rust derives.
#
# Catches: two reasons that read the same in the log, an empty one, or words
# that drift from the Rust release's; a reason that counts toward the cap on
# lost leases though its own budget bounds it, or a lost lease left out; a
# size shown in bytes, rounded to a whole GiB it is not, rounded down where
# Rust rounds to the nearest, or with one decimal digit; a memory kill
# recorded as a plain requeue (its minutes would be learned wrong); two reasons
# or two requeues taken for equal when a payload or a field differs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Gib, Requeue, RequeueReason
from js_types.sched import LeaseId, LostWhy, OperationId, WorkerId
from js_types.sched.usage import RunEnd

comptime GIB: UInt64 = 1 << 30


def _all() -> List[RequeueReason]:
    var all = List[RequeueReason]()
    all.append(RequeueReason.Silent)
    all.append(RequeueReason.Replaced)
    all.append(RequeueReason.Reconnected)
    all.append(RequeueReason.NotStarted)
    all.append(RequeueReason.OutOfMemory(booked=GIB, raised=2 * GIB))
    all.append(RequeueReason.NodeMemoryPressure)
    all.append(RequeueReason.SessionSwitch)
    all.append(RequeueReason.Restarted)
    all.append(RequeueReason.Lost(LostWhy.Fenced))
    all.append(RequeueReason.Lost(LostWhy.DaemonRestarted))
    all.append(RequeueReason.Infra)
    return all^


def test_each_reason_reads_differently() raises:
    var all = _all()
    var text = List[String]()
    for reason in all:
        text.append(String(reason))
    for i in range(len(text)):
        assert_true(text[i].byte_length() > 0)
        for j in range(i + 1, len(text)):
            assert_true(text[i] != text[j], text[i])
    assert_true("silent" in text[0], text[0])
    assert_true("another daemon process" in text[1], text[1])
    assert_true("reconnected" in text[2], text[2])
    assert_true("start grace" in text[3], text[3])
    assert_true("with 1 GiB booked" in text[4], text[4])
    assert_true("with 2 GiB booked" in text[4], text[4])
    assert_true("same booking" in text[5], text[5])
    assert_true("session switch grace" in text[6], text[6])
    assert_true("killed the run before registering" in text[7], text[7])
    assert_true("fenced" in text[8], text[8])
    assert_true("daemon restarted while" in text[9], text[9])


def test_only_lost_leases_count_toward_the_cap() raises:
    var lost = List[RequeueReason]()
    lost.append(RequeueReason.Silent)
    lost.append(RequeueReason.Replaced)
    lost.append(RequeueReason.Reconnected)
    lost.append(RequeueReason.Restarted)
    var budgeted = List[RequeueReason]()
    budgeted.append(RequeueReason.NotStarted)
    budgeted.append(RequeueReason.SessionSwitch)
    budgeted.append(RequeueReason.OutOfMemory(booked=GIB, raised=2 * GIB))
    budgeted.append(RequeueReason.NodeMemoryPressure)
    budgeted.append(RequeueReason.Lost(LostWhy.Fenced))
    budgeted.append(RequeueReason.Lost(LostWhy.DaemonRestarted))
    budgeted.append(RequeueReason.Infra)
    for reason in lost:
        assert_true(reason.is_loss(), String(reason))
    for reason in budgeted:
        assert_false(reason.is_loss(), String(reason))


def test_sizes_read_in_gib() raises:
    assert_equal(String(Gib(GIB)), "1 GiB")
    assert_equal(String(Gib(64 * GIB)), "64 GiB")
    assert_equal(String(Gib(3 << 29)), "1.50 GiB")
    assert_equal(String(Gib(0)), "0 GiB")
    assert_equal(String(Gib(UInt64.MAX)), "17179869184.00 GiB")
    assert_equal(String(Gib(GIB + 1)), "1.00 GiB")


def test_sizes_round_to_the_nearest_hundredth_with_two_digits() raises:
    # One byte short of a GiB rounds up to it; one byte rounds down to zero.
    assert_equal(String(Gib(GIB - 1)), "1.00 GiB")
    assert_equal(String(Gib(1)), "0.00 GiB")
    # A hundredth below ten keeps its leading zero.
    assert_equal(String(Gib(53_687_091)), "0.05 GiB")
    assert_equal(String(Gib(5 << 29)), "2.50 GiB")
    assert_equal(String(Gib(7 * GIB // 4)), "1.75 GiB")
    assert_true(Gib(GIB) == Gib(GIB))
    assert_false(Gib(GIB) == Gib(GIB + 1))
    assert_true(Gib(GIB) != Gib(GIB + 1))
    assert_false(Gib(GIB) != Gib(GIB))
    assert_equal(Gib(GIB).value, GIB)


def test_each_reason_reads_as_the_rust_release_writes_it() raises:
    var all = _all()
    assert_equal(String(all[0]), "the node was silent past the lease grace")
    assert_equal(
        String(all[1]),
        "another daemon process registered as the node and does not run it (handover grace over)",
    )
    assert_equal(String(all[2]), "the daemon reconnected and does not list it as running")
    assert_equal(String(all[3]), "the node has not listed it as running within the start grace")
    assert_equal(
        String(all[4]),
        "the action passed its memory limit with 1 GiB booked; it runs again with 2 GiB booked",
    )
    assert_equal(
        String(all[5]),
        (
            "the node killed it for memory below the action's own limit (node memory pressure);"
            " it runs again with the same booking"
        ),
    )
    assert_equal(
        String(all[6]),
        (
            "the node was silent past the session switch grace while it switched the GUI"
            " session for the lease"
        ),
    )
    assert_equal(
        String(all[7]),
        "the daemon restarted, and its successor killed the run before registering",
    )
    assert_equal(
        String(all[8]),
        "the farm lost the run (the node lost contact with the server and fenced the run); it runs again",
    )
    assert_equal(
        String(all[9]),
        "the farm lost the run (the daemon restarted while the action ran); it runs again",
    )
    assert_equal(String(all[10]), "the farm could not run the action (infra failure); it runs again")
    assert_equal(
        String(RequeueReason.OutOfMemory(booked=3 << 29, raised=4 * GIB)),
        "the action passed its memory limit with 1.50 GiB booked; it runs again with 4 GiB booked",
    )


def test_a_memory_kill_ends_its_run_as_a_kill_and_every_other_reason_as_a_requeue() raises:
    assert_true(RequeueReason.OutOfMemory(booked=GIB, raised=2 * GIB).run_end() == RunEnd.KilledAtLimit)
    assert_true(RequeueReason.NodeMemoryPressure.run_end() == RunEnd.BackstopKilled)
    var requeued = List[RequeueReason]()
    requeued.append(RequeueReason.Silent)
    requeued.append(RequeueReason.Replaced)
    requeued.append(RequeueReason.Reconnected)
    requeued.append(RequeueReason.NotStarted)
    requeued.append(RequeueReason.SessionSwitch)
    requeued.append(RequeueReason.Restarted)
    requeued.append(RequeueReason.Lost(LostWhy.Fenced))
    requeued.append(RequeueReason.Lost(LostWhy.DaemonRestarted))
    requeued.append(RequeueReason.Infra)
    for reason in requeued:
        assert_true(reason.run_end() == RunEnd.Requeued, String(reason))


def test_reasons_are_equal_only_with_the_same_variant_and_payload() raises:
    var all = _all()
    for i in range(len(all)):
        assert_true(all[i] == all[i].copy(), String(all[i]))
        for j in range(len(all)):
            if i != j:
                assert_false(all[i] == all[j], String(all[i]))
                assert_true(all[i] != all[j], String(all[i]))
    var oom = RequeueReason.OutOfMemory(booked=GIB, raised=2 * GIB)
    assert_true(oom == RequeueReason.OutOfMemory(booked=GIB, raised=2 * GIB))
    assert_false(oom == RequeueReason.OutOfMemory(booked=GIB, raised=3 * GIB))
    assert_false(oom == RequeueReason.OutOfMemory(booked=2 * GIB, raised=2 * GIB))
    assert_true(RequeueReason.Lost(LostWhy.Fenced) == RequeueReason.Lost(LostWhy.Fenced))


def _requeue(op: UInt64, seq: UInt64, worker: String, reason: RequeueReason) -> Requeue:
    return Requeue(
        operation=OperationId(op),
        lease=LeaseId.new(1, seq),
        worker=WorkerId.new(worker),
        reason=reason,
    )


def test_a_requeue_equals_its_copy_until_a_field_differs() raises:
    var r = _requeue(1, 2, "a", RequeueReason.Silent)
    assert_true(r == r.copy())
    assert_true(r == _requeue(1, 2, "a", RequeueReason.Silent))
    assert_false(r == _requeue(2, 2, "a", RequeueReason.Silent))
    assert_false(r == _requeue(1, 3, "a", RequeueReason.Silent))
    assert_false(r == _requeue(1, 2, "b", RequeueReason.Silent))
    assert_false(r == _requeue(1, 2, "a", RequeueReason.Replaced))
    assert_true(r != _requeue(1, 2, "a", RequeueReason.Replaced))
    assert_true(r.operation == OperationId(1))
    assert_true(r.lease == LeaseId.new(1, 2))
    assert_true(r.worker == WorkerId.new("a"))
    assert_true(r.reason == RequeueReason.Silent)


def main() raises:
    test_each_reason_reads_differently()
    test_only_lost_leases_count_toward_the_cap()
    test_sizes_read_in_gib()
    test_sizes_round_to_the_nearest_hundredth_with_two_digits()
    test_each_reason_reads_as_the_rust_release_writes_it()
    test_a_memory_kill_ends_its_run_as_a_kill_and_every_other_reason_as_a_requeue()
    test_reasons_are_equal_only_with_the_same_variant_and_payload()
    test_a_requeue_equals_its_copy_until_a_field_differs()
    print("test_requeue: PASS")
