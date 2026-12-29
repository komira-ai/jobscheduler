# =============================================================================
# test_records.mojo: what the provider's own records answer, with no request:
# `capacity` and `verify_instance` through the lifecycles that make records
# overlap or go stale (a lost launch answer that lands, the extras of a launch,
# suspects, reads and releases that come before or after a launch answer, a
# launch again under a released acquire id), the capabilities with no catalog.
#
# The port of crates/js-provider-lambdalabs/tests/offline/records.rs, by name:
# all sixteen tests but one. The fake's failure order
# (the_next_call_failure_comes_before_the_one_queued_for_its_kind) is
# test_fake_launch.mojo's fail_next_call test. The test that parked a request
# inside the API on a thread (capacity_and_hello_matching_answer_while_a_request_
# is_in_flight) cannot park one here: it keeps what that test asserts that does
# not need a thread, that `capacity` and `verify_instance` answer from the
# records while a launch is unresolved and make no call of their own (the fake's
# call log is the witness), and the rest of the Rust test, the records landing
# once the request goes on, is its second half.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    Acquired,
    Capacity,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Released,
    SchedulerId,
    block_on,
)

from js_provider_lambdalabs import ACQUIRE_TAG, POOL_TAG, SCHEDULER_TAG, ApiError, Architecture, Call, InstanceTypeOffer, Tag
from js_provider_lambdalabs.rig import SCHEDULER, Rig, ask, host, id, live, offer, rig, row, tag

comptime _MS: UInt64 = 1_000_000


def _roomy(machines: Int) raises -> Rig:
    """A provider with room for `machines` and no space between launches."""
    return rig(live(machines).launch_interval_ms(0))


def _cap(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _accepted(answer: Acquired) raises -> HostRef:
    if not answer.is_accepted():
        raise Error("expected an accepted launch, got " + String(answer))
    return answer.held.value().id.copy()


def _name_of(acquire: String) raises -> String:
    """The name this scheduler derives for `acquire`."""
    return ask(acquire).name.as_str()


def _hello(name: String, instance: Optional[String] = None) -> Hello:
    return Hello(name=name, instance_id=instance.copy(), identity=None)


def _ours(acquire: String) -> List[Tag]:
    """The marks this scheduler puts on the instance of `acquire`."""
    var tags = List[Tag]()
    tags.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    tags.append(tag(String(ACQUIRE_TAG), acquire))
    tags.append(tag(String(POOL_TAG), "pool-a"))
    return tags^


def _lost(r: Rig) raises:
    """The next launch lands and its answer is lost."""
    r.fake.lose_response(Call.Launch, ApiError.Transport("reset"))


def _same(found: Optional[HostRef], want: HostRef) -> Bool:
    return Bool(found) and found.value() == want


def test_a_lost_launch_that_landed_is_counted_once_after_a_list() raises:
    """A launch that landed with its answer lost holds one place while
    unanswered; once a list shows its instance, that instance holds it, not
    the instance and the launch."""
    var r = _roomy(3)
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.provider.capacity(), _cap(0, 2))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 2))


def test_the_extra_of_a_launch_is_counted_once_and_not_supplied() raises:
    """A launch that started two instances counts both and supplies only the
    one it is answered with, and a list showing both changes neither count."""
    var r = _roomy(4)
    r.fake.launch_creates(2)
    var answer = r.provider.acquire(ask("a1"))
    assert_true(answer.is_accepted())
    assert_equal(len(answer.extras), 1)
    assert_equal(r.provider.capacity(), _cap(1, 2))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 2))


