# =============================================================================
# test_release.mojo: the provider's release, read by id, list and sweep over
# the in-memory account.
#
# The port of the provider-level tests of crates/js-provider-lambdalabs/tests/
# offline/release.rs that test_aborter.mojo (the release and sweep of the
# account) does not hold: is_gone_is_only_a_trusted_404_on_a_read_by_id,
# unresolved_names_the_launches_that_got_no_answer, list_returns_ours_with_their_
# states_and_an_error_is_not_an_empty_list, the sweep through the provider, and
# a_reference_that_is_no_instance_id_is_foreign_and_asks_the_api_nothing, with
# the claim table of tests/offline/own.rs (an_instance_is_ours_only_with_the_
# scheduler_tag_an_acquire_tag_and_the_name_prefix) which asks the provider
# what a release makes of an instance with these marks, and the provider's
# `observe`. The Rust edit of a row's name and tags is a read of the row from
# `FakeLambda.instances()` and `FakeLambda.replace_instance`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireId,
    Acquired,
    Claim,
    Held,
    HostRef,
    HostStatus,
    Observed,
    ProviderError,
    Released,
)

from js_provider_lambdalabs import ACQUIRE_TAG, SCHEDULER_TAG, ApiError, Call, Tag
from js_provider_lambdalabs.rig import INTERVAL_MS, SCHEDULER, Rig, ask, host, id, live, rig, row, tag

comptime _MS: UInt64 = 1_000_000


def _launched() raises -> Rig:
    """A rig with one launched instance, `fake0001`."""
    var r = rig(live(5))
    _ = r.provider.acquire(ask("a"))
    r.clock.advance_ns(INTERVAL_MS * _MS)
    return r^


def _ids(found: List[Held]) -> List[String]:
    var out = List[String]()
    for held in found:
        out.append(held.id.as_str())
    return out^


def _same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def test_is_gone_is_only_a_trusted_404_on_a_read_by_id() raises:
    """An instance that exists, in any state, is not gone; one the API answers
    with its documented 404 is gone once a list has worked; a failed read, a 404
    before a list has worked and a reference that is no id of the API are
    not."""
    var r = _launched()
    assert_false(r.provider.is_gone(host("fake0001")))
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    assert_false(r.provider.is_gone(host("fake0001")))
    r.fake.fail_next(Call.GetInstance, ApiError.Transport("down"))
    assert_false(r.provider.is_gone(host("fake0001")))
    assert_false(r.provider.is_gone(HostRef("not an id")))
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    assert_false(r.provider.is_gone(host("fake0009")))
    assert_true(r.provider.is_gone(host("fake0009")))


