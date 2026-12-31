# =============================================================================
# test_lagging.mojo: a provider over an API whose list lags its writes and
# whose terminate answer can name the wrong id.
#
# The port of crates/js-provider-lambdalabs/tests/offline/lagging.rs, all
# sixteen tests by name. The Rust `Lagging` is an API of the test that wraps the
# in-memory account; here it is `_Lagging`, a `LambdaApi` of this file over a
# `FakeLambda`, with its two switches (`hide`: the list answers no row;
# `terminate_names`: the terminate answers another id and does nothing) in a
# shared cell so that the test keeps a handle on what the provider holds.
# Time moves only by `ManualClock.advance_ns`. The Rust `update_instance` edits
# are written as a read of the row from `FakeLambda.instances()` (which logs no
# call) and a `FakeLambda.replace_instance` of the edited row.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Held, HostStatus, Reason, Released

from js_provider_lambdalabs import (
    Architecture,
    ApiError,
    Call,
    ErrorCode,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    LambdaApi,
    Tag,
)
from js_provider_lambdalabs.model import FirewallRuleset, LaunchRequest, SshKey
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.provider import LambdaProvider
from js_provider_lambdalabs.rig import INTERVAL_MS, TABLE, ask, host, id, live, offer

comptime _MS: UInt64 = 1_000_000
comptime _HOLD_MS: UInt64 = 600_000


struct _Switches(Movable):
    var hide: Bool
    var terminate_names: Optional[InstanceId]

    def __init__(out self):
        self.hide = False
        self.terminate_names = None


struct _Lagging(LambdaApi, Copyable, Movable):
    """The fake account behind a list that can hide every row, and a terminate
    that can name another id and do nothing."""

    var fake: FakeLambda
    var _switches: ArcPointer[_Switches]

    def __init__(out self, var fake: FakeLambda):
        self.fake = fake^
        self._switches = ArcPointer[_Switches](_Switches())

    def hide(self, on: Bool):
        self._switches[].hide = on

    def name_on_terminate(self, id: InstanceId):
        self._switches[].terminate_names = Optional[InstanceId](id.copy())

    def read_instances(self) raises ApiError -> List[Instance]:
        return self.list_instances()

    def read_instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        return self.instance_types()

    def instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        return self.fake.instance_types()

    def list_instances(self) raises ApiError -> List[Instance]:
        var rows = self.fake.list_instances()
        if self._switches[].hide:
            return List[Instance]()
        return rows^

    def get_instance(self, id: InstanceId) raises ApiError -> Instance:
        return self.fake.get_instance(id)

    def launch(self, request: LaunchRequest) raises ApiError -> List[InstanceId]:
        return self.fake.launch(request)

    def terminate(self, id: InstanceId) raises ApiError -> List[InstanceId]:
        if self._switches[].terminate_names:
            var named = List[InstanceId]()
            named.append(self._switches[].terminate_names.value().copy())
            return named^
        return self.fake.terminate(id)

    def list_firewall_rulesets(self) raises ApiError -> List[FirewallRuleset]:
        return self.fake.list_firewall_rulesets()

    def create_firewall_ruleset(self, region: String, name: String) raises ApiError -> FirewallRuleset:
        return self.fake.create_firewall_ruleset(region, name)

    def list_ssh_keys(self) raises ApiError -> List[SshKey]:
        return self.fake.list_ssh_keys()

    def create_ssh_key(self, name: String) raises ApiError -> SshKey:
        return self.fake.create_ssh_key(name)


struct _Rig(Movable):
    var api: _Lagging
    var clock: ManualClock
    var provider: LambdaProvider[_Lagging, ManualClock]

    def __init__(out self, max_machines: Int) raises:
        var fake = FakeLambda()
        var offers = List[InstanceTypeOffer]()
        offers.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), ["region-a"]))
        fake.set_offers(offers^)
        var api = _Lagging(fake^)
        var clock = ManualClock()
        self.provider = LambdaProvider[_Lagging, ManualClock].new(
            api.copy(), clock.copy(), OptionTable.parse(TABLE), live(max_machines)
        )
        self.api = api^
        self.clock = clock^

    def advance_ms(self, ms: UInt64):
        self.clock.advance_ns(ms * _MS)


