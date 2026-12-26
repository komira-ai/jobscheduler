# =============================================================================
# test_record.mojo: the job, allocation, mark and dispatch records
# (crates/js-jobs/src/record_tests.rs), and the files, bookings and specs they
# hold.
#
# The seven tests of record_tests.rs keep their names. Differences from the
# Rust code: the spec of the VM test is built here (`_spec`) from the fields
# `full_spec` of the suite sets (a layer, a mount and a host port), because
# the suite's helper is not a dependency of this package's tests;
# `the_legal_moves_are_exactly_the_designs` lists twelve of the thirteen job
# states (as Rust's table does), and test_states.mojo walks all thirteen. The
# last tests are new: they cover `same_job_as` field by field (Rust names every
# field in a destructuring, which Mojo has not), the order of `DeclaredPort`,
# the hold of a dispatch message and the constructors of the mark and the
# message.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import (
    HistoryKey,
    HostId,
    ImageDigestRef,
    JobId,
    Labels,
    Prediction,
    Resources,
    RetryPolicy,
    SigningKey,
    VmImage,
)
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import Carried
from js_jobs.callback import CallbackKey, JobCallback
from js_jobs.files import FileDigest, JobFiles
from js_jobs.ids import AllocationId
from js_jobs.record import (
    Booked,
    Capacity,
    Constraints,
    DeclaredPort,
    HostBooking,
    JobSpec,
    Needs,
    VmJob,
)
from js_jobs.record_rows import AllocationRecord, DispatchMessage, MarkRecord
from js_jobs.states import (
    AllocationStep,
    DispatchKind,
    EndReason,
    Exclusion,
    Isolation,
    JobState,
    NetworkPolicy,
    SizedFrom,
    StartFailure,
    may_move,
)


def _all_states() -> List[JobState]:
    return [
        JobState.Queued,
        JobState.Placed,
        JobState.Starting,
        JobState.Running,
        JobState.Succeeded,
        JobState.Failed,
        JobState.Cancelled,
        JobState.Lost,
        JobState.failed_to_start(StartFailure.NoCapacity),
        JobState.failed_to_start(StartFailure.StartTimeout),
        JobState.failed_to_start(StartFailure.ExclusiveNotReady),
        JobState.failed_to_start(StartFailure.AgentRefused),
    ]


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _hex(c: String) -> String:
    return c * 64


def _spec() raises -> JobSpec:
    """A spec with every optional field named but the VM, a layer, a mount and
    a host port."""
    var env = OrderedMap[String, String]()
    _ = env.insert(String("A"), String("1"))
    var files = OrderedMap[String, List[UInt8]]()
    _ = files.insert(String("a"), _text("abc"))
    var layers: List[Layer] = [Layer.from_host_path(String("/layer"))]
    var mounts: List[JobMount] = [
        JobMount(
            source=MountSource.from_host_path(String("/src")),
            target=String("/mnt"),
            mode=MountMode.ReadOnly,
            sub_path=Optional[String](),
            no_exec=False,
            propagation=Propagation.Private,
        )
    ]
    var host_ports: List[HostPort] = [
        HostPort(
            host_port=8080,
            container_port=Optional[UInt16](),
            protocol=PortProtocol.Tcp,
        )
    ]
    var command: List[String] = [String("run")]
    var args: List[String] = [String("-x")]
    var ports: List[DeclaredPort] = [DeclaredPort(host=80, container=8000)]
    return JobSpec(
        image=Optional[ImageDigestRef](
            ImageDigestRef.parse("img:1@sha256:" + _hex("a"))
        ),
        command=command^,
        args=args^,
        env=env^,
        needs=Needs.shape(Resources.new(1000, 1 << 30, 0, Optional[String]())),
        constraints=Constraints.default(),
        wall_limit_secs=60,
        network=NetworkPolicy.Nothing,
        ports=ports^,
        files=JobFiles.of_contents(files^),
        labels=Labels.default(),
        layers=layers^,
        mounts=mounts^,
        host_ports=host_ports^,
        history_key=Optional[HistoryKey](HistoryKey.parse("history")),
        retry=Optional[RetryPolicy](
            RetryPolicy(
                max_attempts=3,
                initial_backoff_ns=Optional[UInt64](),
                max_backoff_ns=Optional[UInt64](),
            )
        ),
        callback=Optional[JobCallback](
            JobCallback(
                url=String("https://hooks.example/x"),
                key=CallbackKey.Key(SigningKey.new(_text("0123456789abcdef0123456789abcdef"))),
                deadline_seconds=Optional[UInt32](60),
            )
        ),
        vm=Optional[VmJob](),
    )


