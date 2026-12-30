# =============================================================================
# test_acquire_guard.mojo: the cap on machines, the suspects, the idempotent
# answer and the spacing of launches, on a provider over the in-memory account.
#
# The port of the rest of crates/js-provider-lambdalabs/tests/offline/
# acquire.rs: max_machines_is_checked_against_a_fresh_list_before_each_launch
# ... an_answer_naming_no_instance_is_unknown_and_holds_its_slot. The first
# tests of that file are test_acquire_gates.mojo, which also holds the default
# launch interval of tests/offline/config.rs. The Rust `update_instance` edits
# of a row's name and tags are a read of the row from `FakeLambda.instances()`
# (which logs no call) and a `FakeLambda.replace_instance` of the edited row;
# a launch spacing is read from `Acquired.Deferred(wait_ms)` (milliseconds,
# rounded up from the nanoseconds of the manual clock).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, HostStatus, Reason, Refusal, RefusalCode, Released

from js_provider_lambdalabs import SCHEDULER_TAG, ApiError, Call, ErrorCode, Tag
from js_provider_lambdalabs.rig import INTERVAL_MS, SCHEDULER, Rig, ask, host, id, instance_of, live, rig, row, tag

comptime _MS: UInt64 = 1_000_000


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _at_max(held: Int, max_machines: Int) -> Acquired:
    return _refused(RefusalCode.Denied, Reason.AtMaxMachines(held, max_machines))


def _held_id(answer: Acquired) raises -> String:
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().id.as_str()


def _interval(r: Rig):
    r.clock.advance_ns(INTERVAL_MS * _MS)


def _edit(r: Rig, text: String, name: Optional[String], tags: List[Tag]) raises:
    """Replaces the name and the tags of the instance `text` in the account."""
    var changed = instance_of(r.fake, text)
    changed.name = name.copy()
    changed.tags = tags.copy()
    r.fake.replace_instance(id(text), changed^)


def test_max_machines_is_checked_against_a_fresh_list_before_each_launch() raises:
    """With room for two, the third acquire is refused with held 2 of 2 and no
    third launch; the list is read again for each acquire (three reads for
    three acquires), not remembered from the last one."""
    var r = rig(live(2))
    var names: List[String] = ["a", "b"]
    for name in names:
        _ = _held_id(r.provider.acquire(ask(name)))
        _interval(r)
    assert_equal(r.provider.acquire(ask("c")), _at_max(2, 2))
    assert_equal(r.fake.count(Call.Launch), 2)
    assert_equal(r.fake.count(Call.ListInstances), 3)


def test_with_room_for_one_more_the_same_request_launches() raises:
    """With room for three, three acquires launch three instances."""
    var r = rig(live(3))
    var names: List[String] = ["a", "b", "c"]
    for name in names:
        _ = _held_id(r.provider.acquire(ask(name)))
        _interval(r)
    assert_equal(r.fake.count(Call.Launch), 3)


def test_instances_of_other_owners_do_not_count_but_our_terminating_ones_do() raises:
    """An instance of another owner is not counted; one of ours that is
    terminating still bills and is counted (the third acquire is refused with
    held 2 of 2); once it is terminated it is not counted and the acquire
    launches."""
    var r = rig(live(2))
    var theirs = List[Tag]()
    theirs.append(tag("team", "x"))
    r.fake.add_instance(row("theirs", Optional[String]("their-box"), HostStatus.Active(), theirs^))
    _ = _held_id(r.provider.acquire(ask("a")))
    _interval(r)
    r.fake.set_status(id("fake0001"), HostStatus.Terminating())
    _ = _held_id(r.provider.acquire(ask("b")))
    _interval(r)
    assert_equal(r.provider.acquire(ask("c")), _at_max(2, 2))
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    _ = _held_id(r.provider.acquire(ask("c")))


def test_the_refusal_reports_the_machines_held_and_the_cap_as_two_different_numbers() raises:
    """With a cap of one and three of our instances in the account, the refusal
    says held 3 and max 1, not the cap twice."""
    var r = rig(live(1))
    _ = _held_id(r.provider.acquire(ask("a")))
    _interval(r)
    var extra = r.fake.instances()[0].copy()
    extra.id = id("extra01")
    r.fake.add_instance(extra.copy())
    extra.id = id("extra02")
    r.fake.add_instance(extra^)
    assert_equal(r.provider.acquire(ask("b")), _at_max(3, 1))


def test_a_renamed_instance_blocks_launches_instead_of_slipping_past_max_machines() raises:
    """An instance of ours that someone renamed is a suspect: the next acquire
    is `Denied`/`HalfMarked` with a count of one and no launch is sent."""
    var r = rig(live(2))
    _ = _held_id(r.provider.acquire(ask("a")))
    _interval(r)
    _edit(r, "fake0001", Optional[String]("my-box"), r.fake.instances()[0].tags.copy())
    assert_equal(r.provider.acquire(ask("b")), _refused(RefusalCode.Denied, Reason.HalfMarked(1)))
    assert_equal(r.fake.count(Call.Launch), 1)


def test_an_instance_whose_tags_were_replaced_blocks_launches() raises:
    """An instance of ours whose tags were replaced blocks the next acquire as
    `HalfMarked(1)`; once it is terminated it is not billing and the block
    lifts."""
    var r = rig(live(5))
    _ = _held_id(r.provider.acquire(ask("a")))
    _interval(r)
    var note = List[Tag]()
    note.append(tag("note", "mine"))
    _edit(r, "fake0001", r.fake.instances()[0].name.copy(), note^)
    assert_equal(r.provider.acquire(ask("b")), _refused(RefusalCode.Denied, Reason.HalfMarked(1)))
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    _ = _held_id(r.provider.acquire(ask("b")))


