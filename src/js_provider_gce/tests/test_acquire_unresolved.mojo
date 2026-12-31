# =============================================================================
# test_acquire_unresolved.mojo: what an acquire does when an answer is missing
# or unreadable: labels that are refused, a throttle, an operation that cannot
# be read or ends with an error or names no instance, the cap, a half-marked
# instance, a failed read before the insert, a terminated instance, and the
# lookup of the acquire's instances page by page.
#
# The port of the last twelve tests of crates/js-provider-gce/tests/offline/
# acquire.rs, by name (the first twelve, not eleven as the plan counts, are test_acquire.mojo, which names the
# API of the rig these tests assume too: Rig, Edits and EditedRig of
# js_provider_gce/testing.mojo). Time is the rig's `ManualClock`, moved with
# `advance_ns`; the hold of an insert with no answer is `HOLD_MS`.
# `Edits.next_token` makes every list page name one next page, as a cloud that
# answers the token it was given.
#
# Catches: a label rewritten into something else, a throttle read as a refusal
# (a retry that inserts twice), an unreadable operation taken for a failure, an
# operation error taken for success or an unlisted one for a refusal, an answer
# read by its first code only or read a second time, an operation with no
# target taken for a launch with no machine, a cap that leaves out an unanswered
# insert or counts it beside the machine it made, a suspect taken for the
# acquire's machine, a failed read taken for a reason to insert, a terminated
# instance taken for the acquire's machine, and a lookup that reads the first
# page only or gives up on a partial list as if it were whole.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Capacity, Held, Reason, Refusal, RefusalCode

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.fake import FakeGce
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.launch import Instance, InstanceStatus
from js_provider_gce.own import LabelError
from js_provider_gce.testing import (
    HOLD_MS,
    OTHER_ZONE,
    SCHEDULER,
    Account,
    Edits,
    Rig,
    ask,
    host,
    live,
    marks,
    ours,
    rig,
    rig_edited,
    row,
    stranger,
    zone,
)

comptime _SECOND_NS: UInt64 = 1_000_000_000


def _accepted(answer: Acquired) raises -> Held:
    assert_true(answer.is_accepted(), "not accepted: " + String(answer))
    return answer.held.value().copy()


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _calls(fake: FakeGce, method: Method) -> Int:
    var n = 0
    for called in fake.methods():
        if called == method:
            n += 1
    return n


def _methods_are(fake: FakeGce, *want: Method) -> Bool:
    var got = fake.methods()
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _can_add(capacity: Capacity) -> Int:
    return Int(capacity.can_add.value())


def _old(id_text: String, acquire: String) raises -> Instance:
    """An instance of the acquire that is gone from the cloud's point of view
    but still listed: terminated, in the other zone, so its name does not block
    a new insert."""
    var gone = ours(id_text, InstanceStatus.Terminated(), acquire)
    gone.zone = zone(OTHER_ZONE)
    return gone^


def _refuses_labels(lab: Rig[GoogleIdentityVerifier], var labels: List[Tuple[String, String]], why: LabelError) raises:
    var request = ask("a1")
    request.labels = labels^
    assert_equal(lab.provider.acquire(request), _refused(RefusalCode.Shape, Reason.Label(String(why))))


def test_labels_that_cannot_be_labels_refuse_the_acquire() raises:
    """A label which cannot be a label of the cloud (a key with an upper-case
    letter, a value with one, a key given twice, more labels than the cloud
    takes) is refused as a shape error that carries the words for why, with
    nothing sent. It catches a label rewritten into something else, which could
    make two labels one."""
    var lab = rig(live(2))
    var upper_key = List[Tuple[String, String]]()
    upper_key.append(("Team", "infra"))
    _refuses_labels(lab, upper_key^, LabelError.Key("Team"))
    var upper_value = List[Tuple[String, String]]()
    upper_value.append(("team", "Infra"))
    _refuses_labels(lab, upper_value^, LabelError.Value("team"))
    var twice = List[Tuple[String, String]]()
    twice.append(("team", "a"))
    twice.append(("team", "b"))
    _refuses_labels(lab, twice^, LabelError.Twice("team"))
    var many = List[Tuple[String, String]]()
    for n in range(63):
        many.append(("k" + String(n), "v"))
    _refuses_labels(lab, many^, LabelError.TooMany(65))
    assert_equal(len(lab.fake.methods()), 0)