def _shape(open_files: UInt64) -> Booked:
    return Booked.shape(1, 1, 0, 0, open_files)


def test_the_legal_moves_are_exactly_the_designs() raises:
    """Over every pair of the twelve states, a move is allowed exactly when the
    design lists it: placed to starting, starting to running, running to an
    end, queued to no capacity, a placed or starting job to a start timeout or
    refusal, a placed job to exclusive-not-ready, and a live job to cancelled
    or lost. Catches any move the design does not name (out of an ended state,
    back to queued or placed, a start failure from the wrong state) and any move
    it names that is refused."""
    var from_: List[JobState] = [
        JobState.Placed,
        JobState.Starting,
        JobState.Running,
        JobState.Running,
        JobState.Queued,
        JobState.Placed,
        JobState.Starting,
        JobState.Placed,
        JobState.Starting,
        JobState.Placed,
    ]
    var to: List[JobState] = [
        JobState.Starting,
        JobState.Running,
        JobState.Succeeded,
        JobState.Failed,
        JobState.failed_to_start(StartFailure.NoCapacity),
        JobState.failed_to_start(StartFailure.StartTimeout),
        JobState.failed_to_start(StartFailure.StartTimeout),
        JobState.failed_to_start(StartFailure.AgentRefused),
        JobState.failed_to_start(StartFailure.AgentRefused),
        JobState.failed_to_start(StartFailure.ExclusiveNotReady),
    ]
    var live: List[JobState] = [
        JobState.Queued,
        JobState.Placed,
        JobState.Starting,
        JobState.Running,
    ]
    for i in range(len(live)):
        from_.append(live[i])
        to.append(JobState.Cancelled)
        from_.append(live[i])
        to.append(JobState.Lost)
    var all = _all_states()
    for i in range(len(all)):
        for j in range(len(all)):
            var listed = False
            for k in range(len(from_)):
                if from_[k] == all[i] and to[k] == all[j]:
                    listed = True
            assert_true(
                may_move(all[i], all[j]) == listed,
                String(all[i]) + " -> " + String(all[j]),
            )


def test_files_are_digested_once() raises:
    """Files digest to the SHA-256 of their contents (the FIPS 180-2 vector for
    "abc"), digesting again leaves the digests as they are, the contents are
    readable only before, and the names stay. Catches files digested twice (a
    digest replaced by the digest of its own bytes) and a digest that is not
    the SHA-256 of the contents: digesting is done once and stays done."""
    var map = OrderedMap[String, List[UInt8]]()
    _ = map.insert(String("a"), _text("abc"))
    var contents = JobFiles.of_contents(map^)
    var digested = contents.digested()
    # SHA-256 of "abc", from FIPS 180-2, appendix B.1.
    var abc: List[UInt8] = [
        0xBA, 0x78, 0x16, 0xBF, 0x8F, 0x01, 0xCF, 0xEA, 0x41, 0x41, 0x40,
        0xDE, 0x5D, 0xAE, 0x22, 0x23, 0xB0, 0x03, 0x61, 0xA3, 0x96, 0x17,
        0x7A, 0x9C, 0xB4, 0x10, 0xFF, 0x61, 0xF2, 0x00, 0x15, 0xAD,
    ]
    var want = OrderedMap[String, FileDigest]()
    _ = want.insert(String("a"), FileDigest.from_bytes(abc))
    assert_true(digested == JobFiles.of_digests(want^))
    assert_true(digested.digested() == digested)
    assert_equal(len(contents.contents().value()), 1)
    assert_false(Bool(digested.contents()))
    var names = digested.names()
    assert_equal(len(names), 1)
    assert_equal(names[0], "a")
    assert_true(contents != digested)
    assert_true(contents.same_as(digested))
    assert_true(digested.same_as(contents))