def _hidden(max_machines: Int) raises -> _Rig:
    """A rig whose list hides every row from before the first launch."""
    var r = _Rig(max_machines)
    r.api.hide(True)
    return r^


def _accepted(answer: Acquired) raises -> Held:
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().copy()


def _refused_at(r: _Rig, held: Int, max_machines: Int) raises:
    var answer = r.provider.acquire(ask("b"))
    assert_true(answer.is_refused(), "launched past the cap: " + String(answer))
    assert_true(answer.refusal.value().reason == Reason.AtMaxMachines(held, max_machines))


def _row(r: _Rig, text: String) raises -> Instance:
    for row in r.api.fake.instances():
        if row.id == id(text):
            return row.copy()
    raise Error("no row " + text)


def test_a_retry_after_a_lost_launch_answer_does_not_launch_again_while_the_list_lags() raises:
    """A launch that landed with its answer lost, while the list shows nothing:
    a retry after the interval is `Deferred` for what is left of the hold, not a
    second launch; once the list catches up the retry finds the instance."""
    var r = _Rig(5)
    r.api.hide(True)
    r.api.fake.lose_response(Call.Launch, ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    assert_equal(r.api.fake.launched(), 1)
    r.advance_ms(INTERVAL_MS)
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(_HOLD_MS - INTERVAL_MS))
    assert_equal(r.api.fake.launched(), 1)
    assert_equal(r.api.fake.count(Call.Launch), 1)
    r.api.hide(False)
    assert_true(_accepted(r.provider.acquire(ask("a"))).id == host("fake0001"))
    assert_equal(r.api.fake.launched(), 1)


def test_an_unresolved_launch_of_another_acquire_still_counts_toward_max_machines() raises:
    """With one slot and a lost launch the list hides, another acquire is
    refused and nothing more is launched."""
    var r = _Rig(1)
    r.api.hide(True)
    r.api.fake.lose_response(Call.Launch, ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    r.advance_ms(INTERVAL_MS)
    assert_true(r.provider.acquire(ask("b")).is_refused())
    assert_equal(r.api.fake.launched(), 1)


def test_a_terminate_answer_naming_another_id_is_not_a_confirmation() raises:
    """A terminate whose answer lists a different id, with the read-back still
    showing the instance booting, is `Released.Unknown` and the instance is
    untouched."""
    var r = _Rig(5)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.name_on_terminate(id("other0001"))
    assert_equal(r.provider.release(host("fake0001")), Released.Unknown())
    assert_true(r.api.fake.instances()[0].status == HostStatus.Booting())


def test_an_extra_whose_read_is_a_404_right_after_launch_is_reported_unconfirmed() raises:
    """When an answer names two instances and the read of the extra by id is a
    404, the extra is reported `Released.Unknown` and nothing was terminated, so
    a sweep still sees it."""
    var r = _Rig(5)
    r.api.fake.launch_creates(2)
    r.api.fake.fail_next(Call.GetInstance, ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]()))
    var answer = r.provider.acquire(ask("a"))
    assert_true(answer.is_accepted())
    assert_equal(len(answer.extras), 1)
    assert_equal(answer.extras[0].released, Released.Unknown())
    assert_equal(r.api.fake.count(Call.Terminate), 0)


