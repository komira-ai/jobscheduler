# =============================================================================
# test_sched_work.mojo: the vocabulary of scheduled work (operation, waiter and
# worker ids, the work key, the scheduler's resource vector, fault and failure
# kinds, outcomes, and the control-log records), with the variants of every
# data enum and the text of every Display.
#
# The ported tests of crates/js-types/src/sched/work.rs, then tests of the
# variants and fields those tests leave unread.
# =============================================================================

from std.collections import Set
from std.testing import assert_equal, assert_true, assert_false

from js_types.sched import (
    Answer,
    FarmFault,
    FarmRun,
    FencePolicy,
    Failure,
    ControlRecord,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    LostWhy,
    MemoryKill,
    MemoryRun,
    OperationId,
    Outcome,
    RefusalRecord,
    Refusal,
    ResultRecord,
    ResultRef,
    Resources,
    StartLease,
    Waiting,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import LeaseCost


def _gib(n: Int) -> UInt64:
    return UInt64(n) * UInt64(1073741824)


def _id(byte: Int) -> List[UInt8]:
    """A 32-byte identity of `byte` repeated."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(UInt8(byte))
    return out^


def _ref(byte: Int, size: Int) -> ResultRef:
    return ResultRef.new(_id(byte), UInt64(size))


def _cost(cpu: Int) -> LeaseCost:
    return LeaseCost(
        cpu_millis=UInt64(cpu),
        memory_bytes=UInt64(2),
        limit_bytes=UInt64(3),
        cold=False,
        retry=False,
        key_hash=UInt64(4),
    )


def _grant(term: Int, seq: Int, op: Int, worker: String) -> LeaseGrant:
    return LeaseGrant(
        lease=LeaseId.new(UInt64(term), UInt64(seq)),
        operation=OperationId(UInt64(op)),
        worker=WorkerId.new(worker),
        cost=_cost(1),
    )


def _done() -> Outcome:
    return Outcome.Completed(_ref(7, 42))


# --- ported from the Rust tests ----------------------------------------------


def test_each_farm_fault_reads_differently() raises:
    var text = List[String]()
    text.append(String(FarmFault.NodeMemoryPressure()))
    text.append(String(FarmFault.Lost(LostWhy.DaemonRestarted)))
    text.append(String(FarmFault.Lost(LostWhy.Fenced)))
    text.append(String(FarmFault.Infra()))
    assert_true("node memory pressure" in text[0])
    assert_equal(text[1], "the daemon restarted while the action ran")
    assert_equal(text[2], String(LostWhy.Fenced))
    assert_true("fenced" in text[2])
    assert_true("infra" in text[3])
    for i in range(len(text)):
        for j in range(i + 1, len(text)):
            assert_true(text[i] != text[j])


def test_fits_needs_every_axis() raises:
    var free = Resources.new(UInt64(4000), _gib(8))
    assert_true(free.fits(Resources.new(UInt64(4000), _gib(8))))
    assert_false(free.fits(Resources.new(UInt64(4001), UInt64(1))))
    assert_false(free.fits(Resources.new(UInt64(1), _gib(8) + UInt64(1))))


def test_without_memory_zeroes_only_memory() raises:
    var r = Resources.new(UInt64(2000), _gib(4)).with_gpus(UInt64(1)).with_vms(UInt64(2))
    assert_true(
        r.without_memory()
        == Resources.new(UInt64(2000), UInt64(0)).with_gpus(UInt64(1)).with_vms(UInt64(2))
    )


def test_fits_counts_whole_gpus() raises:
    var one_gpu = Resources.new(UInt64(4000), _gib(8)).with_gpus(UInt64(1))
    var gpu_action = Resources.new(UInt64(1000), _gib(1)).with_gpus(UInt64(1))
    assert_true(one_gpu.fits(gpu_action))
    assert_false(Resources.new(UInt64(4000), _gib(8)).fits(gpu_action))
    assert_false(one_gpu.fits(gpu_action.with_gpus(UInt64(2))))
    # A CPU action.
    assert_true(one_gpu.fits(Resources.new(UInt64(1000), _gib(1))))


def test_fits_counts_vm_slots() raises:
    var room = Resources.new(UInt64(12000), _gib(64))
    var vm_lease = Resources.new(UInt64(6000), _gib(17)).with_vms(UInt64(1))
    # A node with no VM slot.
    assert_false(room.fits(vm_lease))
    assert_true(room.with_vms(UInt64(1)).fits(vm_lease))
    var both_booked = room.with_vms(UInt64(2)).saturating_sub(
        vm_lease.saturating_add(vm_lease)
    )
    assert_equal(both_booked.vms, UInt64(0))
    assert_false(
        both_booked.fits(Resources.new(UInt64(0), UInt64(0)).with_vms(UInt64(1)))
    )
    # A bare-metal action.
    assert_true(room.fits(Resources.new(UInt64(1000), _gib(1))))


def test_vm_arithmetic_saturates() raises:
    var two = Resources.default().with_vms(UInt64(2))
    var one = Resources.default().with_vms(UInt64(1))
    assert_true(one.saturating_add(one) == two)
    assert_true(two.saturating_sub(one) == one)
    assert_true(one.saturating_sub(two) == Resources.default())
    assert_equal(
        Resources.default().with_vms(UInt64.MAX).saturating_add(one).vms,
        UInt64.MAX,
    )


def test_disk_axis_fits_and_saturates() raises:
    var node = Resources.new(UInt64(4000), _gib(8)).with_disk_bytes(UInt64(100))
    assert_true(node.fits(Resources.new(UInt64(1000), UInt64(1)).with_disk_bytes(UInt64(100))))
    assert_false(node.fits(Resources.new(UInt64(1000), UInt64(1)).with_disk_bytes(UInt64(101))))
    assert_false(
        Resources.new(UInt64(4000), _gib(8)).fits(
            Resources.new(UInt64(0), UInt64(0)).with_disk_bytes(UInt64(1))
        )
    )
    var two = Resources.default().with_disk_bytes(UInt64(2))
    var one = Resources.default().with_disk_bytes(UInt64(1))
    assert_true(one.saturating_add(one) == two)
    assert_true(two.saturating_sub(one) == one)
    assert_true(one.saturating_sub(two) == Resources.default())
    assert_equal(
        Resources.default().with_disk_bytes(UInt64.MAX).saturating_add(one).disk_bytes,
        UInt64.MAX,
    )
    assert_equal(Resources.new(UInt64(1), UInt64(2)).disk_bytes, UInt64(0))
    var r = Resources.new(UInt64(2000), _gib(4)).with_disk_bytes(UInt64(7))
    assert_true(
        r.without_memory()
        == Resources.new(UInt64(2000), UInt64(0)).with_disk_bytes(UInt64(7))
    )


def test_arithmetic_saturates() raises:
    var a = Resources.new(UInt64(1000), UInt64(10))
    var b = Resources.new(UInt64(3000), UInt64(5))
    assert_true(a.saturating_sub(b) == Resources.new(UInt64(0), UInt64(5)))
    assert_true(
        Resources.new(UInt64.MAX, UInt64(1)).saturating_add(a)
        == Resources.new(UInt64.MAX, UInt64(11))
    )
    var gpus = Resources.default().with_gpus(UInt64(2))
    var one = Resources.default().with_gpus(UInt64(1))
    assert_true(gpus.saturating_add(one) == Resources.default().with_gpus(UInt64(3)))
    assert_true(one.saturating_sub(gpus) == Resources.default())
    assert_true(gpus.saturating_sub(one) == one)
    assert_equal(
        Resources.default().with_gpus(UInt64.MAX).saturating_add(one).gpus,
        UInt64.MAX,
    )


def test_a_work_key_is_its_class_and_its_dedup_text() raises:
    var key = WorkKey.new("main", "abc/3")
    assert_equal(key.class_, "main")
    assert_equal(key.dedup, "abc/3")
    assert_true(key != WorkKey.new("abc/3", "main"))
    assert_true(key != WorkKey.new("main", "abc/4"))
    assert_true(key != WorkKey.new("other", "abc/3"))
    # Class first.
    assert_true(WorkKey.new("a", "z") < WorkKey.new("b", "a"))


def test_operations_and_workers_print_as_their_names() raises:
    assert_equal(String(OperationId(UInt64(0))), "op-0")
    assert_equal(String(OperationId(UInt64(4000))), "op-4000")
    var worker = WorkerId.new("node-07")
    assert_equal(worker.as_str(), "node-07")
    assert_equal(String(worker), "node-07")
    assert_true(worker != WorkerId.new("node-7"))


def test_a_lease_cap_is_kept_by_self_and_ignored_by_fits() raises:
    var capped = Resources.new(UInt64(4000), _gib(8)).with_lease_cap(UInt64(3))
    assert_true(Bool(capped.leases))
    assert_equal(capped.leases.value(), UInt64(3))
    assert_false(Bool(Resources.new(UInt64(4000), _gib(8)).leases))
    assert_true(capped.fits(Resources.new(UInt64(1000), _gib(1))))
    var used = Resources.new(UInt64(1000), _gib(1)).with_lease_cap(UInt64(9))
    assert_equal(capped.saturating_sub(used).leases.value(), UInt64(3))
    assert_equal(capped.saturating_add(used).leases.value(), UInt64(3))


def test_a_result_ref_keeps_its_identity_and_size_and_orders_identity_first() raises:
    var stored = _ref(7, 42)
    assert_equal(stored.size(), UInt64(42))
    var id = stored.id()
    assert_equal(len(id), 32)
    for i in range(32):
        assert_equal(id[i], UInt8(7))
    assert_true(stored != _ref(8, 42))
    assert_true(stored != _ref(7, 43))
    assert_true(_ref(1, 9) < _ref(2, 0))
    assert_true(_ref(1, 9) < _ref(1, 10))
    var done = Outcome.Completed(stored.copy())
    assert_true(done == Outcome.Completed(_ref(7, 42)))
    assert_true(done != Outcome.Failed(Failure.Timeout()))


# --- the rest of the vocabulary ----------------------------------------------


def test_every_lost_why_reads_as_its_cause() raises:
    assert_equal(
        String(LostWhy.DaemonRestarted),
        "the daemon restarted while the action ran",
    )
    assert_equal(
        String(LostWhy.Fenced),
        "the node lost contact with the server and fenced the run",
    )
    assert_true(LostWhy.DaemonRestarted != LostWhy.Fenced)
    assert_true(LostWhy.DaemonRestarted < LostWhy.Fenced)


def test_every_farm_fault_text_is_whole() raises:
    assert_equal(
        String(FarmFault.NodeMemoryPressure()),
        "the node killed the action for memory while it was under its own limit"
        " (node memory pressure)",
    )
    assert_equal(
        String(FarmFault.Lost(LostWhy.DaemonRestarted)),
        "the daemon restarted while the action ran",
    )
    assert_equal(
        String(FarmFault.Infra()),
        "the farm could not run the action (infra failure)",
    )


def test_farm_faults_compare_by_variant_and_cause() raises:
    assert_true(FarmFault.NodeMemoryPressure().is_node_memory_pressure())
    assert_false(FarmFault.NodeMemoryPressure().is_lost())
    assert_true(FarmFault.Lost(LostWhy.Fenced).is_lost())
    assert_true(FarmFault.Infra().is_infra())
    assert_false(FarmFault.Infra().is_lost())
    assert_true(FarmFault.Infra() == FarmFault.Infra())
    assert_true(FarmFault.NodeMemoryPressure() == FarmFault.NodeMemoryPressure())
    assert_true(FarmFault.Lost(LostWhy.Fenced) == FarmFault.Lost(LostWhy.Fenced))
    assert_true(FarmFault.Lost(LostWhy.Fenced) != FarmFault.Lost(LostWhy.DaemonRestarted))
    assert_true(FarmFault.Infra() != FarmFault.NodeMemoryPressure())
    assert_true(FarmFault.Lost(LostWhy.Fenced) != FarmFault.Infra())


def test_a_farm_run_compares_by_worker_and_fault() raises:
    var run = FarmRun(worker=WorkerId.new("a"), fault=FarmFault.Infra())
    assert_true(run == FarmRun(worker=WorkerId.new("a"), fault=FarmFault.Infra()))
    assert_true(run != FarmRun(worker=WorkerId.new("b"), fault=FarmFault.Infra()))
    assert_true(
        run != FarmRun(worker=WorkerId.new("a"), fault=FarmFault.NodeMemoryPressure())
    )


def test_fence_policies_are_two_ordered_kinds() raises:
    assert_true(FencePolicy.RunOn != FencePolicy.SelfFence)
    assert_true(FencePolicy.RunOn == FencePolicy.RunOn)
    assert_true(FencePolicy.RunOn < FencePolicy.SelfFence)
    assert_equal(String(FencePolicy.RunOn), "RunOn")
    assert_equal(String(FencePolicy.SelfFence), "SelfFence")


def test_every_failure_is_its_own_kind() raises:
    var all = List[Failure]()
    all.append(Failure.Timeout())
    all.append(Failure.Infra())
    all.append(Failure.Invalid())
    all.append(Failure.OutOfMemory())
    all.append(Failure.NodeMemoryPressure())
    all.append(Failure.MissingInput())
    all.append(Failure.Lost(LostWhy.DaemonRestarted))
    all.append(Failure.Lost(LostWhy.Fenced))
    for i in range(len(all)):
        for j in range(len(all)):
            if i == j:
                assert_true(all[i] == all[j])
            else:
                assert_true(all[i] != all[j])
    assert_true(all[0].is_timeout())
    assert_true(all[1].is_infra())
    assert_true(all[2].is_invalid())
    assert_true(all[3].is_out_of_memory())
    assert_true(all[4].is_node_memory_pressure())
    assert_true(all[5].is_missing_input())
    assert_true(all[6].is_lost())
    assert_true(all[7].is_lost())
    assert_false(all[0].is_lost())
    assert_false(all[6].is_timeout())


def test_a_failure_writes_its_variant_name() raises:
    assert_equal(String(Failure.Timeout()), "Timeout")
    assert_equal(String(Failure.Lost(LostWhy.Fenced)), "Lost(Fenced)")


def test_an_outcome_is_completed_or_failed() raises:
    var done = _done()
    assert_true(done.is_completed())
    assert_false(done.is_failed())
    var failed = Outcome.Failed(Failure.OutOfMemory())
    assert_true(failed.is_failed())
    assert_false(failed.is_completed())
    assert_true(failed == Outcome.Failed(Failure.OutOfMemory()))
    assert_true(failed != Outcome.Failed(Failure.Timeout()))
    assert_true(done != Outcome.Completed(_ref(7, 43)))
    assert_true(done != failed)
    assert_true(failed != done)


def test_a_memory_kill_compares_by_variant_and_cap() raises:
    var own = MemoryKill.OwnLimit(UInt64(8))
    assert_true(own.is_own_limit())
    assert_false(own.is_node_pressure())
    assert_true(MemoryKill.NodePressure().is_node_pressure())
    assert_true(own == MemoryKill.OwnLimit(UInt64(8)))
    assert_true(own != MemoryKill.OwnLimit(UInt64(9)))
    assert_true(MemoryKill.NodePressure() == MemoryKill.NodePressure())
    assert_true(own != MemoryKill.NodePressure())
    assert_true(MemoryKill.NodePressure() != own)


def test_a_memory_run_compares_by_every_field() raises:
    var run = MemoryRun(
        worker=WorkerId.new("w"), booked=UInt64(5), kill=MemoryKill.NodePressure()
    )
    assert_true(
        run
        == MemoryRun(
            worker=WorkerId.new("w"), booked=UInt64(5), kill=MemoryKill.NodePressure()
        )
    )
    assert_true(
        run
        != MemoryRun(
            worker=WorkerId.new("x"), booked=UInt64(5), kill=MemoryKill.NodePressure()
        )
    )
    assert_true(
        run
        != MemoryRun(
            worker=WorkerId.new("w"), booked=UInt64(6), kill=MemoryKill.NodePressure()
        )
    )
    assert_true(
        run
        != MemoryRun(
            worker=WorkerId.new("w"), booked=UInt64(5), kill=MemoryKill.OwnLimit(UInt64(5))
        )
    )


def test_ids_order_and_compare_by_number() raises:
    assert_true(OperationId(UInt64(1)) < OperationId(UInt64(2)))
    assert_true(OperationId(UInt64(2)) == OperationId(UInt64(2)))
    assert_true(OperationId(UInt64(2)) != OperationId(UInt64(3)))
    assert_equal(OperationId(UInt64(9)).value, UInt64(9))
    assert_true(WaiterId(UInt64(1)) < WaiterId(UInt64(2)))
    assert_true(WaiterId(UInt64(5)) == WaiterId(UInt64(5)))
    assert_true(WaiterId(UInt64(5)) != WaiterId(UInt64(6)))
    assert_equal(WaiterId(UInt64(7)).value, UInt64(7))
    assert_true(WorkerId.new("a") < WorkerId.new("b"))
    assert_true(WorkerId.new("a") == WorkerId.new("a"))


def test_a_lease_grant_compares_by_every_field() raises:
    var grant = _grant(1, 2, 3, "w")
    assert_true(grant == _grant(1, 2, 3, "w"))
    assert_true(grant != _grant(9, 2, 3, "w"))
    assert_true(grant != _grant(1, 9, 3, "w"))
    assert_true(grant != _grant(1, 2, 9, "w"))
    assert_true(grant != _grant(1, 2, 3, "x"))
    var dearer = _grant(1, 2, 3, "w")
    dearer.cost = _cost(9)
    assert_true(grant != dearer)


def test_a_result_record_compares_by_every_field() raises:
    var lease = LeaseId.new(UInt64(1), UInt64(2))
    var op = OperationId(UInt64(3))
    var rec = ResultRecord(lease=lease, operation=op, outcome=_done())
    assert_true(rec == ResultRecord(lease=lease, operation=op, outcome=_done()))
    assert_true(
        rec
        != ResultRecord(lease=LeaseId.new(UInt64(1), UInt64(3)), operation=op, outcome=_done())
    )
    assert_true(
        rec != ResultRecord(lease=lease, operation=OperationId(UInt64(4)), outcome=_done())
    )
    assert_true(
        rec
        != ResultRecord(lease=lease, operation=op, outcome=Outcome.Failed(Failure.Invalid()))
    )


def test_a_refusal_record_compares_by_operation_and_reason() raises:
    var rec = RefusalRecord(operation=OperationId(UInt64(1)), reason="no node")
    assert_true(rec == RefusalRecord(operation=OperationId(UInt64(1)), reason="no node"))
    assert_true(rec != RefusalRecord(operation=OperationId(UInt64(2)), reason="no node"))
    assert_true(rec != RefusalRecord(operation=OperationId(UInt64(1)), reason="busy"))


def test_a_control_record_is_a_lease_a_result_or_a_refusal() raises:
    var lease = ControlRecord.Lease(_grant(1, 2, 3, "w"))
    var result = ControlRecord.Result(
        ResultRecord(
            lease=LeaseId.new(UInt64(1), UInt64(2)),
            operation=OperationId(UInt64(3)),
            outcome=_done(),
        )
    )
    var refusal = ControlRecord.Refusal(
        RefusalRecord(operation=OperationId(UInt64(3)), reason="r")
    )
    assert_true(lease.is_lease())
    assert_false(lease.is_result())
    assert_false(lease.is_refusal())
    assert_true(result.is_result())
    assert_false(result.is_lease())
    assert_true(refusal.is_refusal())
    assert_false(refusal.is_result())
    assert_true(lease == ControlRecord.Lease(_grant(1, 2, 3, "w")))
    assert_true(lease != ControlRecord.Lease(_grant(1, 2, 3, "x")))
    assert_true(
        refusal
        == ControlRecord.Refusal(RefusalRecord(operation=OperationId(UInt64(3)), reason="r"))
    )
    assert_true(
        refusal
        != ControlRecord.Refusal(RefusalRecord(operation=OperationId(UInt64(3)), reason="s"))
    )
    assert_true(result == result.copy())
    assert_true(
        result
        != ControlRecord.Result(
            ResultRecord(
                lease=LeaseId.new(UInt64(1), UInt64(2)),
                operation=OperationId(UInt64(4)),
                outcome=_done(),
            )
        )
    )
    assert_true(lease != result)
    assert_true(result != refusal)
    assert_true(refusal != lease)


def _start() -> StartLease:
    return StartLease(
        worker=WorkerId.new("w"),
        lease=LeaseId.new(UInt64(1), UInt64(2)),
        operation=OperationId(UInt64(3)),
        key=WorkKey.new("main", "abc/3"),
        kind=LeaseKind.Action,
        resources=Resources.new(UInt64(1000), _gib(1)),
        fence=FencePolicy.RunOn,
        device=Optional[String](),
    )


def test_a_start_lease_compares_by_every_field() raises:
    var start = _start()
    assert_true(start == _start())
    var a = _start()
    a.worker = WorkerId.new("x")
    assert_true(start != a)
    var b = _start()
    b.lease = LeaseId.new(UInt64(1), UInt64(3))
    assert_true(start != b)
    var c = _start()
    c.operation = OperationId(UInt64(4))
    assert_true(start != c)
    var d = _start()
    d.key = WorkKey.new("main", "abc/4")
    assert_true(start != d)
    var e = _start()
    e.kind = LeaseKind.Vm
    assert_true(start != e)
    var f = _start()
    f.resources = Resources.new(UInt64(1000), _gib(2))
    assert_true(start != f)
    var g = _start()
    g.fence = FencePolicy.SelfFence
    assert_true(start != g)
    var h = _start()
    h.device = Optional[String]("UDID-1")
    assert_true(start != h)
    assert_true(h == h.copy())


def _answer() -> Answer:
    var waiters = List[WaiterId]()
    waiters.append(WaiterId(UInt64(1)))
    waiters.append(WaiterId(UInt64(2)))
    var memory = List[MemoryRun]()
    memory.append(
        MemoryRun(worker=WorkerId.new("m"), booked=UInt64(5), kill=MemoryKill.NodePressure())
    )
    var farm = List[FarmRun]()
    farm.append(FarmRun(worker=WorkerId.new("f"), fault=FarmFault.Infra()))
    return Answer(
        operation=OperationId(UInt64(3)),
        lease=LeaseId.new(UInt64(1), UInt64(2)),
        waiters=waiters^,
        outcome=_done(),
        memory_runs=memory^,
        farm_runs=farm^,
    )


def test_an_answer_compares_by_every_field() raises:
    var answer = _answer()
    assert_true(answer == _answer())
    var a = _answer()
    a.operation = OperationId(UInt64(4))
    assert_true(answer != a)
    var b = _answer()
    b.lease = LeaseId.new(UInt64(1), UInt64(3))
    assert_true(answer != b)
    var c = _answer()
    c.waiters.append(WaiterId(UInt64(3)))
    assert_true(answer != c)
    var c2 = _answer()
    c2.waiters[1] = WaiterId(UInt64(9))
    assert_true(answer != c2)
    var d = _answer()
    d.outcome = Outcome.Failed(Failure.Timeout())
    assert_true(answer != d)
    var e = _answer()
    e.memory_runs = List[MemoryRun]()
    assert_true(answer != e)
    var f = _answer()
    f.farm_runs = List[FarmRun]()
    assert_true(answer != f)


def test_a_waiting_operation_has_a_reason_until_a_worker_can_run_it() raises:
    var op = OperationId(UInt64(1))
    var waiting = Waiting(operation=op, reason=Optional[String]("no gpu"))
    assert_true(waiting == Waiting(operation=op, reason=Optional[String]("no gpu")))
    assert_true(waiting != Waiting(operation=op, reason=Optional[String]("no vm")))
    assert_true(waiting != Waiting(operation=op, reason=Optional[String]()))
    assert_true(Waiting(operation=op, reason=Optional[String]()) != waiting)
    assert_true(
        Waiting(operation=op, reason=Optional[String]())
        == Waiting(operation=op, reason=Optional[String]())
    )
    assert_true(
        waiting
        != Waiting(operation=OperationId(UInt64(2)), reason=Optional[String]("no gpu"))
    )


def test_a_refusal_compares_by_every_field() raises:
    var waiters = List[WaiterId]()
    waiters.append(WaiterId(UInt64(1)))
    var refusal = Refusal(operation=OperationId(UInt64(1)), waiters=waiters.copy(), reason="no node")
    assert_true(
        refusal
        == Refusal(operation=OperationId(UInt64(1)), waiters=waiters.copy(), reason="no node")
    )
    assert_true(
        refusal
        != Refusal(operation=OperationId(UInt64(2)), waiters=waiters.copy(), reason="no node")
    )
    assert_true(
        refusal
        != Refusal(operation=OperationId(UInt64(1)), waiters=List[WaiterId](), reason="no node")
    )
    assert_true(
        refusal
        != Refusal(operation=OperationId(UInt64(1)), waiters=waiters.copy(), reason="busy")
    )


def test_the_resources_default_is_all_zero_with_no_lease_cap() raises:
    var zero = Resources.default()
    assert_equal(zero.cpu_millis, UInt64(0))
    assert_equal(zero.memory_bytes, UInt64(0))
    assert_equal(zero.gpus, UInt64(0))
    assert_equal(zero.vms, UInt64(0))
    assert_equal(zero.disk_bytes, UInt64(0))
    assert_false(Bool(zero.leases))
    assert_true(zero != zero.with_lease_cap(UInt64(0)))
    assert_true(zero.with_lease_cap(UInt64(1)) != zero.with_lease_cap(UInt64(2)))
    assert_true(zero.with_lease_cap(UInt64(1)) == zero.with_lease_cap(UInt64(1)))
    assert_true(zero.with_lease_cap(UInt64(1)) != zero)
    assert_true(zero.with_gpus(UInt64(1)) != zero)
    assert_true(zero.with_vms(UInt64(1)) != zero)
    assert_true(zero.with_disk_bytes(UInt64(1)) != zero)
    assert_true(Resources.new(UInt64(1), UInt64(0)) != Resources.new(UInt64(0), UInt64(1)))


def test_resources_order_by_cpu_then_memory() raises:
    assert_true(
        Resources.new(UInt64(1), UInt64(9)) < Resources.new(UInt64(2), UInt64(0))
    )
    assert_true(
        Resources.new(UInt64(1), UInt64(1)) < Resources.new(UInt64(1), UInt64(2))
    )


def test_every_ordering_operator_reads_the_declared_order() raises:
    var a1 = OperationId(UInt64(1))
    var a2 = OperationId(UInt64(2))
    assert_true(a1 <= a2 and a1 <= a1 and a2 > a1 and a2 >= a1 and a1 >= a1)
    assert_false(a2 <= a1 or a1 > a2 or a1 >= a2 or a1 > a1)
    var w1 = WaiterId(UInt64(1))
    var w2 = WaiterId(UInt64(2))
    assert_true(w1 < w2 and w1 <= w2 and w2 > w1 and w2 >= w1 and w1 <= w1)
    assert_false(w2 < w1 or w2 <= w1 or w1 > w2 or w1 >= w2)
    var n1 = WorkerId.new("a")
    var n2 = WorkerId.new("b")
    assert_true(n1 < n2 and n1 <= n2 and n2 > n1 and n2 >= n1 and n1 <= n1)
    assert_false(n2 < n1 or n2 <= n1 or n1 > n2 or n1 >= n2)
    var k1 = WorkKey.new("a", "z")
    var k2 = WorkKey.new("a", "zz")
    assert_true(k1 < k2 and k1 <= k2 and k2 > k1 and k2 >= k1 and k1 <= k1 and k1 >= k1)
    assert_false(k2 < k1 or k2 <= k1 or k1 > k2 or k1 >= k2 or k1 > k1)
    var r1 = Resources.new(UInt64(1), UInt64(1))
    var r2 = Resources.new(UInt64(1), UInt64(2))
    assert_true(r1 < r2 and r1 <= r2 and r2 > r1 and r2 >= r1 and r1 <= r1 and r1 >= r1)
    assert_false(r2 < r1 or r2 <= r1 or r1 > r2 or r1 >= r2 or r1 < r1)
    var f1 = FencePolicy.RunOn
    var f2 = FencePolicy.SelfFence
    assert_true(f1 <= f2 and f2 > f1 and f2 >= f1 and f1 <= f1)
    assert_false(f2 <= f1 or f1 > f2 or f1 >= f2)
    var l1 = LostWhy.DaemonRestarted
    var l2 = LostWhy.Fenced
    assert_true(l1 <= l2 and l2 > l1 and l2 >= l1 and l1 <= l1)
    assert_false(l2 <= l1 or l1 > l2 or l1 >= l2)
    var s1 = _ref(1, 9)
    var s2 = _ref(1, 10)
    assert_true(s1 <= s2 and s2 > s1 and s2 >= s1 and s1 <= s1 and s1 >= s1)
    assert_false(s2 <= s1 or s1 > s2 or s1 >= s2 or s1 < s1)


def test_resources_order_axis_by_axis_with_none_before_some() raises:
    var zero = Resources.default()
    assert_true(zero < zero.with_gpus(UInt64(1)))
    assert_true(zero.with_gpus(UInt64(9)) < Resources.new(UInt64(0), UInt64(0)).with_vms(UInt64(1)).with_gpus(UInt64(9)))
    assert_true(zero.with_vms(UInt64(9)) < zero.with_vms(UInt64(9)).with_disk_bytes(UInt64(1)))
    assert_true(zero < zero.with_lease_cap(UInt64(0)))
    assert_true(zero.with_lease_cap(UInt64(1)) < zero.with_lease_cap(UInt64(2)))
    assert_false(zero.with_lease_cap(UInt64(0)) < zero)
    assert_false(zero.with_lease_cap(UInt64(2)) < zero.with_lease_cap(UInt64(1)))
    assert_true(zero.with_disk_bytes(UInt64(1)) > zero)
    assert_true(zero.with_gpus(UInt64(1)) > zero.with_gpus(UInt64(0)))


def test_a_result_ref_is_32_bytes_whatever_it_is_given() raises:
    var short = List[UInt8]()
    short.append(UInt8(5))
    var padded = ResultRef.new(short, UInt64(1))
    var id = padded.id()
    assert_equal(len(id), 32)
    assert_equal(id[0], UInt8(5))
    assert_equal(id[1], UInt8(0))
    assert_equal(id[31], UInt8(0))
    var long = List[UInt8]()
    for i in range(40):
        long.append(UInt8(i))
    var cut = ResultRef.new(long, UInt64(1))
    assert_equal(len(cut.id()), 32)
    assert_equal(cut.id()[31], UInt8(31))
    assert_true(_ref(1, 1) > _ref(0, 5))


def test_enums_write_as_rust_writes_them() raises:
    assert_equal(String(OperationId(UInt64(3))), "op-3")
    assert_equal(String(WaiterId(UInt64(3))), "WaiterId(3)")
    assert_equal(String(Failure.Infra()), "Infra")
    assert_equal(String(Failure.Invalid()), "Invalid")
    assert_equal(String(Failure.OutOfMemory()), "OutOfMemory")
    assert_equal(String(Failure.NodeMemoryPressure()), "NodeMemoryPressure")
    assert_equal(String(Failure.MissingInput()), "MissingInput")
    assert_equal(String(Failure.Lost(LostWhy.DaemonRestarted)), "Lost(DaemonRestarted)")
    assert_equal(String(MemoryKill.OwnLimit(UInt64(8))), "OwnLimit { cap: 8 }")
    assert_equal(String(MemoryKill.NodePressure()), "NodePressure")
    assert_equal(String(Outcome.Failed(Failure.Timeout())), "Failed(Timeout)")
    var id = List[UInt8]()
    id.append(UInt8(1))
    var text = String(Outcome.Completed(ResultRef.new(id, UInt64(2))))
    assert_true(text.startswith("Completed { action_result: ResultRef { id: [1, 0, 0, "))
    assert_true(text.endswith("0], size: 2 } }"))
    assert_equal(
        String(FarmFault.NodeMemoryPressure()),
        "the node killed the action for memory while it was under its own limit"
        " (node memory pressure)",
    )
    assert_equal(String(FarmFault.Lost(LostWhy.Fenced)), String(LostWhy.Fenced))
    var grant = ControlRecord.Lease(_grant(1, 2, 3, "w"))
    assert_equal(String(grant), "Lease")
    assert_equal(
        String(
            ControlRecord.Result(
                ResultRecord(
                    lease=LeaseId.new(UInt64(1), UInt64(2)),
                    operation=OperationId(UInt64(3)),
                    outcome=_done(),
                )
            )
        ),
        "Result",
    )
    assert_equal(
        String(
            ControlRecord.Refusal(RefusalRecord(operation=OperationId(UInt64(3)), reason="r"))
        ),
        "Refusal",
    )


def test_lease_costs_default_to_zero_and_compare_by_every_field() raises:
    var zero = LeaseCost.default()
    assert_equal(zero.cpu_millis, UInt64(0))
    assert_equal(zero.memory_bytes, UInt64(0))
    assert_equal(zero.limit_bytes, UInt64(0))
    assert_false(zero.cold)
    assert_false(zero.retry)
    assert_equal(zero.key_hash, UInt64(0))
    var c = _cost(1)
    assert_true(c == _cost(1))
    var a = _cost(1)
    a.memory_bytes = UInt64(9)
    assert_true(c != a)
    var b = _cost(1)
    b.limit_bytes = UInt64(9)
    assert_true(c != b)
    var d = _cost(1)
    d.cold = True
    assert_true(c != d)
    var e = _cost(1)
    e.retry = True
    assert_true(c != e)
    var f = _cost(1)
    f.key_hash = UInt64(9)
    assert_true(c != f)


def test_run_lists_compare_element_by_element() raises:
    var a = _answer()
    var memory = List[MemoryRun]()
    memory.append(
        MemoryRun(worker=WorkerId.new("m"), booked=UInt64(6), kill=MemoryKill.NodePressure())
    )
    var m = _answer()
    m.memory_runs = memory^
    assert_true(a != m)
    var farm = List[FarmRun]()
    farm.append(FarmRun(worker=WorkerId.new("f"), fault=FarmFault.NodeMemoryPressure()))
    var f = _answer()
    f.farm_runs = farm^
    assert_true(a != f)
    var waiters = List[WaiterId]()
    waiters.append(WaiterId(UInt64(1)))
    waiters.append(WaiterId(UInt64(2)))
    assert_true(Refusal(operation=OperationId(UInt64(1)), waiters=waiters.copy(), reason="x") == Refusal(operation=OperationId(UInt64(1)), waiters=waiters.copy(), reason="x"))


# --- ResultRef ids of any length, the text of refs and waiters, the ordering
# operators of workers and work keys, and the order and hash of failures ------


def _bytes(first: Int, count: Int) -> List[UInt8]:
    """`count` bytes counting up from `first`."""
    var out = List[UInt8]()
    for i in range(count):
        out.append(UInt8(first + i))
    return out^


def _ref_text(id: List[UInt8], size: UInt64) -> String:
    """The text Rust's `{:?}` writes for a `ResultRef` of 32 bytes `id`."""
    var out = String("ResultRef { id: [")
    for i in range(len(id)):
        if i > 0:
            out += ", "
        out += String(id[i])
    return out + "], size: " + String(size) + " }"


def test_a_short_id_is_padded_to_32_bytes_with_zero_bytes() raises:
    var padded = ResultRef.new(_bytes(1, 3), UInt64(5))
    var want = _bytes(1, 3)
    for _ in range(29):
        want.append(UInt8(0))
    assert_true(padded.id() == want)
    assert_true(padded == ResultRef.new(want, UInt64(5)))
    assert_true(ResultRef.new(List[UInt8](), UInt64(5)) == _ref(0, 5))
    var one_short = _bytes(1, 31)
    var one_short_padded = _bytes(1, 31)
    one_short_padded.append(UInt8(0))
    assert_true(ResultRef.new(one_short, UInt64(5)).id() == one_short_padded)
    assert_true(padded > _ref(0, 5) and padded < _ref(2, 5))
    assert_equal(String(padded), _ref_text(want, UInt64(5)))


def test_a_long_id_keeps_its_first_32_bytes() raises:
    var cut = ResultRef.new(_bytes(0, 40), UInt64(9))
    assert_true(cut.id() == _bytes(0, 32))
    assert_true(cut == ResultRef.new(_bytes(0, 32), UInt64(9)))
    assert_true(ResultRef.new(_bytes(0, 33), UInt64(9)) == cut)
    assert_true(ResultRef.new(_bytes(0, 32), UInt64(9)).id() == _bytes(0, 32))
    assert_equal(String(cut), _ref_text(_bytes(0, 32), UInt64(9)))


def test_result_refs_and_waiters_write_as_rust_debug() raises:
    assert_equal(String(_ref(255, 0)), _ref_text(_id(255), UInt64(0)))
    var largest = ResultRef.new(_id(7), UInt64.MAX)
    assert_equal(String(largest), _ref_text(_id(7), UInt64.MAX))
    assert_true(String(largest).endswith("], size: 18446744073709551615 }"))
    assert_equal(String(WaiterId(UInt64(0))), "WaiterId(0)")
    assert_equal(String(WaiterId(UInt64.MAX)), "WaiterId(18446744073709551615)")


def test_worker_ids_order_byte_by_byte_with_every_operator() raises:
    # "node-07" orders before "node-7" ('0' < '7'), and a prefix before what
    # extends it.
    var low = WorkerId.new("node-07")
    var high = WorkerId.new("node-7")
    var same = WorkerId.new("node-07")
    assert_true(low <= high and low <= same and not high <= low)
    assert_true(high > low and not low > same and not low > high)
    assert_true(high >= low and low >= same and not low >= high)
    var prefix = WorkerId.new("node")
    assert_true(prefix <= low and low > prefix and low >= prefix)
    assert_false(prefix > low or prefix >= low)


def test_work_keys_order_class_first_with_every_operator() raises:
    # The class decides even where the dedup texts order the other way.
    var low = WorkKey.new("a", "z")
    var high = WorkKey.new("b", "a")
    var same = WorkKey.new("a", "z")
    assert_true(low <= high and low <= same and not high <= low)
    assert_true(high > low and not low > same and not low > high)
    assert_true(high >= low and low >= same and not low >= high)
    # Within a class, the dedup text decides.
    var longer = WorkKey.new("a", "zz")
    assert_true(low <= longer and longer > low and longer >= low)
    assert_false(longer <= low or low > longer or low >= longer)


def _failures_in_rust_order() -> List[Failure]:
    """Every failure, in the order Rust's derived `Ord` puts them: variant
    declaration order, then `Lost`'s cause in its declaration order."""
    var all = List[Failure]()
    all.append(Failure.Timeout())
    all.append(Failure.Infra())
    all.append(Failure.Invalid())
    all.append(Failure.OutOfMemory())
    all.append(Failure.NodeMemoryPressure())
    all.append(Failure.MissingInput())
    all.append(Failure.Lost(LostWhy.DaemonRestarted))
    all.append(Failure.Lost(LostWhy.Fenced))
    return all^


def test_failures_order_as_rust_orders_them() raises:
    var all = _failures_in_rust_order()
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)