def test_a_suspect_holds_a_place_until_a_read_finds_it_ended() raises:
    """A suspect (our name, none of our tags) holds a place until a read by id
    finds it terminated, and another until a read finds it gone."""
    var r = _roomy(4)
    var own = HostName.prefix(SchedulerId.new(SCHEDULER))
    var names: List[String] = ["suspect0001", "suspect0002"]
    for text in names:
        r.fake.add_instance(row(text, Optional[String](own + "0123456789ab"), HostStatus.Active(), List[Tag]()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(0, 2))
    r.fake.set_status(id("suspect0001"), HostStatus.Terminated())
    assert_equal(r.provider.observe(host("suspect0001")), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity(), _cap(0, 3))
    r.fake.remove_instance(id("suspect0002"))
    assert_equal(r.provider.observe(host("suspect0002")), Observed.Absent())
    assert_equal(r.provider.capacity(), _cap(0, 4))


def test_a_launch_answer_never_brings_back_a_later_read_or_release() raises:
    """An instance a read found gone stays gone and one a release found
    terminating stays terminating, through a later acquire whose list fails; a
    hello by their names matches nothing."""
    var r = _roomy(4)
    var gone = _accepted(r.provider.acquire(ask("a1")))
    r.fake.remove_instance(id(gone.as_str()))
    assert_equal(r.provider.observe(gone^), Observed.Absent())
    var ending = _accepted(r.provider.acquire(ask("a2")))
    assert_equal(r.provider.release(ending^), Released.Terminating(HostStatus.Terminating()))
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    assert_equal(r.provider.acquire(ask("a3")), Acquired.Unknown())
    assert_equal(r.provider.capacity(), _cap(0, 3))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a1")))))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a2")))))


def test_a_list_keeps_a_launch_it_does_not_show_yet() raises:
    """An instance the launch guard holds that a list does not show yet stays
    held, and a terminating one a list no longer shows is still not supplied."""
    var r = _roomy(4)
    var unseen = _accepted(r.provider.acquire(ask("a1")))
    r.fake.remove_instance(id(unseen.as_str()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 3))
    assert_true(_same(r.provider.verify_instance(_hello(_name_of("a1"))), unseen))
    var ending = _accepted(r.provider.acquire(ask("a2")))
    assert_equal(r.provider.release(ending.copy()), Released.Terminating(HostStatus.Terminating()))
    r.fake.remove_instance(id(ending.as_str()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 2))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a2")))))


def test_a_hello_by_name_alone_needs_one_running_instance_of_that_name() raises:
    """After a release and a launch again under one acquire id, a hello by name
    alone is the running instance and one with an instance id is exactly that
    instance; with two running instances of one name a hello by name alone is
    matched to neither."""
    var r = _roomy(4)
    var first = _accepted(r.provider.acquire(ask("a1")))
    assert_true(r.provider.release(first.copy()).is_terminating())
    var second = _accepted(r.provider.acquire(ask("a1")))
    assert_true(first != second)
    var name = _name_of("a1")
    assert_true(_same(r.provider.verify_instance(_hello(name)), second))
    assert_true(_same(r.provider.verify_instance(_hello(name, Optional[String](first.as_str()))), first))
    r.fake.add_instance(row("twin0001", Optional[String](name), HostStatus.Active(), _ours("a1")))
    _ = r.provider.list()
    assert_false(Bool(r.provider.verify_instance(_hello(name))))
    assert_true(_same(r.provider.verify_instance(_hello(name, Optional[String]("twin0001"))), host("twin0001")))


def test_a_hello_is_not_matched_to_a_partly_marked_or_misnamed_instance() raises:
    """After a list, none of these authenticates a hello: our name and no tags,
    our tags and no name, our tags with a name that carries our prefix but is
    not one we derive; neither by name alone nor with the instance id."""
    var r = _roomy(4)
    var prefix = HostName.prefix(SchedulerId.new(SCHEDULER))
    var malformed = prefix + "not-a-hash"
    r.fake.add_instance(row("nametag0001", Optional[String](_name_of("a1")), HostStatus.Active(), List[Tag]()))
    r.fake.add_instance(row("tagonly0001", Optional[String](), HostStatus.Active(), _ours("a2")))
    r.fake.add_instance(row("badname0001", Optional[String](malformed), HostStatus.Active(), _ours("a3")))
    _ = r.provider.list()
    var names: List[String] = [_name_of("a1"), _name_of("a2"), malformed]
    var instances: List[String] = ["nametag0001", "tagonly0001", "badname0001"]
    for i in range(3):
        assert_false(Bool(r.provider.verify_instance(_hello(names[i]))))
        assert_false(Bool(r.provider.verify_instance(_hello(names[i], Optional[String](instances[i])))), instances[i])