def test_a_suspect_does_not_stop_the_idempotent_answer_for_an_acquire_already_launched() raises:
    """With a suspect in the account, an acquire already launched is answered
    with its own machine and no second launch, while a new acquire is held back
    by the same suspect."""
    var r = rig(live(5))
    _ = _held_id(r.provider.acquire(ask("a")))
    _interval(r)
    var marked = List[Tag]()
    marked.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    r.fake.add_instance(row("odd", Optional[String]("someone"), HostStatus.Active(), marked^))
    assert_equal(_held_id(r.provider.acquire(ask("a"))), "fake0001")
    assert_equal(r.fake.launched(), 1)
    assert_true(r.provider.acquire(ask("b")).is_refused())


def test_an_instance_listed_for_this_acquire_in_a_dead_state_is_returned_as_it_is() raises:
    """An instance of this acquire that the list shows unhealthy, preempted or
    active is returned as it is, with its status, and nothing more is
    launched."""
    var statuses: List[HostStatus] = [HostStatus.Unhealthy(), HostStatus.Preempted(), HostStatus.Active()]
    for status in statuses:
        var r = rig(live(5))
        _ = _held_id(r.provider.acquire(ask("a")))
        r.fake.set_status(id("fake0001"), status.copy())
        var answer = r.provider.acquire(ask("a"))
        assert_true(answer.is_accepted())
        assert_true(answer.held.value().status == status, String(status))
        assert_equal(r.fake.launched(), 1)


def test_a_terminating_instance_of_this_acquire_is_not_adopted() raises:
    """An instance of this acquire that is terminating is not the answer: a new
    instance is launched (`fake0002`)."""
    var r = rig(live(5))
    _ = _held_id(r.provider.acquire(ask("a")))
    r.fake.set_status(id("fake0001"), HostStatus.Terminating())
    _interval(r)
    assert_equal(_held_id(r.provider.acquire(ask("a"))), "fake0002")


def test_a_failed_list_before_the_launch_means_no_launch() raises:
    """A transport failure, an incomplete answer and a 500 on the list each
    make the acquire `Unknown` with no launch sent; once the list answers, the
    same request launches."""
    var r = rig(live(5))
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    r.fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    r.fake.fail_next(Call.ListInstances, ApiError.Api(500, ErrorCode.InternalError(), Optional[String]()))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    assert_equal(r.fake.count(Call.Launch), 0)
    _ = _held_id(r.provider.acquire(ask("a")))
    assert_equal(r.fake.count(Call.Launch), 1)


def test_launches_are_spaced_by_the_interval_on_the_injected_clock() raises:
    """After a launch the next is `Deferred` for the whole interval, then for
    what is left of it as the manual clock moves (12 s, then 7 s after 5 s),
    sends no request meanwhile, and launches when the interval has passed."""
    var r = rig(live(5))
    _ = _held_id(r.provider.acquire(ask("a")))
    assert_equal(r.provider.acquire(ask("b")), Acquired.Deferred(INTERVAL_MS))
    r.clock.advance_ns(5_000 * _MS)
    assert_equal(r.provider.acquire(ask("b")), Acquired.Deferred(7_000))
    assert_equal(r.fake.count(Call.Launch), 1)
    r.clock.advance_ns(7_000 * _MS)
    _ = _held_id(r.provider.acquire(ask("b")))
    assert_equal(r.fake.count(Call.Launch), 2)


def test_an_answer_naming_two_instances_keeps_the_first_and_releases_the_other() raises:
    """A launch that answers two ids keeps the first as the held machine and
    releases the second at once (it is terminating, reported in the extras);
    the account holds one booting and one terminating instance."""
    var r = rig(live(5))
    r.fake.launch_creates(2)
    var answer = r.provider.acquire(ask("a"))
    assert_true(answer.is_accepted())
    assert_true(answer.held.value().id == host("fake0001"))
    assert_equal(len(answer.extras), 1)
    assert_true(answer.extras[0].id == host("fake0002"))
    assert_equal(answer.extras[0].released, Released.Terminating(HostStatus.Terminating()))
    var states = r.fake.instances()
    assert_equal(len(states), 2)
    assert_true(states[0].status == HostStatus.Booting())
    assert_true(states[1].status == HostStatus.Terminating())


def test_an_answer_naming_no_instance_is_unknown_and_holds_its_slot() raises:
    """A launch that answers no id is `Unknown`, nothing is launched, and the
    slot is held: the next acquire is refused at 1 of 1."""
    var r = rig(live(1))
    r.fake.launch_creates(0)
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    assert_equal(r.fake.launched(), 0)
    _interval(r)
    assert_equal(r.provider.acquire(ask("b")), _at_max(1, 1))


def main() raises:
    test_max_machines_is_checked_against_a_fresh_list_before_each_launch()
    test_with_room_for_one_more_the_same_request_launches()
    test_instances_of_other_owners_do_not_count_but_our_terminating_ones_do()
    test_the_refusal_reports_the_machines_held_and_the_cap_as_two_different_numbers()
    test_a_renamed_instance_blocks_launches_instead_of_slipping_past_max_machines()
    test_an_instance_whose_tags_were_replaced_blocks_launches()
    test_a_suspect_does_not_stop_the_idempotent_answer_for_an_acquire_already_launched()
    test_an_instance_listed_for_this_acquire_in_a_dead_state_is_returned_as_it_is()
    test_a_terminating_instance_of_this_acquire_is_not_adopted()
    test_a_failed_list_before_the_launch_means_no_launch()
    test_launches_are_spaced_by_the_interval_on_the_injected_clock()
    test_an_answer_naming_two_instances_keeps_the_first_and_releases_the_other()
    test_an_answer_naming_no_instance_is_unknown_and_holds_its_slot()
    print("test_acquire_guard: PASS")