def test_unresolved_names_the_launches_that_got_no_answer() raises:
    """Nothing is unresolved before any launch; a launch whose answer was lost
    names its acquire id; two such launches name both, in order."""
    var r = rig(live(5))
    assert_equal(len(r.provider.unresolved()), 0)
    r.fake.fail_next(Call.Launch, ApiError.Transport("refused"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    var one = r.provider.unresolved()
    assert_equal(len(one), 1)
    assert_true(one[0] == AcquireId.new("a"))
    r.clock.advance_ns(INTERVAL_MS * _MS)
    r.fake.fail_next(Call.Launch, ApiError.Transport("refused"))
    assert_equal(r.provider.acquire(ask("b")), Acquired.Unknown())
    var two = r.provider.unresolved()
    assert_equal(len(two), 2)
    assert_true(two[0] == AcquireId.new("a"))
    assert_true(two[1] == AcquireId.new("b"))


def test_list_returns_ours_with_their_states_and_an_error_is_not_an_empty_list() raises:
    """The list holds ours only (not a foreign row, not a half-marked one), with
    the acquire and the status each has, in the account's order; a failed list
    is an error carrying the API's words, never an empty list."""
    var r = _launched()
    _ = r.provider.acquire(ask("b"))
    r.fake.set_status(id("fake0001"), HostStatus.Terminating())
    r.fake.add_instance(row("theirs", Optional[String]("box"), HostStatus.Active(), List[Tag]()))
    var half = List[Tag]()
    half.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    r.fake.add_instance(row("half", Optional[String]("box"), HostStatus.Active(), half^))
    var held = r.provider.list()
    assert_equal(len(held), 2)
    assert_equal(held[0].id.as_str(), "fake0001")
    assert_equal(held[0].acquire, "a")
    assert_true(held[0].status == HostStatus.Terminating())
    assert_equal(held[1].id.as_str(), "fake0002")
    assert_equal(held[1].acquire, "b")
    assert_true(held[1].status == HostStatus.Booting())
    r.fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    var failed = Optional[ProviderError]()
    try:
        _ = r.provider.list()
    except e:
        failed = Optional[ProviderError](e^)
    assert_true(failed.value() == ProviderError(String(ApiError.Incomplete())))


def test_observe_reads_by_id_and_updates_the_records() raises:
    """`observe` reads the instance by id: a present one in its state (the
    records follow: an ended one stops being supplied), a 404 as absent, a
    failed read as unknown."""
    var r = _launched()
    assert_equal(r.provider.observe(host("fake0001")), Observed.Present(HostStatus.Booting()))
    assert_equal(r.provider.capacity().supplied, 1)
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    assert_equal(r.provider.observe(host("fake0001")), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity().supplied, 0)
    r.fake.remove_instance(id("fake0001"))
    assert_equal(r.provider.observe(host("fake0001")), Observed.Absent())
    r.fake.fail_next(Call.GetInstance, ApiError.Transport("down"))
    assert_equal(r.provider.observe(host("fake0001")), Observed.Unknown())


def test_a_reference_that_is_no_instance_id_is_unknown_to_observe_and_foreign_to_release() raises:
    """A reference that is no instance id (empty, a space, a slash, a path) is
    `Unknown` to `observe` and `Foreign` to `release`, and the API is asked
    nothing."""
    var r = _launched()
    var calls = len(r.fake.calls())
    var bad: List[String] = ["", "a b", "a/b", "../x"]
    for text in bad:
        assert_equal(r.provider.release(HostRef(text)), Released.Refused(Claim.Foreign), text)
        assert_equal(r.provider.observe(HostRef(text)), Observed.Unknown(), text)
    assert_equal(len(r.fake.calls()), calls)


def test_the_sweep_through_the_provider_reports_orphans_suspects_and_the_ending() raises:
    """The provider's sweep names the working instance nobody booked as an
    orphan, the terminating and preempted as ending, the half-marked as a
    suspect, leaves a terminated, a foreign and a booked one out, terminates
    nothing, and a failed list is an error."""
    var r = _launched()
    _ = r.provider.acquire(ask("b"))
    r.clock.advance_ns(INTERVAL_MS * _MS)
    _ = r.provider.acquire(ask("c"))
    r.clock.advance_ns(INTERVAL_MS * _MS)
    _ = r.provider.acquire(ask("d"))
    r.fake.set_status(id("fake0003"), HostStatus.Preempted())
    r.fake.set_status(id("fake0004"), HostStatus.Terminated())
    r.fake.add_instance(row("theirs", Optional[String]("box"), HostStatus.Active(), List[Tag]()))
    var half = List[Tag]()
    half.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    r.fake.add_instance(row("half", Optional[String]("box"), HostStatus.Active(), half.copy()))
    r.fake.add_instance(row("half-done", Optional[String]("box"), HostStatus.Terminated(), half^))
    r.fake.set_status(id("fake0002"), HostStatus.Terminating())
    var booked = List[AcquireId]()
    booked.append(AcquireId.new("a"))
    var found = r.provider.sweep(booked)
    assert_equal(len(found.orphans), 0)
    assert_true(_same(_ids(found.ending), ["fake0002", "fake0003"]))
    assert_true(_same(_ids(found.suspects), ["half"]))
    var nobody = r.provider.sweep(List[AcquireId]())
    assert_true(_same(_ids(nobody.orphans), ["fake0001"]))
    assert_equal(r.fake.count(Call.Terminate), 0)
    r.fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    var failed = False
    try:
        _ = r.provider.sweep(List[AcquireId]())
    except:
        failed = True
    assert_true(failed)


def _claim_of(name: Optional[String], tags: List[Tag]) raises -> Claim:
    """What the provider makes of an instance with these marks: a release is
    refused with the claim, or terminates what is ours (`{own}` in the name is
    the name the provider gave acquire `x`)."""
    var r = rig(live(3))
    _ = r.provider.acquire(ask("x"))
    var edited = r.fake.instances()[0].copy()
    var own = edited.name.value()
    if name:
        edited.name = Optional[String](name.value().replace("{own}", own))
    else:
        edited.name = Optional[String]()
    edited.tags = tags.copy()
    r.fake.replace_instance(id("fake0001"), edited^)
    var released = r.provider.release(host("fake0001"))
    if released.is_refused():
        return released.claim
    assert_true(released == Released.Terminating(HostStatus.Terminating()), String(released))
    return Claim.Ours


def _ours() -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    tags.append(tag(String(ACQUIRE_TAG), "x"))
    return tags^


def _scheduler_only(scheduler: String) -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag(String(SCHEDULER_TAG), scheduler))
    return tags^


def _acquire_only() -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag(String(ACQUIRE_TAG), "x"))
    return tags^