def test_capacity_counts_preempted_and_unknown_statuses_and_reads_before_a_list() raises:
    """A preempted instance is not supplied and still counts; one in a status
    this crate does not know is supplied and counts; a fresh provider that
    releases or reads an instance it has not listed answers what the API said
    and adds nothing it does not know."""
    var r = _roomy(4)
    var texts: List[String] = ["preempted0001", "unknown0001", "running0001"]
    var statuses: List[HostStatus] = [HostStatus.Preempted(), HostStatus.Unknown("rebooting"), HostStatus.Active()]
    for i in range(3):
        var acquire = texts[i] + "-acquire"
        r.fake.add_instance(row(texts[i], Optional[String](_name_of(acquire)), statuses[i].copy(), _ours(acquire)))
    assert_true(r.provider.release(host("running0001")).is_terminating())
    assert_true(r.provider.observe(host("unknown0001")).is_present())
    assert_equal(r.provider.capacity(), _cap(0, 4))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 1))


def test_the_capabilities_hold_when_nothing_is_available_and_the_catalog_fails() raises:
    """The capabilities are the same with no type in any region and with the
    types call failing, and they make no call."""
    var r = _roomy(1)
    var caps = r.provider.capabilities()
    var types = len(r.fake.calls())
    var none = List[InstanceTypeOffer]()
    none.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), List[String]()))
    r.fake.set_offers(none^)
    assert_equal(len(block_on(r.provider.catalog(), CancellationToken.never())), 0)
    types += 1
    assert_true(r.provider.capabilities() == caps)
    r.fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var failed = False
    try:
        _ = block_on(r.provider.catalog(), CancellationToken.never())
    except:
        failed = True
    assert_true(failed)
    types += 1
    assert_true(r.provider.capabilities() == caps)
    assert_equal(len(r.fake.calls()), types, "capabilities make no call")


def test_capacity_and_hello_matching_answer_from_the_records_and_make_no_call() raises:
    """With a launch unresolved (its answer lost), `capacity` and
    `verify_instance` answer from the records and send no request; once a list
    shows the instance the records hold it and a hello by its name matches
    it."""
    var r = _roomy(2)
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    var calls = len(r.fake.calls())
    assert_equal(r.provider.capacity(), _cap(0, 1))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a1")))))
    assert_equal(len(r.fake.calls()), calls, "no request was made")
    var landed = r.provider.list()[0].id.copy()
    assert_equal(len(r.fake.calls()), calls + 1)
    assert_equal(r.provider.capacity(), _cap(1, 1))
    assert_true(_same(r.provider.verify_instance(_hello(_name_of("a1"))), landed))
    assert_equal(len(r.fake.calls()), calls + 1)


def test_what_the_guards_probe_reads_reaches_the_records() raises:
    """Once the hold has run out, an instance the guard's probe finds gone, and
    one it finds terminated (its tags gone, so no list shows it as ours), are
    no longer supplied and match no hello."""
    var r = _roomy(4)
    var past_the_hold: UInt64 = 11 * 60 * 1000
    var gone = _accepted(r.provider.acquire(ask("a1")))
    r.fake.remove_instance(id(gone.as_str()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 3))
    r.clock.advance_ns(past_the_hold * _MS)
    _ = _accepted(r.provider.acquire(ask("a2")))
    assert_equal(r.provider.capacity(), _cap(1, 3))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a1")))))

    var ended = _accepted(r.provider.acquire(ask("a3")))
    var edited = r.fake.instances()[len(r.fake.instances()) - 1].copy()
    assert_equal(edited.id.as_str(), ended.as_str())
    edited.tags = List[Tag]()
    edited.status = HostStatus.Terminated()
    r.fake.replace_instance(id(ended.as_str()), edited^)
    r.clock.advance_ns(past_the_hold * _MS)
    _ = _accepted(r.provider.acquire(ask("a4")))
    assert_equal(r.provider.capacity(), _cap(2, 2))
    assert_false(Bool(r.provider.verify_instance(_hello(_name_of("a3")))))


