# =============================================================================
# test_acquire_gates.mojo: the guards in front of a launch and what each answer
# of the API becomes, on a provider over the in-memory account.
#
# The port of the first tests of crates/js-provider-lambdalabs/tests/offline/
# acquire.rs (a_new_provider_is_disabled_and_asks_the_api_nothing ... a_lifetime_
# on_the_request_changes_nothing_sent_to_lambda) and of two tests of
# tests/offline/own.rs that go through the provider (the_name_is_a_prefix_per_
# scheduler_and_a_hash_per_acquire, a_host_name_without_this_schedulers_prefix_
# is_refused_and_nothing_is_launched), with the provider's use of the labels of
# a request (the Rust own.rs `launched_with`) and the default launch interval of
# tests/offline/config.rs. The rest of acquire.rs is test_acquire_guard.mojo.
#
# The rig is js_provider_lambdalabs.rig: `Rig` holds the `FakeLambda`, the
# `ManualClock` (nanoseconds; the tests move it with `advance_ns`) and the
# `LambdaProvider` over them. `Acquired.Deferred` holds its wait in
# milliseconds (rounded up from the nanoseconds the clock counts).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    Acquired,
    BootPayload,
    HostStatus,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
)

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    POOL_TAG,
    SCHEDULER_TAG,
    ApiError,
    Call,
    ErrorCode,
    Tag,
)
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.own import LabelError
from js_provider_lambdalabs.provider import PAYLOAD_LIMIT
from js_provider_lambdalabs.rig import (
    INTERVAL_MS,
    SCHEDULER,
    Rig,
    ask,
    ask_as,
    candidate,
    config,
    live,
    rig,
)

comptime _MS: UInt64 = 1_000_000
comptime _HOLD_MS: UInt64 = 600_000


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _at_max(held: Int, max_machines: Int) -> Acquired:
    return _refused(RefusalCode.Denied, Reason.AtMaxMachines(held, max_machines))


def _api(status: Int, var code: ErrorCode) -> ApiError:
    return ApiError.Api(status, code^, Optional[String]())


def _held_id(answer: Acquired) raises -> String:
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().id.as_str()


def _advance_ms(r: Rig, ms: UInt64):
    r.clock.advance_ns(ms * _MS)


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_a_new_provider_is_disabled_and_asks_the_api_nothing() raises:
    """A provider made from a default configuration refuses every acquire as
    `Denied`/`Disabled` and makes no call."""
    var r = rig(config(5))
    assert_equal(r.provider.acquire(ask("a")), _refused(RefusalCode.Denied, Reason.Disabled()))
    assert_equal(len(r.fake.calls()), 0)


def test_enabled_but_in_dry_run_it_builds_the_launch_and_sends_nothing() raises:
    """An enabled provider in dry run answers `Denied`/`DryRun` again and again
    for the request it is asked, launches nothing and makes no call."""
    var r = rig(config(5).enable())
    for _ in range(2):
        assert_equal(r.provider.acquire(ask("a")), _refused(RefusalCode.Denied, Reason.DryRun()))
    assert_equal(r.fake.launched(), 0)
    assert_equal(len(r.fake.calls()), 0)


def test_live_but_not_enabled_sends_nothing() raises:
    """`live` alone does not turn a provider on: the answer is `Disabled` and
    no call is made."""
    var r = rig(config(5).live())
    assert_equal(r.provider.acquire(ask("a")), _refused(RefusalCode.Denied, Reason.Disabled()))
    assert_equal(len(r.fake.calls()), 0)


def test_the_same_request_that_dry_run_stops_launches_once_when_live() raises:
    """A live and enabled provider launches the request one instance: the held
    machine names the acquire, is booting, is of the offer's type in the
    offer's zone, and is the instance the account stores under that name."""
    var r = rig(live(5))
    var answer = r.provider.acquire(ask("a"))
    assert_equal(r.fake.launched(), 1)
    assert_equal(r.fake.count(Call.Launch), 1)
    assert_true(answer.is_accepted())
    assert_equal(len(answer.extras), 0)
    var held = answer.held.value().copy()
    assert_equal(held.acquire, "a")
    assert_true(held.status == HostStatus.Booting())
    assert_equal(held.offer, "gpu_1x_h100_sxm5")
    assert_equal(held.zone.value(), "region-a")
    var stored = r.fake.instances()[0].copy()
    assert_true(stored.id.host_ref() == held.id)
    assert_equal(stored.name.value(), held.name.value())