def _other_scheduler() -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag(String(SCHEDULER_TAG), "sched-two"))
    tags.append(tag(String(ACQUIRE_TAG), "x"))
    return tags^


def test_an_instance_is_ours_only_with_the_scheduler_tag_an_acquire_tag_and_the_name_prefix() raises:
    """A release terminates an instance with all three marks and refuses every
    other: with some marks it is a `Suspect` (no name, a renamed one, no
    acquire tag, no scheduler tag, no tags, the scheduler tag alone, the
    acquire tag alone, another scheduler's tag with our name), with none (or
    another scheduler's tags and name) it is `Foreign`."""
    var own = Optional[String]("{own}")
    assert_true(_claim_of(own, _ours()) == Claim.Ours, "all three")
    assert_true(_claim_of(Optional[String](), _ours()) == Claim.Suspect, "no name")
    assert_true(_claim_of(Optional[String]("renamed"), _ours()) == Claim.Suspect, "renamed")
    assert_true(_claim_of(own, _scheduler_only(SCHEDULER)) == Claim.Suspect, "no acquire tag")
    assert_true(_claim_of(own, _acquire_only()) == Claim.Suspect, "no scheduler tag")
    assert_true(_claim_of(own, List[Tag]()) == Claim.Suspect, "no tags, our name")
    assert_true(
        _claim_of(Optional[String]("renamed"), _scheduler_only(SCHEDULER)) == Claim.Suspect, "scheduler tag only"
    )
    assert_true(_claim_of(Optional[String]("renamed"), _acquire_only()) == Claim.Suspect, "acquire tag only")
    assert_true(_claim_of(own, _other_scheduler()) == Claim.Suspect, "another scheduler's tag, our name")
    assert_true(
        _claim_of(Optional[String]("js-ffffffffffff-000000000000"), _other_scheduler()) == Claim.Foreign,
        "another scheduler's tags and name",
    )
    assert_true(_claim_of(Optional[String]("someone"), List[Tag]()) == Claim.Foreign, "nothing")
    assert_true(_claim_of(Optional[String](), List[Tag]()) == Claim.Foreign, "no name, no tags")


def test_releasing_through_the_provider_terminates_ours_and_records_it() raises:
    """A release of ours answers what the read back showed, makes one terminate
    and two reads by id, and the records stop supplying the instance."""
    var r = _launched()
    assert_equal(r.provider.capacity().supplied, 1)
    assert_equal(r.provider.release(host("fake0001")), Released.Terminating(HostStatus.Terminating()))
    assert_equal(r.fake.count(Call.Terminate), 1)
    assert_equal(r.fake.count(Call.GetInstance), 2)
    assert_equal(r.provider.capacity().supplied, 0)


def main() raises:
    test_is_gone_is_only_a_trusted_404_on_a_read_by_id()
    test_unresolved_names_the_launches_that_got_no_answer()
    test_list_returns_ours_with_their_states_and_an_error_is_not_an_empty_list()
    test_observe_reads_by_id_and_updates_the_records()
    test_a_reference_that_is_no_instance_id_is_unknown_to_observe_and_foreign_to_release()
    test_the_sweep_through_the_provider_reports_orphans_suspects_and_the_ending()
    test_an_instance_is_ours_only_with_the_scheduler_tag_an_acquire_tag_and_the_name_prefix()
    test_releasing_through_the_provider_terminates_ours_and_records_it()
    print("test_release: PASS")