def test_an_answered_launch_the_list_hides_counts_toward_max_machines() raises:
    """An accepted launch the list never shows is counted at every later try
    for as long as the hold lasts: the cap refuses with held 1 of 1 and only
    one instance exists."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    for _ in range(3):
        r.advance_ms(INTERVAL_MS)
        _refused_at(r, 1, 1)
    assert_equal(r.api.fake.launched(), 1)


def test_a_retry_of_an_answered_acquire_gets_the_first_instance_and_launches_nothing() raises:
    """A retry of an acquire whose launch was answered but is hidden by the list
    gets the same held machine and no extras, and sends no launch."""
    var r = _hidden(5)
    var first = _accepted(r.provider.acquire(ask("a")))
    r.advance_ms(INTERVAL_MS)
    var again = r.provider.acquire(ask("a"))
    assert_true(again.is_accepted())
    assert_true(again.held.value() == first)
    assert_true(again.held.value().id == host("fake0001"))
    assert_equal(len(again.extras), 0)
    assert_equal(r.api.fake.launched(), 1)
    assert_equal(r.api.fake.count(Call.Launch), 1)


def test_once_the_list_shows_the_instance_the_count_comes_from_the_list() raises:
    """When the list shows the instance the answered launch and the row are one
    machine, not two; with the instance removed and the list hidden again
    nothing is counted and the next acquire launches."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.hide(False)
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 1, 1)
    r.api.fake.remove_instance(id("fake0001"))
    r.api.hide(True)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    assert_equal(r.api.fake.launched(), 2)


def test_at_the_end_of_the_hold_a_found_instance_still_counts_and_the_cap_refuses() raises:
    """One second inside the hold nothing is read by id and the launch counts;
    when the hold ends the instance is read by id, found, and still counted."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.advance_ms(_HOLD_MS - 1_000)
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 0)
    r.advance_ms(1_000)
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 1)
    assert_equal(r.api.fake.launched(), 1)


def test_a_probe_that_finds_the_instance_is_repeated_once_per_hold_not_per_tick() raises:
    """After the hold ends the probe by id is made once, not at each of five
    later ticks, and made again a hold after."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.advance_ms(_HOLD_MS)
    _refused_at(r, 1, 1)
    for _ in range(5):
        r.advance_ms(INTERVAL_MS)
        _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 1)
    r.advance_ms(_HOLD_MS)
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 2)


def test_a_probe_that_fails_keeps_the_instance_counted_and_is_retried_after_a_hold() raises:
    """A failed probe leaves the instance counted, is not repeated at the next
    tick, and is made again a hold later."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.fake.fail_next(Call.GetInstance, ApiError.Transport("reset"))
    r.advance_ms(_HOLD_MS)
    _refused_at(r, 1, 1)
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 1)
    r.advance_ms(_HOLD_MS)
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.count(Call.GetInstance), 2)


def test_a_404_while_the_list_cannot_be_read_is_not_trusted_and_the_instance_stays_counted() raises:
    """A 404 on the probe is not believed when the check that the list works
    fails: the instance stays counted and nothing more is launched."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.fake.remove_instance(id("fake0001"))
    r.advance_ms(_HOLD_MS)
    r.api.fake.pass_next(Call.ListInstances)
    r.api.fake.fail_next(Call.ListInstances, ApiError.Transport("reset"))
    _refused_at(r, 1, 1)
    assert_equal(r.api.fake.launched(), 1)


def test_a_trusted_404_at_the_end_of_the_hold_drops_the_instance_and_frees_the_cap() raises:
    """A 404 on the probe when the list works drops the instance and frees the
    slot: the next acquire launches."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.fake.remove_instance(id("fake0001"))
    r.advance_ms(_HOLD_MS)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    assert_equal(r.api.fake.launched(), 2)


def test_a_probe_that_finds_the_instance_terminated_drops_it() raises:
    """A probe that reads the instance terminated drops it from the count and
    the next acquire launches."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    r.api.fake.set_status(id("fake0001"), HostStatus.Terminated())
    r.advance_ms(_HOLD_MS)
    assert_true(r.provider.acquire(ask("b")).is_accepted())