def test_a_type_outside_the_option_table_is_refused_without_a_call() raises:
    """An offer whose type is not on the allow list is `Shape`/`NotAllowed`
    and the account is asked nothing."""
    var r = rig(live(5))
    var request = ask("a")
    request.offer.id = "gpu_2x_other"
    assert_equal(r.provider.acquire(request), _refused(RefusalCode.Shape, Reason.NotAllowed()))
    assert_equal(len(r.fake.calls()), 0)


def test_an_offer_with_no_zone_is_refused_without_a_call() raises:
    """An offer with no zone is `Shape`/`NotAllowed` and no call is made."""
    var r = rig(live(5))
    var request = ask("a")
    request.offer.zone = Optional[String]()
    assert_equal(r.provider.acquire(request), _refused(RefusalCode.Shape, Reason.NotAllowed()))
    assert_equal(len(r.fake.calls()), 0)


def test_a_payload_over_the_limit_is_refused_before_any_call_and_one_at_the_limit_is_launched() raises:
    """A payload one byte past the limit is `Shape`/`PayloadTooLarge` naming its
    size and the limit and never what it held, with no call; one of exactly
    the limit is launched and the account holds all of it as user data."""
    var r = rig(live(5))
    var limit = r.provider.payload_limit()
    assert_equal(limit, PAYLOAD_LIMIT)
    var request = ask("a")
    request.payload = BootPayload(_repeat("join-token-MARKER", limit // 17 + 1))
    var size = request.payload.byte_length()
    assert_true(size > limit)
    var answer = r.provider.acquire(request)
    assert_equal(answer, _refused(RefusalCode.Shape, Reason.PayloadTooLarge(size, limit)))
    assert_equal(String(answer).find("MARKER").or_else(-1), -1)
    assert_equal(len(r.fake.calls()), 0)
    request.payload = BootPayload(_repeat("x", limit))
    assert_equal(_held_id(r.provider.acquire(request)), "fake0001")
    assert_equal(r.fake.launches()[0].user_data().value().byte_length(), limit)


def test_acquiring_twice_with_one_id_launches_one_instance() raises:
    """The second acquire of one id answers the same machine and sends no
    second launch."""
    var r = rig(live(5))
    var first = r.provider.acquire(ask("a"))
    var second = r.provider.acquire(ask("a"))
    assert_equal(_held_id(first), _held_id(second))
    assert_equal(r.fake.launched(), 1)
    assert_equal(r.fake.count(Call.Launch), 1)


def test_a_launch_whose_answer_was_lost_is_unknown_and_the_retry_finds_the_instance() raises:
    """A launch that landed and whose answer was lost is `Unknown`; the retry
    finds the instance in the list, makes no second request and no second
    instance."""
    var r = rig(live(5))
    r.fake.lose_response(Call.Launch, ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    assert_equal(r.fake.launched(), 1)
    var again = r.provider.acquire(ask("a"))
    assert_equal(_held_id(again), "fake0001")
    assert_equal(r.fake.launched(), 1)
    assert_equal(r.fake.count(Call.Launch), 1)


def test_a_launch_with_no_answer_is_retried_only_once_the_hold_has_ended() raises:
    """A launch that failed unseen is `Unknown`; a retry is `Deferred` for the
    whole hold (600 s), then for what is left of it after the interval, and no
    second launch is sent until the hold is over; then the retry launches."""
    var r = rig(live(5))
    r.fake.fail_next(Call.Launch, ApiError.Transport("refused"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    assert_equal(r.fake.launched(), 0)
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(_HOLD_MS))
    _advance_ms(r, INTERVAL_MS)
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(_HOLD_MS - INTERVAL_MS))
    assert_equal(r.fake.count(Call.Launch), 1)
    _advance_ms(r, _HOLD_MS - INTERVAL_MS)
    assert_equal(_held_id(r.provider.acquire(ask("a"))), "fake0001")
    assert_equal(r.fake.launched(), 1)


def test_what_may_have_landed_is_unknown_and_never_a_refusal() raises:
    """Every error a launch could have landed behind (a transport failure, a
    malformed or incomplete answer, a throttle, a server error whatever code it
    carries, an upstream code, an unfamiliar code, a 404 or 429) is `Unknown`."""
    var errors = List[ApiError]()
    errors.append(ApiError.Transport("timed out"))
    errors.append(ApiError.Malformed("not json"))
    errors.append(ApiError.Incomplete())
    errors.append(ApiError.RateLimited(Optional[Int](3), Optional[String]()))
    errors.append(ApiError.RateLimited(Optional[Int](), Optional[String]()))
    errors.append(_api(500, ErrorCode.InternalError()))
    errors.append(_api(502, ErrorCode.Unparsed()))
    errors.append(_api(500, ErrorCode.InsufficientCapacity()))
    errors.append(_api(503, ErrorCode.QuotaExceeded()))
    errors.append(_api(503, ErrorCode.Provider("provider/internal-unavailable")))
    errors.append(_api(400, ErrorCode.Provider("provider/quota")))
    errors.append(_api(400, ErrorCode.InternalError()))
    errors.append(_api(400, ErrorCode.Other("something/new")))
    errors.append(_api(400, ErrorCode.Unparsed()))
    errors.append(_api(404, ErrorCode.NotFound()))
    errors.append(_api(429, ErrorCode.RateLimited()))
    for error in errors:
        var r = rig(live(5))
        r.fake.fail_next(Call.Launch, error.copy())
        assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown(), String(error))


def _definite(status: Int, var code: ErrorCode, want: RefusalCode) raises:
    var text = code.as_str()
    var r = rig(live(5))
    r.fake.fail_next(Call.Launch, _api(status, code^))
    assert_equal(r.provider.acquire(ask("a")), _refused(want, Reason.Api(text)), text)
    assert_equal(r.fake.launched(), 0)


def test_definite_refusals_map_to_their_constants() raises:
    """The nine definite refusals of the API become their constants with the
    code's own spelling as the reason: capacity, quota, shape for a bad
    request, a missing object and a file system in the wrong region, denied for
    a bad key, a forbidden call, an inactive account and an invalid address."""
    _definite(400, ErrorCode.InsufficientCapacity(), RefusalCode.Capacity)
    _definite(400, ErrorCode.QuotaExceeded(), RefusalCode.Quota)
    _definite(400, ErrorCode.InvalidParameters(), RefusalCode.Shape)
    _definite(404, ErrorCode.ObjectDoesNotExist(), RefusalCode.Shape)
    _definite(400, ErrorCode.FileSystemInWrongRegion(), RefusalCode.Shape)
    _definite(401, ErrorCode.InvalidApiKey(), RefusalCode.Denied)
    _definite(403, ErrorCode.Forbidden(), RefusalCode.Denied)
    _definite(403, ErrorCode.AccountInactive(), RefusalCode.Denied)
    _definite(403, ErrorCode.InvalidAddress(), RefusalCode.Denied)


def test_a_region_without_capacity_is_a_capacity_refusal_and_holds_no_slot() raises:
    """An offer of a region the account has no capacity in is refused by the
    account as `Capacity` with its code, and launches nothing, so the one slot
    is free for the next acquire."""
    var r = rig(live(1))
    var request = ask("a")
    request.offer = candidate("region-z")
    assert_equal(
        r.provider.acquire(request),
        _refused(RefusalCode.Capacity, Reason.Api(ErrorCode.InsufficientCapacity().as_str())),
    )
    _advance_ms(r, INTERVAL_MS)
    assert_equal(_held_id(r.provider.acquire(ask("b"))), "fake0001")


def test_a_launch_with_no_answer_holds_its_slot_until_a_list_shows_it_or_the_hold_ends() raises:
    """With one slot, a launch that got no answer is counted as held: the next
    acquire is refused at the maximum and sends no launch, until the hold of ten
    minutes is over and a list is trusted."""
    var r = rig(live(1))
    r.fake.fail_next(Call.Launch, ApiError.Transport("timed out"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    _advance_ms(r, INTERVAL_MS)
    assert_equal(r.provider.acquire(ask("b")), _at_max(1, 1))
    assert_equal(r.fake.count(Call.Launch), 1)
    _advance_ms(r, _HOLD_MS)
    assert_equal(_held_id(r.provider.acquire(ask("b"))), "fake0001")


def test_a_launch_that_landed_unseen_is_counted_once_not_twice() raises:
    """A launch that landed with its answer lost is settled by the list that
    shows it: the next acquire sees one machine held, not that one and a
    pending launch."""
    var r = rig(live(1))
    r.fake.lose_response(Call.Launch, ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    _advance_ms(r, INTERVAL_MS)
    assert_equal(r.provider.acquire(ask("b")), _at_max(1, 1))


def test_the_hold_length_is_configurable() raises:
    """With a hold of 30 s, a launch that got no answer holds its slot for 29 s
    (the next acquire is refused) and not a second longer (it is accepted)."""
    var r = rig(live(1).unknown_hold_ms(30_000))
    r.fake.fail_next(Call.Launch, ApiError.Transport("timed out"))
    assert_equal(r.provider.acquire(ask("a")), Acquired.Unknown())
    _advance_ms(r, 29_000)
    assert_true(r.provider.acquire(ask("b")).is_refused())
    _advance_ms(r, 1_000)
    assert_true(r.provider.acquire(ask("b")).is_accepted())


def test_a_lifetime_on_the_request_changes_nothing_sent_to_lambda() raises:
    """A request with a cloud lifetime launches exactly what the same request
    without one launches: the same calls and the same region, type, name, key,
    rulesets and user data, because Lambda has no run-duration limit and only
    carries the field."""
    var plain = rig(live(5))
    var bounded = rig(live(5))
    var with_lifetime = ask("a")
    with_lifetime.lifetime_ms = Optional[UInt64](UInt64(5 * 3600 * 1000))
    assert_equal(_held_id(plain.provider.acquire(ask("a"))), _held_id(bounded.provider.acquire(with_lifetime)))
    var left_calls = plain.fake.calls()
    var right_calls = bounded.fake.calls()
    assert_equal(len(left_calls), len(right_calls))
    for i in range(len(left_calls)):
        assert_true(left_calls[i] == right_calls[i])
    var left = plain.fake.launches()
    var right = bounded.fake.launches()
    assert_equal(len(left), 1)
    assert_equal(len(right), 1)
    assert_equal(String(left[0]), String(right[0]))
    var left_data = left[0].user_data()
    var right_data = right[0].user_data()
    assert_equal(Bool(left_data), Bool(right_data))
    if left_data:
        assert_equal(left_data.value(), right_data.value())


def test_the_name_is_a_prefix_per_scheduler_and_a_hash_per_acquire() raises:
    """A host name is `js-` and twelve characters per scheduler, then `-` and
    twelve per acquire: two acquires of one scheduler share the prefix and
    differ after it, two schedulers differ in the prefix and agree on the
    suffix of one acquire, and the instance carries the name the request
    gave it."""
    var one = rig(live(3))
    var two = rig(
        ElasticConfig.new(SchedulerId.new("sched-two"), "k", 3).enable().live().launch_interval_ms(INTERVAL_MS)
    )
    _ = one.provider.acquire(ask_as(SCHEDULER, "acq-1"))
    _advance_ms(one, INTERVAL_MS)
    _ = one.provider.acquire(ask_as(SCHEDULER, "acq-2"))
    _ = two.provider.acquire(ask_as("sched-two", "acq-1"))
    _advance_ms(two, INTERVAL_MS)
    _ = two.provider.acquire(ask_as("sched-two", "acq-2"))
    var a1 = one.fake.instances()[0].name.value()
    var a2 = one.fake.instances()[1].name.value()
    var b1 = two.fake.instances()[0].name.value()
    assert_true(a1.startswith("js-"))
    assert_equal(a1.byte_length(), 3 + 12 + 1 + 12)
    assert_equal(String(a1[byte=0:16]), String(a2[byte=0:16]))
    assert_true(String(a1[byte=16:]) != String(a2[byte=16:]))
    assert_true(String(a1[byte=0:16]) != String(b1[byte=0:16]))
    assert_equal(String(a1[byte=16:]), String(b1[byte=16:]))
    assert_equal(a1, ask("acq-1").name.as_str())


def test_a_host_name_without_this_schedulers_prefix_is_refused_and_nothing_is_launched() raises:
    """A request named by another scheduler is `Shape`/`Name` and launches
    nothing: an instance launched under that name would not be known as ours
    afterwards and the cost guard would not count it."""
    var r = rig(live(3))
    var answer = r.provider.acquire(ask_as("sched-two", "acq-1"))
    assert_true(answer.is_refused())
    assert_true(answer.refusal.value().code == RefusalCode.Shape)
    assert_true(answer.refusal.value().reason == Reason.Name())
    assert_equal(r.fake.launched(), 0)


def _labels(a: String, b: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append((a, b))
    return out^


def _label_reason(pool: String, var labels: List[Tuple[String, String]]) raises -> Optional[String]:
    """What a live provider says of a request with these labels: the words of a
    `Label` refusal, or none when the request launches (and then the account
    holds exactly one instance)."""
    var r = rig(live(3))
    var request = ask("acq-1")
    request.pool = pool
    request.labels = labels^
    var answer = r.provider.acquire(request)
    if answer.is_accepted():
        assert_equal(r.fake.launched(), 1)
        return None
    var reason = answer.refusal.value().reason.copy()
    assert_true(reason == Reason.Label(reason.text), String(reason))
    assert_equal(r.fake.launched(), 0)
    return Optional[String](reason.text)


def test_the_labels_of_a_request_become_tags_and_a_label_that_cannot_is_refused_with_its_sentence() raises:
    """The provider tags a launch with the scheduler, the acquire, the pool and
    one `jobscheduler:<key>` per label, in that order; a key that could collide,
    a reserved key, a key given twice, an empty value and an empty pool are
    refused as `Label` with the sentence of the rule, and nothing is
    launched."""
    var r = rig(live(3))
    var request = ask("acq-1")
    request.labels = _labels("team", "blue")
    request.labels.append(("tier-2", "x"))
    assert_true(r.provider.acquire(request).is_accepted())
    var tags = r.fake.instances()[0].tags.copy()
    assert_equal(len(tags), 5)
    assert_true(tags[0] == Tag(String(SCHEDULER_TAG), SCHEDULER))
    assert_true(tags[1] == Tag(String(ACQUIRE_TAG), "acq-1"))
    assert_true(tags[2] == Tag(String(POOL_TAG), "pool-a"))
    assert_true(tags[3] == Tag("jobscheduler:team", "blue"))
    assert_true(tags[4] == Tag("jobscheduler:tier-2", "x"))
    assert_equal(_label_reason("p", _labels("a.b", "x")).value(), String(LabelError.Key("a.b")))
    assert_equal(_label_reason("p", _labels("A", "x")).value(), String(LabelError.Key("A")))
    assert_equal(_label_reason("p", _labels("", "x")).value(), String(LabelError.Key("")))
    assert_equal(_label_reason("p", _labels("pool", "x")).value(), String(LabelError.Reserved("pool")))
    assert_equal(_label_reason("p", _labels("a", "")).value(), String(LabelError.Value("a")))
    assert_equal(_label_reason("", List[Tuple[String, String]]()).value(), String(LabelError.Value("pool")))
    var twice = _labels("a", "x")
    twice.append(("a", "y"))
    assert_equal(_label_reason("p", twice^).value(), String(LabelError.Twice("a")))
    assert_false(Bool(_label_reason("p", _labels(_repeat("a", 42), "x"))))
    assert_false(Bool(_label_reason("p", _labels("a", _repeat("v", 128)))))


def test_the_default_launch_interval_is_the_apis_twelve_seconds() raises:
    """A provider made with no interval set spaces launches by 12 s: eleven
    seconds after one the next is `Deferred` for the 1000 ms left, and at twelve
    it is accepted."""
    var r = rig(config(5).enable().live())
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance_ms(r, 11_000)
    assert_equal(r.provider.acquire(ask("b")), Acquired.Deferred(1_000))
    _advance_ms(r, 1_000)
    assert_true(r.provider.acquire(ask("b")).is_accepted())


def main() raises:
    test_a_new_provider_is_disabled_and_asks_the_api_nothing()
    test_enabled_but_in_dry_run_it_builds_the_launch_and_sends_nothing()
    test_live_but_not_enabled_sends_nothing()
    test_the_same_request_that_dry_run_stops_launches_once_when_live()
    test_a_type_outside_the_option_table_is_refused_without_a_call()
    test_an_offer_with_no_zone_is_refused_without_a_call()
    test_a_payload_over_the_limit_is_refused_before_any_call_and_one_at_the_limit_is_launched()
    test_acquiring_twice_with_one_id_launches_one_instance()
    test_a_launch_whose_answer_was_lost_is_unknown_and_the_retry_finds_the_instance()
    test_a_launch_with_no_answer_is_retried_only_once_the_hold_has_ended()
    test_what_may_have_landed_is_unknown_and_never_a_refusal()
    test_definite_refusals_map_to_their_constants()
    test_a_region_without_capacity_is_a_capacity_refusal_and_holds_no_slot()
    test_a_launch_with_no_answer_holds_its_slot_until_a_list_shows_it_or_the_hold_ends()
    test_a_launch_that_landed_unseen_is_counted_once_not_twice()
    test_the_hold_length_is_configurable()
    test_a_lifetime_on_the_request_changes_nothing_sent_to_lambda()
    test_the_name_is_a_prefix_per_scheduler_and_a_hash_per_acquire()
    test_a_host_name_without_this_schedulers_prefix_is_refused_and_nothing_is_launched()
    test_the_labels_of_a_request_become_tags_and_a_label_that_cannot_is_refused_with_its_sentence()
    test_the_default_launch_interval_is_the_apis_twelve_seconds()
    print("test_acquire_gates: PASS")