def test_only_the_end_states_are_ended() raises:
    """Exactly the last eight of the twelve states (succeeded, failed,
    cancelled, lost and the four start failures) are ended. Catches an ended
    state read as live (it could then move again) or a live one read as ended
    (its allocation would be released while it runs)."""
    var all = _all_states()
    for i in range(len(all)):
        assert_true(all[i].is_ended() == (i >= 4), String(all[i]))


def _one(dimension: Int, count: UInt64) -> Booked:
    var counts = [UInt64(1), UInt64(1), UInt64(1), UInt64(1)]
    counts[dimension] = count
    return Booked.shape(counts[0], counts[1], counts[2], counts[3], 0)


def test_a_booking_sums_each_dimension_and_refuses_to_overflow() raises:
    """Two shares and a whole host sum to the counts of the shares, the whole-host
    flag and three allocations; in each dimension alone the largest sum is
    answered and one more is refused; a count of allocations at its largest
    refuses another. Catches a sum that drops a dimension, counts a whole host
    as a share, or wraps on overflow instead of saying so."""
    var shape = Booked.shape(1, 2, 3, 4, 0)
    var first = HostBooking.default().plus(shape)
    assert_true(Bool(first))
    var second = first.value().plus(shape)
    assert_true(Bool(second))
    var sum = second.value().plus(Booked.whole_host())
    assert_true(Bool(sum))
    assert_true(
        sum.value()
        == HostBooking(
            cpu_millis=2,
            memory_bytes=4,
            disk_bytes=6,
            accelerators=8,
            open_files=0,
            whole_host=True,
            allocations=3,
        )
    )
    # Each dimension on its own: the largest sum is answered, one more is
    # refused, with every other dimension small.
    for dimension in range(4):
        var start = HostBooking.default().plus(_one(dimension, UInt64.MAX - 1))
        assert_true(Bool(start))
        var largest = start.value().plus(_one(dimension, 1))
        assert_true(Bool(largest))
        var counts = [
            largest.value().cpu_millis,
            largest.value().memory_bytes,
            largest.value().disk_bytes,
            largest.value().accelerators,
        ]
        for axis in range(4):
            var want = UInt64(2)
            if axis == dimension:
                want = UInt64.MAX
            assert_equal(counts[axis], want)
        assert_false(Bool(largest.value().plus(_one(dimension, 1))))
    var counted_out = HostBooking.default()
    counted_out.allocations = UInt64.MAX
    assert_false(Bool(counted_out.plus(Booked.whole_host())))


def held(cpu: UInt64, memory: UInt64, disk: UInt64, accel: UInt64, whole: Bool) -> HostBooking:
    """A booking of one live allocation with the given sums."""
    return HostBooking(
        cpu_millis=cpu,
        memory_bytes=memory,
        disk_bytes=disk,
        accelerators=accel,
        open_files=0,
        whole_host=whole,
        allocations=1,
    )


