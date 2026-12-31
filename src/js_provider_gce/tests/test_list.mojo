# =============================================================================
# test_list.mojo: what a list returns, and what it tells the provider's records.
#
# The port of the six tests of crates/js-provider-gce/tests/offline/list.rs,
# by name. The Rust `Spy` (a project that writes down every list filter it is
# asked for and can answer the same next-page token for ever) is an `Edited`
# project of js_provider_gce/testing.mojo: `Edits.next_token` makes every list
# page name one next page, and `EditedRig.filters()` returns the list filters
# the project was asked for, oldest first. The rig is described in
# test_acquire.mojo; `rig_edited(account, edits, config) -> EditedRig`.
#
# The provider's `list() raises ProviderError -> List[Held]`; the error is a
# `ProviderError` whose `message` is the words below: `the answer is not
# complete` for a page that cannot be had, a scope the cloud could not reach and
# a next-page token the cloud answers again for ever; `cannot talk to the cloud:
# reset` for a call that fails outright.
#
# Catches: a list that takes in another scheduler's machine or drops the
# suspect from the count, a filter that selects more or less than this
# scheduler's instances, a walk that stops at the first page or never ends, a
# list that answers what it has read when a page is missing, a count that falls
# when a read lags (which would let the cap be passed), a list that keeps a
# stale record over what the project says, and a list that trusts the cloud's
# filter instead of the marks.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Capacity, Held, HostStatus, ProviderError

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.identity import GoogleIdentityVerifier, IdentityVerifier
from js_provider_gce.launch import InstanceStatus, Label, ListFilter
from js_provider_gce.testing import (
    PROJECT,
    SCHEDULER,
    ZONE,
    Account,
    EditedRig,
    Edits,
    Rig,
    ask,
    host,
    label,
    live,
    marks,
    name_of,
    ours,
    rig,
    rig_edited,
    row,
    stranger,
)


def _accepted(answer: Acquired) raises -> Held:
    assert_true(answer.is_accepted(), "not accepted: " + String(answer))
    return answer.held.value().copy()


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _list_error[V: IdentityVerifier](r: Rig[V]) -> Optional[String]:
    """The words of the error a list fails with, or none when it works."""
    try:
        _ = r.provider.list()
    except e:
        return Optional[String](e.message)
    return Optional[String]()


def _edited_error(r: EditedRig) -> Optional[String]:
    try:
        _ = r.provider.list()
    except e:
        return Optional[String](e.message)
    return Optional[String]()


def _filter_is(found: ListFilter, page_token: Optional[String]) raises -> Bool:
    """Whether `found` is the filter a list of this scheduler's instances
    sends: the project, the scheduler label and nothing else, from the page
    `page_token`."""
    if found.project.as_str() != PROJECT:
        return False
    if len(found.labels) != 1 or found.labels[0] != label("js-scheduler", SCHEDULER):
        return False
    if Bool(found.page_token) != Bool(page_token):
        return False
    return not page_token or found.page_token.value() == page_token.value()


def test_a_list_holds_the_machines_this_scheduler_launched() raises:
    """A list holds the instances this scheduler launched that are not
    terminated, each with its acquire id, name, machine type, zone and status,
    in the order the cloud gave them; instances of another scheduler, instances
    with no marks, instances with only some of ours and terminated instances are
    not in it; and the provider counts what it holds (a terminated one not) and
    the suspect, which it does not list. It catches a list that takes in another
    scheduler's machine or drops the suspect from the count."""
    var r = rig(live(5))
    var first = _accepted(r.provider.acquire(ask("a1")))
    r.fake.add_instance(ours(stranger(1), InstanceStatus.Running(), "a2"))
    r.fake.add_instance(ours(stranger(2), InstanceStatus.Terminated(), "a3"))
    r.fake.add_instance(
        row(stranger(3), InstanceStatus.Running(), name_of("sched-two", "a4"), marks("sched-two", "a4"))
    )
    var half = List[Label]()
    half.append(label("js-scheduler", SCHEDULER))
    r.fake.add_instance(row(stranger(4), InstanceStatus.Running(), "plain-vm", half^))
    var listed = r.provider.list()
    assert_equal(len(listed), 2)
    assert_equal(
        listed[0],
        Held(
            id=first.id.copy(),
            acquire="a1",
            name=Optional[String](name_of(SCHEDULER, "a1")),
            offer="q9-standard-2",
            zone=Optional[String](ZONE),
            status=HostStatus.Booting(),
            ends_unix_seconds=Optional[UInt64](),
        ),
    )
    assert_equal(
        listed[1],
        Held(
            id=host(stranger(1)),
            acquire="a2",
            name=Optional[String](name_of(SCHEDULER, "a2")),
            offer="q9-standard-2",
            zone=Optional[String](ZONE),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        ),
    )
    assert_equal(r.provider.capacity(), _capacity(2, 2))