def test_equal_failures_hash_alike_and_a_set_keeps_each_once() raises:
    var once = _failures_in_rust_order()
    var again = _failures_in_rust_order()
    var seen = Set[Failure]()
    for i in range(len(once)):
        assert_equal(hash(once[i]), hash(again[i]))
        seen.add(once[i])
        seen.add(again[i])
    assert_equal(len(seen), len(once))
    for i in range(len(once)):
        assert_true(once[i] in seen)
    # A variant other than `Lost` ignores its cause, in equality and in hash.
    var timeout_with_cause = Failure(tag=UInt8(0), value=LostWhy.Fenced)
    assert_true(timeout_with_cause == Failure.Timeout())
    assert_equal(hash(timeout_with_cause), hash(Failure.Timeout()))
    assert_true(timeout_with_cause in seen)


def main() raises:
    test_each_farm_fault_reads_differently()
    test_fits_needs_every_axis()
    test_without_memory_zeroes_only_memory()
    test_fits_counts_whole_gpus()
    test_fits_counts_vm_slots()
    test_vm_arithmetic_saturates()
    test_disk_axis_fits_and_saturates()
    test_arithmetic_saturates()
    test_a_work_key_is_its_class_and_its_dedup_text()
    test_operations_and_workers_print_as_their_names()
    test_a_lease_cap_is_kept_by_self_and_ignored_by_fits()
    test_a_result_ref_keeps_its_identity_and_size_and_orders_identity_first()
    test_every_lost_why_reads_as_its_cause()
    test_every_farm_fault_text_is_whole()
    test_farm_faults_compare_by_variant_and_cause()
    test_a_farm_run_compares_by_worker_and_fault()
    test_fence_policies_are_two_ordered_kinds()
    test_every_failure_is_its_own_kind()
    test_a_failure_writes_its_variant_name()
    test_an_outcome_is_completed_or_failed()
    test_a_memory_kill_compares_by_variant_and_cap()
    test_a_memory_run_compares_by_every_field()
    test_ids_order_and_compare_by_number()
    test_a_lease_grant_compares_by_every_field()
    test_a_result_record_compares_by_every_field()
    test_a_refusal_record_compares_by_operation_and_reason()
    test_a_control_record_is_a_lease_a_result_or_a_refusal()
    test_a_start_lease_compares_by_every_field()
    test_an_answer_compares_by_every_field()
    test_a_waiting_operation_has_a_reason_until_a_worker_can_run_it()
    test_a_refusal_compares_by_every_field()
    test_the_resources_default_is_all_zero_with_no_lease_cap()
    test_resources_order_by_cpu_then_memory()
    test_every_ordering_operator_reads_the_declared_order()
    test_resources_order_axis_by_axis_with_none_before_some()
    test_a_result_ref_is_32_bytes_whatever_it_is_given()
    test_enums_write_as_rust_writes_them()
    test_lease_costs_default_to_zero_and_compare_by_every_field()
    test_run_lists_compare_element_by_element()
    test_a_short_id_is_padded_to_32_bytes_with_zero_bytes()
    test_a_long_id_keeps_its_first_32_bytes()
    test_result_refs_and_waiters_write_as_rust_debug()
    test_worker_ids_order_byte_by_byte_with_every_operator()
    test_work_keys_order_class_first_with_every_operator()
    test_failures_order_as_rust_orders_them()
    test_equal_failures_hash_alike_and_a_set_keeps_each_once()