def test_a_listed_row_without_our_marks_does_not_end_the_count() raises:
    """A row the list shows stripped of tags and name does not end the count of
    the answered launch; once the marks are back the count comes from the list,
    and when the row is removed and the list hidden the cap is free."""
    var r = _hidden(1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    var original = _row(r, "fake0001")
    var stripped = original.copy()
    stripped.tags = List[Tag]()
    stripped.name = Optional[String]()
    r.api.fake.replace_instance(id("fake0001"), stripped^)
    r.api.hide(False)
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 1, 1)
    r.api.fake.replace_instance(id("fake0001"), original^)
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 1, 1)
    r.api.fake.remove_instance(id("fake0001"))
    r.api.hide(True)
    assert_true(r.provider.acquire(ask("b")).is_accepted())


def test_an_unlisted_answered_instance_and_a_listed_one_of_another_acquire_both_count() raises:
    """An answered launch shown stripped of its marks and a listed row of ours
    for another acquire both count: held 2 of 2."""
    var r = _hidden(2)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    var other = _row(r, "fake0001")
    var stripped = other.copy()
    stripped.tags = List[Tag]()
    stripped.name = Optional[String]()
    r.api.fake.replace_instance(id("fake0001"), stripped^)
    other.id = id("fake0099")
    r.api.fake.add_instance(other^)
    r.api.hide(False)
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 2, 2)


def test_every_id_a_multi_instance_launch_returns_counts_and_a_retry_gets_the_first() raises:
    """A launch answered with two ids keeps the first, releases the extra,
    counts both against the cap, answers a retry with the first and no extras
    without a second launch, and still counts both when the hold ends."""
    var r = _hidden(2)
    r.api.fake.launch_creates(2)
    var answer = r.provider.acquire(ask("a"))
    assert_true(answer.is_accepted())
    assert_true(answer.held.value().id == host("fake0001"))
    assert_equal(len(answer.extras), 1)
    assert_true(answer.extras[0].id == host("fake0002"))
    r.advance_ms(INTERVAL_MS)
    _refused_at(r, 2, 2)
    var again = r.provider.acquire(ask("a"))
    assert_true(again.is_accepted())
    assert_true(again.held.value().id == host("fake0001"))
    assert_equal(len(again.extras), 0)
    assert_equal(r.api.fake.count(Call.Launch), 1)
    r.advance_ms(_HOLD_MS)
    _refused_at(r, 2, 2)


def main() raises:
    test_a_retry_after_a_lost_launch_answer_does_not_launch_again_while_the_list_lags()
    test_an_unresolved_launch_of_another_acquire_still_counts_toward_max_machines()
    test_a_terminate_answer_naming_another_id_is_not_a_confirmation()
    test_an_extra_whose_read_is_a_404_right_after_launch_is_reported_unconfirmed()
    test_an_answered_launch_the_list_hides_counts_toward_max_machines()
    test_a_retry_of_an_answered_acquire_gets_the_first_instance_and_launches_nothing()
    test_once_the_list_shows_the_instance_the_count_comes_from_the_list()
    test_at_the_end_of_the_hold_a_found_instance_still_counts_and_the_cap_refuses()
    test_a_probe_that_finds_the_instance_is_repeated_once_per_hold_not_per_tick()
    test_a_probe_that_fails_keeps_the_instance_counted_and_is_retried_after_a_hold()
    test_a_404_while_the_list_cannot_be_read_is_not_trusted_and_the_instance_stays_counted()
    test_a_trusted_404_at_the_end_of_the_hold_drops_the_instance_and_frees_the_cap()
    test_a_probe_that_finds_the_instance_terminated_drops_it()
    test_a_listed_row_without_our_marks_does_not_end_the_count()
    test_an_unlisted_answered_instance_and_a_listed_one_of_another_acquire_both_count()
    test_every_id_a_multi_instance_launch_returns_counts_and_a_retry_gets_the_first()
    print("test_lagging: PASS")