def test_throttle_is_unknown_and_never_a_second_launch() raises:
    """An insert that is throttled answers `Unknown`, sends no second insert
    while the hold lasts (the retry is deferred by the time that is left of it),
    and counts toward the cap; a throttle after the instance landed is settled
    by the next try finding it, so the cloud inserted once; and a list that is
    throttled before the insert is `Unknown` with no insert sent, and the retry
    with the same acquire id inserts once. It catches a throttle read as a
    refusal, which would let a retry insert twice."""
    var lab = rig(live(4))
    var throttle = ApiError.answered("rateLimitExceeded")
    lab.fake.fail_next(Method.InsertInstance, throttle.copy())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lab.fake.inserted(), 0)
    assert_equal(_can_add(lab.provider.capacity()), 3)
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Deferred(HOLD_MS))
    lab.clock.advance_ns(100 * _SECOND_NS)
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Deferred(HOLD_MS - 100_000))
    assert_equal(_calls(lab.fake, Method.InsertInstance), 1)

    lab.fake.lose_after_next(Method.InsertInstance, throttle.copy())
    assert_equal(lab.provider.acquire(ask("a2")), Acquired.Unknown())
    assert_equal(lab.fake.inserted(), 1)
    var landed = _accepted(lab.provider.acquire(ask("a2")))
    assert_true(landed.id == lab.fake.instances()[0].host_ref())
    assert_equal(lab.fake.inserted(), 1)

    lab.fake.fail_next(Method.ListInstances, throttle^)
    var inserts = _calls(lab.fake, Method.InsertInstance)
    assert_equal(lab.provider.acquire(ask("a3")), Acquired.Unknown())
    assert_equal(_calls(lab.fake, Method.InsertInstance), inserts)
    _ = _accepted(lab.provider.acquire(ask("a3")))
    assert_equal(lab.fake.inserted(), 2)


def test_an_operation_that_cannot_be_read_is_unknown() raises:
    """An insert whose operation cannot be read is `Unknown` and holds its room
    though the instance did land, and the retry answers that instance through
    the label lookup and inserts nothing more. It catches an unreadable
    operation taken for a failure."""
    var lab = rig(live(2))
    lab.fake.fail_next(Method.GetOperation, ApiError.Timeout())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lab.fake.inserted(), 1)
    assert_equal(_can_add(lab.provider.capacity()), 1)
    var held = _accepted(lab.provider.acquire(ask("a1")))
    assert_true(held.id == lab.fake.instances()[0].host_ref())
    assert_equal(lab.fake.inserted(), 1)
    assert_equal(_calls(lab.fake, Method.InsertInstance), 1)


def test_an_operation_error_is_mapped_by_its_code() raises:
    """An operation that finishes with an error is mapped by its code: no
    capacity in the zone is refused as capacity and the quota as quota, each
    with the code as the reason, no instance inserted and the room freed; and a
    code the table does not list is `Unknown`, holds its room, and defers the
    retry. It catches an operation error taken for success, or an unlisted one
    taken for a refusal."""
    var codes: List[String] = ["ZONE_RESOURCE_POOL_EXHAUSTED", "QUOTA_EXCEEDED"]
    var constants: List[RefusalCode] = [RefusalCode.Capacity, RefusalCode.Quota]
    for n in range(len(codes)):
        var lab = rig(live(1))
        lab.fake.fail_next_operation(codes[n])
        assert_equal(lab.provider.acquire(ask("a1")), _refused(constants[n], Reason.Api(codes[n])))
        assert_equal(lab.fake.inserted(), 0)
        assert_equal(_can_add(lab.provider.capacity()), 1)
    var lab = rig(live(1))
    lab.fake.fail_next_operation("SOMETHING_NEW")
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lab.fake.inserted(), 0)
    assert_equal(_can_add(lab.provider.capacity()), 0)
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Deferred(HOLD_MS))