def test_a_capacity_has_room_for_a_booking_only_when_every_axis_fits() raises:
    """A host with nothing booked has room for all of its capacity and for a
    whole host; with a share live, room for exactly the rest, none for a share
    one over on any axis, none for a whole host; none for a share beside a
    whole-host booking; and none for a sum that overflows. Catches an axis left
    out of the check, a whole host booked beside a share, and a wrapped sum read
    as small."""
    var capacity = Capacity(
        cpu_millis=4000,
        memory_bytes=8,
        disk_bytes=8,
        accelerators=2,
        open_files=Optional[UInt64](),
    )
    var empty = HostBooking.default()
    assert_true(
        capacity.has_room(empty, Booked.shape(4000, 8, 8, 2, 0)),
        "all of it fits an empty host",
    )
    assert_true(capacity.has_room(empty, Booked.whole_host()))

    var some = held(2000, 4, 4, 1, False)
    assert_true(
        capacity.has_room(some, Booked.shape(2000, 4, 4, 1, 0)), "the rest fits"
    )
    assert_false(capacity.has_room(some, Booked.shape(2001, 4, 4, 1, 0)), "cpu is over")
    assert_false(capacity.has_room(some, Booked.shape(2000, 5, 4, 1, 0)), "memory is over")
    assert_false(capacity.has_room(some, Booked.shape(2000, 4, 5, 1, 0)), "disk is over")
    assert_false(
        capacity.has_room(some, Booked.shape(2000, 4, 4, 2, 0)),
        "accelerators are over",
    )
    assert_false(
        capacity.has_room(some, Booked.whole_host()), "a whole host beside a share"
    )
    assert_false(
        capacity.has_room(held(0, 0, 0, 0, True), Booked.shape(1, 0, 0, 0, 0)),
        "a share beside a whole host",
    )
    assert_false(
        capacity.has_room(
            held(UInt64.MAX, 0, 0, 0, False), Booked.shape(1, 0, 0, 0, 0)
        ),
        "a sum that overflows is no room",
    )


def test_a_vm_job_s_mounts_need_vm_mounts_and_every_other_root_field_a_layered_root() raises:
    """Over every mix of layers, mounts and host ports, each with and without a
    VM: layers, host ports or a container job's mounts need `layered-rootfs`,
    and a VM job's mounts alone need `vm-mounts`, so a VM job with mounts and a
    host port needs both and a VM job with none needs neither. Catches a VM
    job's mounts sent only to a host with a container runtime's layered root,
    and the key asked of a VM job that names no mount."""
    var image = VmImage.of(String("guest"), _hex("c"))
    for vm_flag in range(2):
        var vm = vm_flag == 1
        for named in range(8):
            var layers = (named & 1) != 0
            var mounts = (named & 2) != 0
            var ports = (named & 4) != 0
            var spec = _spec()
            if not layers:
                spec.layers.clear()
            if not mounts:
                spec.mounts.clear()
            if not ports:
                spec.host_ports.clear()
            if vm:
                spec.vm = Optional[VmJob](
                    VmJob(image=image.copy(), outputs=List[String]())
                )
            var kase = String(
                "vm ", vm, " layers ", layers, " mounts ", mounts, " ports ", ports
            )
            var layered = layers or ports or (mounts and not vm)
            assert_true(spec.uses_layered_rootfs() == layered, kase)
            assert_true(spec.uses_vm_mounts() == (mounts and vm), kase)


def test_open_files_are_held_to_a_budget_only_on_a_host_that_has_one() raises:
    """On a host with an open-file budget a share whose charge fits what is left
    has room and one a file over has none, whatever the other axes; a host with
    no budget has room whatever the charge; and a sum adds the charges and
    refuses one that overflows. Catches a budget left out of the check, a host
    without a table read as a table of zero, and a wrapped sum of charges read
    as small."""
    var budgeted = Capacity(
        cpu_millis=UInt64.MAX,
        memory_bytes=UInt64.MAX,
        disk_bytes=UInt64.MAX,
        accelerators=UInt64.MAX,
        open_files=Optional[UInt64](245_760),
    )
    var held_sum = HostBooking.default().plus(_shape(245_760 - 16_384))
    assert_true(Bool(held_sum))
    var held = held_sum.value()
    assert_equal(held.open_files, UInt64(245_760 - 16_384))
    assert_true(budgeted.has_room(held, _shape(16_384)))
    assert_false(budgeted.has_room(held, _shape(16_385)))
    assert_false(budgeted.has_room(held, _shape(UInt64.MAX)))
    var untabled = budgeted.copy()
    untabled.open_files = Optional[UInt64]()
    assert_true(untabled.has_room(held, _shape(UInt64.MAX)))
    assert_false(Bool(held.plus(_shape(UInt64.MAX))))