def test_a_list_asks_for_the_scheduler_label_and_walks_every_page() raises:
    """A list asks for the instances of the configured project that carry the
    scheduler label and no other label, and a list over several pages sends that
    same filter with each page's token in turn, starts with none, returns every
    instance of every page that is not terminated, and stops at the page that
    names no next one. It catches a filter that selects more or less than this
    scheduler's instances, and a walk that stops at the first page."""
    var account = Account()
    var r = rig_edited(account, Edits(), live(9))
    var statuses = List[InstanceStatus]()
    statuses.append(InstanceStatus.Running())
    statuses.append(InstanceStatus.Running())
    statuses.append(InstanceStatus.Terminated())
    statuses.append(InstanceStatus.Staging())
    statuses.append(InstanceStatus.Running())
    for n in range(len(statuses)):
        account.fake.add_instance(ours(stranger(n + 1), statuses[n].copy(), "a" + String(n + 1)))
    account.fake.paginate(2)
    var listed = r.provider.list()
    var want: List[Int] = [1, 2, 4, 5]
    assert_equal(len(listed), len(want))
    for i in range(len(want)):
        assert_equal(listed[i].id.as_str(), host(stranger(want[i])).as_str())
    var filters = r.filters()
    assert_equal(len(filters), 3)
    assert_true(_filter_is(filters[0], Optional[String]()))
    assert_true(_filter_is(filters[1], Optional[String]("page-2")))
    assert_true(_filter_is(filters[2], Optional[String]("page-4")))


def test_a_page_failure_in_list_is_an_error() raises:
    """A list whose walk fails is an error and not a shorter list, with the
    words of the failure, whichever way it fails (a page that cannot be had, a
    scope the cloud could not reach, a call that fails outright, a next-page
    token the cloud answers again for ever), and none of those changes what the
    provider counts. It catches a list that answers what it has read when a page
    is missing, and a walk that never ends."""
    var r = rig(live(5))
    var acquires: List[String] = ["a1", "a2", "a3"]
    for acquire in acquires:
        _ = _accepted(r.provider.acquire(ask(acquire)))
    r.fake.paginate(1)
    r.fake.fail_page(2)
    assert_equal(_list_error(r).value(), "the answer is not complete")
    assert_equal(len(r.provider.list()), 3)

    r.fake.answer_unreachable_once()
    assert_equal(_list_error(r).value(), "the answer is not complete")
    assert_equal(len(r.provider.list()), 3)

    r.fake.fail_next(Method.ListInstances, ApiError.Transport("reset"))
    assert_equal(_list_error(r).value(), "cannot talk to the cloud: reset")
    assert_equal(len(r.provider.list()), 3)
    assert_equal(r.provider.capacity().supplied, UInt32(3))

    var account = Account()
    var edits = Edits()
    edits.next_token = Optional[String]("again")
    var repeating = rig_edited(account, edits, live(5))
    account.fake.add_instance(ours(stranger(1), InstanceStatus.Running(), "a1"))
    assert_equal(_edited_error(repeating).value(), "the answer is not complete")
    assert_equal(repeating.provider.capacity().supplied, UInt32(0))


def test_a_list_that_lags_a_launch_does_not_drop_it() raises:
    """A list which does not show a machine this provider launched yet (a read
    right after a write can lag it) does not drop it from the count, a list
    which shows it is believed from then on, and a list that no longer shows it
    drops it. It catches a count that falls when a read lags, which would let
    the cap be passed."""
    var r = rig(live(2))
    var held = _accepted(r.provider.acquire(ask("a1")))
    var shown = r.fake.instances()[0].copy()
    r.fake.remove_instance(shown.id)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity(), _capacity(1, 1))
    r.fake.add_instance(shown.copy())
    assert_equal(len(r.provider.list()), 1)
    r.fake.remove_instance(shown.id)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    assert_true(held.id == shown.host_ref())


def test_a_list_replaces_what_the_provider_held() raises:
    """A list believes the instances it shows over what the provider held: a
    machine listed terminated is not supplied or counted, and one of ours listed
    again as a suspect (its name and acquire label gone) is counted once, as a
    suspect. It catches a list that keeps a stale record over what the project
    says."""
    var r = rig(live(3))
    var held = _accepted(r.provider.acquire(ask("a1")))
    var machine = r.fake.instances()[0].copy()
    r.fake.set_status(machine.id, InstanceStatus.Terminated())
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _capacity(0, 3))

    var second = _accepted(r.provider.acquire(ask("a2")))
    assert_equal(r.provider.capacity().supplied, UInt32(1))
    var twin = r.fake.instances()[1].copy()
    r.fake.remove_instance(twin.id)
    var only_scheduler = List[Label]()
    only_scheduler.append(label("js-scheduler", SCHEDULER))
    twin.labels = only_scheduler^
    r.fake.add_instance(twin^)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity(), _capacity(0, 2))
    assert_true(held.id != second.id)


def test_a_list_ignores_instances_the_cloud_returns_that_are_not_ours() raises:
    """A cloud which answers instances whatever labels were asked for does not
    make a stranger's instance ours: the list holds only ours, and the strangers
    are not counted. It catches a list that trusts the cloud's filter instead of
    the marks."""
    var r = rig(live(2))
    _ = _accepted(r.provider.acquire(ask("a1")))
    r.account.ignore_label_filters()
    r.fake.add_instance(row(stranger(1), InstanceStatus.Running(), "plain-vm", List[Label]()))
    r.fake.add_instance(
        row(stranger(2), InstanceStatus.Running(), name_of("sched-two", "a9"), marks("sched-two", "a9"))
    )
    var listed = r.provider.list()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].acquire, "a1")
    assert_equal(Int(r.provider.capacity().can_add.value()), 1)
    assert_true(r.provider.acquire(ask("a1")).is_accepted())


def main() raises:
    test_a_list_holds_the_machines_this_scheduler_launched()
    test_a_list_asks_for_the_scheduler_label_and_walks_every_page()
    test_a_page_failure_in_list_is_an_error()
    test_a_list_that_lags_a_launch_does_not_drop_it()
    test_a_list_replaces_what_the_provider_held()
    test_a_list_ignores_instances_the_cloud_returns_that_are_not_ours()
    print("test_list: PASS")