def test_an_insert_answered_done_with_errors_is_mapped_by_its_first_refusal() raises:
    """An insert whose answer is already done with error codes is mapped
    without reading the operation: the first code the table refuses decides
    (here a quota after a code it does not list), and codes it does not list at
    all are `Unknown`. It catches an answer that is read by its first code
    only, or that is read a second time."""
    var account = Account()
    var edits = Edits()
    edits.insert_codes = ["SOMETHING_NEW", "QUOTA_EXCEEDED"]
    var provider = rig_edited(account, edits, live(1))
    assert_equal(
        provider.provider.acquire(ask("a1")), _refused(RefusalCode.Quota, Reason.Api("QUOTA_EXCEEDED"))
    )
    assert_equal(_can_add(provider.provider.capacity()), 1)
    assert_equal(_calls(account.fake, Method.GetOperation), 0)

    var second = Account()
    var other = Edits()
    other.insert_codes = ["SOMETHING_NEW"]
    var unlisted = rig_edited(second, other, live(1))
    assert_equal(unlisted.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(_can_add(unlisted.provider.capacity()), 0)
    assert_equal(_calls(second.fake, Method.GetOperation), 0)


def test_an_operation_that_names_no_instance_is_unknown() raises:
    """An operation that names no instance, in the insert's answer and in the
    read, is `Unknown` though the instance landed and the retry finds it; and
    when only the read leaves the instance out, the one the insert's answer
    names is the answer. It catches an operation with no target taken for a
    launch with no machine."""
    var account = Account()
    var edits = Edits()
    edits.insert_without_target = True
    edits.read_without_target = True
    var lab = rig_edited(account, edits, live(1))
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(account.fake.inserted(), 1)
    assert_equal(_can_add(lab.provider.capacity()), 0)
    var held = _accepted(lab.provider.acquire(ask("a1")))
    assert_true(held.id == account.fake.instances()[0].host_ref())
    assert_equal(account.fake.inserted(), 1)

    var second = Account()
    var read_only = Edits()
    read_only.read_without_target = True
    var again = rig_edited(second, read_only, live(1))
    var found = _accepted(again.provider.acquire(ask("a1")))
    assert_true(found.id == second.fake.instances()[0].host_ref())


def test_the_cap_counts_launched_and_unanswered_machines() raises:
    """When the cap is reached the acquire is denied with the count and the
    cap, and nothing is inserted; an insert with no answer counts toward the cap
    while it is unresolved; and the cap is the number of machines, not of
    acquires."""
    var lab = rig(live(1))
    _ = _accepted(lab.provider.acquire(ask("a1")))
    var at_max = _refused(RefusalCode.Denied, Reason.AtMaxMachines(1, 1))
    assert_equal(lab.provider.acquire(ask("a2")), at_max)
    assert_equal(lab.fake.inserted(), 1)

    var lost = rig(live(1))
    lost.fake.fail_next(Method.InsertInstance, ApiError.Timeout())
    assert_equal(lost.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lost.provider.acquire(ask("a2")), at_max)
    assert_equal(_calls(lost.fake, Method.InsertInstance), 1)


def test_an_unresolved_launch_and_the_machine_it_made_count_once() raises:
    """An insert whose answer was lost after it landed counts toward the cap
    once: while it is unresolved and no list shows its machine, the insert is
    counted; once a list shows that machine, the machine is counted and the
    unresolved insert of the same acquire is not counted again. It catches a
    count that adds the unresolved insert beside the machine it made, which
    would refuse an acquire the cap still has room for."""
    var lab = rig(live(2))
    lab.fake.lose_after_next(Method.InsertInstance, ApiError.Timeout())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lab.fake.inserted(), 1)
    assert_equal(_can_add(lab.provider.capacity()), 1)
    var listed = lab.provider.list()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].acquire, "a1")
    var capacity = lab.provider.capacity()
    assert_equal(capacity.supplied, UInt32(1))
    assert_equal(_can_add(capacity), 1)
    _ = _accepted(lab.provider.acquire(ask("a2")))
    assert_equal(lab.fake.inserted(), 2)


def test_a_half_marked_instance_blocks_its_acquire_and_counts_toward_the_cap() raises:
    """An instance of the acquire that carries some of this scheduler's marks
    and not all (here the right labels and another name) denies the acquire as
    half-marked with nothing inserted; and the provider counts such an instance
    toward the cap for every other acquire."""
    var lab = rig(live(1))
    lab.fake.add_instance(row(stranger(8), InstanceStatus.Running(), "renamed", marks(SCHEDULER, "a1")))
    assert_equal(lab.provider.acquire(ask("a1")), _refused(RefusalCode.Denied, Reason.HalfMarked(1)))
    assert_equal(lab.fake.inserted(), 0)
    assert_equal(_can_add(lab.provider.capacity()), 0)
    assert_equal(lab.provider.acquire(ask("a2")), _refused(RefusalCode.Denied, Reason.AtMaxMachines(1, 1)))