def test_a_spec_is_the_same_job_only_when_every_field_is_equal() raises:
    """A spec is the same job as a copy of itself, and not as a copy with any
    one of its fields changed; the files are compared by digest when either
    side holds digests, and the callback by the digest of its key. Catches a
    field left out of `same_job_as` (the job would then be taken for the one
    stored), a callback compared by key form, and files compared by variant."""
    var base = _spec()
    assert_true(base.same_job_as(base))
    assert_true(base == base)

    var changed = base.copy()
    changed.image = Optional[ImageDigestRef]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.command = [String("other")]
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.args = List[String]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    _ = changed.env.insert(String("B"), String("2"))
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.needs = Needs.whole_host()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.constraints.isolation = Isolation.Host
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.constraints.os = Optional[String](String("linux"))
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.wall_limit_secs = 61
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.network = NetworkPolicy.Open
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.ports = List[DeclaredPort]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.layers = List[Layer]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.mounts = List[JobMount]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.host_ports = List[HostPort]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.history_key = Optional[HistoryKey]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.retry = Optional[RetryPolicy]()
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.vm = Optional[VmJob](
        VmJob(image=VmImage.of(String("guest"), _hex("c")), outputs=List[String]())
    )
    assert_false(base.same_job_as(changed))
    assert_false(base.uses_vm_mounts())
    assert_true(changed.uses_vm_mounts())
    changed = base.copy()
    var other_files = OrderedMap[String, List[UInt8]]()
    _ = other_files.insert(String("a"), _text("abd"))
    changed.files = JobFiles.of_contents(other_files^)
    assert_false(base.same_job_as(changed))
    changed = base.copy()
    changed.callback = Optional[JobCallback]()
    assert_false(base.same_job_as(changed))
    assert_false(changed.same_job_as(base))
    assert_true(changed.same_job_as(changed))

    # An ended job's spec holds digests: it is the same job as the submitted
    # contents, and not as other contents, and `==` tells the forms apart.
    var ended = base.digested()
    assert_true(ended.files.is_digests())
    assert_true(ended.same_job_as(base))
    assert_true(base.same_job_as(ended))
    assert_true(ended != base)
    changed = ended.copy()
    var wrong = OrderedMap[String, List[UInt8]]()
    _ = wrong.insert(String("a"), _text("abd"))
    changed.files = JobFiles.of_contents(wrong^)
    assert_false(ended.same_job_as(changed))
    # The callback of a job read back holds the digest of its key.
    var read_back = base.copy()
    var cb = base.callback.value().digested()
    read_back.callback = Optional[JobCallback](cb^)
    assert_true(read_back.same_job_as(base))
    assert_true(base.same_job_as(read_back))
    assert_true(read_back != base)


def test_declared_ports_order_by_host_then_container() raises:
    """Ports order by the host port first and the container port second, and
    are equal only when both match. Catches an order by the container port
    first, which would sort the ports of a row differently from Rust."""
    assert_true(DeclaredPort(host=1, container=9) < DeclaredPort(host=2, container=1))
    assert_true(DeclaredPort(host=2, container=1) < DeclaredPort(host=2, container=2))
    assert_false(DeclaredPort(host=2, container=2) < DeclaredPort(host=2, container=2))
    assert_true(DeclaredPort(host=2, container=2) == DeclaredPort(host=2, container=2))
    assert_true(DeclaredPort(host=2, container=2) != DeclaredPort(host=2, container=3))