def test_a_lost_replacement_launch_keeps_its_place() raises:
    """A launch with no answer under the acquire id of an instance released
    before it holds its place: the terminating instance is not the one the lost
    launch may have made."""
    var r = _roomy(2)
    var first = _accepted(r.provider.acquire(ask("a1")))
    assert_true(r.provider.release(first^).is_terminating())
    r.fake.fail_next(Call.Launch, ApiError.Transport("timed out"))
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.provider.capacity(), _cap(0, 0))


def test_a_lost_launch_that_landed_is_not_counted_again_once_its_instance_ends() raises:
    """A launch whose answer was lost, once a list has shown its instance, is
    that instance: released, then found terminated, then gone, it is not counted
    again beside it."""
    var r = _roomy(3)
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    var landed = r.provider.list()[0].id.copy()
    assert_equal(r.provider.capacity(), _cap(1, 2))
    assert_true(r.provider.release(landed.copy()).is_terminating())
    assert_equal(r.provider.capacity(), _cap(0, 2))
    r.fake.set_status(id(landed.as_str()), HostStatus.Terminated())
    assert_equal(r.provider.observe(landed.copy()), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity(), _cap(0, 3))
    r.fake.remove_instance(id(landed.as_str()))
    assert_equal(r.provider.observe(landed^), Observed.Absent())
    assert_equal(r.provider.capacity(), _cap(0, 3))


def test_a_replacement_launch_that_also_lost_its_answer_is_not_linked_to_the_released_predecessor() raises:
    """The predecessor landed with its answer lost, a list linked it, it was
    released, and the replacement under the same acquire id timed out with no
    effect: the replacement holds its own place (one of three, nothing
    supplied)."""
    var r = _roomy(3)
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    var first = r.provider.list()[0].id.copy()
    assert_true(r.provider.release(first^).is_terminating())
    r.fake.fail_next(Call.Launch, ApiError.Transport("timed out"))
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.provider.capacity(), _cap(0, 1))


def test_a_replacement_launch_that_landed_is_linked_to_its_own_instance() raises:
    """The same replacement when its lost answer did land: until a list shows
    its instance it holds its own place; once a list shows it, it is linked to
    that instance (supplied, not counted again), the released predecessor is
    counted once, and the link outlasts the release of the new instance."""
    var r = _roomy(3)
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    var first = r.provider.list()[0].id.copy()
    assert_true(r.provider.release(first.copy()).is_terminating())
    _lost(r)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.provider.capacity(), _cap(0, 1))
    var second = Optional[HostRef]()
    for held in r.provider.list():
        if held.id != first:
            second = Optional[HostRef](held.id.copy())
    assert_equal(r.provider.capacity(), _cap(1, 1))
    assert_true(r.provider.release(second.take()).is_terminating())
    assert_equal(r.provider.capacity(), _cap(0, 1))


def main() raises:
    test_a_lost_launch_that_landed_is_counted_once_after_a_list()
    test_the_extra_of_a_launch_is_counted_once_and_not_supplied()
    test_a_suspect_holds_a_place_until_a_read_finds_it_ended()
    test_a_launch_answer_never_brings_back_a_later_read_or_release()
    test_a_list_keeps_a_launch_it_does_not_show_yet()
    test_a_hello_by_name_alone_needs_one_running_instance_of_that_name()
    test_a_hello_is_not_matched_to_a_partly_marked_or_misnamed_instance()
    test_capacity_counts_preempted_and_unknown_statuses_and_reads_before_a_list()
    test_the_capabilities_hold_when_nothing_is_available_and_the_catalog_fails()
    test_capacity_and_hello_matching_answer_from_the_records_and_make_no_call()
    test_what_the_guards_probe_reads_reaches_the_records()
    test_a_lost_replacement_launch_keeps_its_place()
    test_a_lost_launch_that_landed_is_not_counted_again_once_its_instance_ends()
    test_a_replacement_launch_that_also_lost_its_answer_is_not_linked_to_the_released_predecessor()
    test_a_replacement_launch_that_landed_is_linked_to_its_own_instance()
    print("test_records: PASS")