def test_a_failed_read_before_the_insert_is_unknown_and_sends_no_insert() raises:
    """When the instances of the acquire cannot be read, the acquire answers
    `Unknown` and no insert is sent, and the acquire is not left unresolved:
    nothing was sent that could have landed."""
    var lab = rig(live(1))
    lab.fake.fail_next(Method.ListInstances, ApiError.Transport("reset"))
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_true(_methods_are(lab.fake, Method.ListInstances))
    assert_equal(_can_add(lab.provider.capacity()), 1)
    _ = _accepted(lab.provider.acquire(ask("a1")))


def test_a_terminated_instance_of_the_acquire_is_not_its_machine() raises:
    """A terminated instance of the acquire is not its machine: the acquire
    inserts a new one."""
    var lab = rig(live(2))
    var earlier = stranger(7)
    lab.fake.add_instance(_old(earlier, "a1"))
    var held = _accepted(lab.provider.acquire(ask("a1")))
    assert_true(held.id != host(earlier))
    assert_equal(lab.fake.inserted(), 1)


def test_the_lookup_walks_every_page_and_a_page_that_fails_is_unknown() raises:
    """The lookup of the acquire's instances walks every page: with the list in
    pages of one, two terminated instances and a running one of the acquire, the
    running one is the answer and nothing is inserted; a page that fails, a page
    that names a scope it could not reach and a page that answers the token it
    was given are each `Unknown` with no insert sent, and a retry then goes on.
    It catches a lookup that reads the first page only, and a lookup that gives
    up on a partial list as if it were whole."""
    var lab = rig(live(3))
    lab.fake.paginate(1)
    lab.fake.add_instance(_old(stranger(1), "a1"))
    lab.fake.add_instance(_old(stranger(2), "a1"))
    lab.fake.add_instance(ours(stranger(3), InstanceStatus.Running(), "a1"))
    var held = _accepted(lab.provider.acquire(ask("a1")))
    assert_true(held.id == host(stranger(3)))
    assert_equal(_calls(lab.fake, Method.ListInstances), 3)
    assert_equal(lab.fake.inserted(), 0)

    var failing_page = rig(live(3))
    failing_page.fake.paginate(1)
    failing_page.fake.add_instance(_old(stranger(1), "a1"))
    failing_page.fake.add_instance(_old(stranger(2), "a1"))
    failing_page.fake.fail_page(2)
    assert_equal(failing_page.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_true(_methods_are(failing_page.fake, Method.ListInstances, Method.ListInstances))
    _ = _accepted(failing_page.provider.acquire(ask("a1")))
    assert_equal(failing_page.fake.inserted(), 1)

    var unreachable = rig(live(3))
    unreachable.fake.answer_unreachable_once()
    assert_equal(unreachable.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_true(_methods_are(unreachable.fake, Method.ListInstances))
    _ = _accepted(unreachable.provider.acquire(ask("a1")))

    var account = Account()
    var edits = Edits()
    edits.next_token = Optional[String]("stuck")
    var stuck = rig_edited(account, edits, live(3))
    assert_equal(stuck.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_true(_methods_are(account.fake, Method.ListInstances, Method.ListInstances))


def main() raises:
    test_labels_that_cannot_be_labels_refuse_the_acquire()
    test_throttle_is_unknown_and_never_a_second_launch()
    test_an_operation_that_cannot_be_read_is_unknown()
    test_an_operation_error_is_mapped_by_its_code()
    test_an_insert_answered_done_with_errors_is_mapped_by_its_first_refusal()
    test_an_operation_that_names_no_instance_is_unknown()
    test_the_cap_counts_launched_and_unanswered_machines()
    test_an_unresolved_launch_and_the_machine_it_made_count_once()
    test_a_half_marked_instance_blocks_its_acquire_and_counts_toward_the_cap()
    test_a_failed_read_before_the_insert_is_unknown_and_sends_no_insert()
    test_a_terminated_instance_of_the_acquire_is_not_its_machine()
    test_the_lookup_walks_every_page_and_a_page_that_fails_is_unknown()
    print("test_acquire_unresolved: PASS")