def _allocation() raises -> AllocationRecord:
    return AllocationRecord(
        job=JobId.parse("job-1"),
        allocation_id=AllocationId.from_bits(List[UInt8](length=16, fill=7)),
        host=HostId.new("host-1"),
        booked=Booked.whole_host(),
        host_ports=List[UInt16](),
        step=AllocationStep.Booked,
        created_at=StoreTime(5),
        freed_at=Optional[StoreTime](),
        end_reason=Optional[EndReason](),
        prepare_deadline=Optional[StoreTime](),
        wall_limit_secs=Optional[UInt64](),
        sized_from=Optional[SizedFrom](),
        prediction=Optional[Prediction](),
        carried=Carried(),
    )


def test_a_dispatch_message_is_due_once_its_hold_has_ended() raises:
    """A message copies the job, allocation and host of its allocation, starts
    with no start body and no hold, and is due then; with a hold it is not due
    before the hold's end or at it, and is due after. Catches a hold that ends
    one tick late (read as at-or-before) and a message that forgets its
    allocation's identity."""
    var allocation = _allocation()
    var message = DispatchMessage.new(DispatchKind.Start, allocation, StoreTime(9))
    assert_true(message.job == allocation.job)
    assert_true(message.allocation_id == allocation.allocation_id)
    assert_true(message.host == allocation.host)
    assert_true(message.queued_at == StoreTime(9))
    assert_false(Bool(message.start))
    assert_false(Bool(message.claimed_by))
    assert_true(message.is_due(StoreTime(0)))
    message.claim_until = Optional[StoreTime](StoreTime(100))
    assert_false(message.is_due(StoreTime(99)))
    assert_false(message.is_due(StoreTime(100)))
    assert_true(message.is_due(StoreTime(101)))
    var stop = DispatchMessage.new(DispatchKind.Stop, allocation, StoreTime(9))
    assert_true(stop != DispatchMessage.new(DispatchKind.Start, allocation, StoreTime(9)))
    assert_true(stop == DispatchMessage.new(DispatchKind.Stop, allocation, StoreTime(9)))


def test_a_new_mark_has_nothing_set_but_its_job_host_and_times() raises:
    """A new mark holds the job, host, made and deadline it was given and
    nothing else, and a mark with an exclusion is not equal to it. Catches a
    mark that starts with a hello wait, a tail or an exclusion it was not
    given."""
    var mark = MarkRecord.new(
        JobId.parse("job-1"), HostId.new("host-1"), StoreTime(1), StoreTime(2)
    )
    assert_true(mark.made == StoreTime(1))
    assert_true(mark.deadline == StoreTime(2))
    assert_false(Bool(mark.tail_end))
    assert_false(Bool(mark.hello_by))
    assert_equal(len(mark.exclusions), 0)
    assert_true(mark.carried.is_empty())
    var other = mark.copy()
    _ = other.exclusions.insert(HostId.new("host-2"), Exclusion.for_life())
    assert_true(other != mark)
    assert_true(mark == mark.copy())


def main() raises:
    test_the_legal_moves_are_exactly_the_designs()
    test_files_are_digested_once()
    test_only_the_end_states_are_ended()
    test_a_booking_sums_each_dimension_and_refuses_to_overflow()
    test_a_capacity_has_room_for_a_booking_only_when_every_axis_fits()
    test_a_vm_job_s_mounts_need_vm_mounts_and_every_other_root_field_a_layered_root()
    test_open_files_are_held_to_a_budget_only_on_a_host_that_has_one()
    test_a_spec_is_the_same_job_only_when_every_field_is_equal()
    test_declared_ports_order_by_host_then_container()
    test_a_dispatch_message_is_due_once_its_hold_has_ended()
    test_a_new_mark_has_nothing_set_but_its_job_host_and_times()
    print("test_record.mojo: PASS")
