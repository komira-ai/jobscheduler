# =============================================================================
# test_failover.mojo: what the scaler's shell adds to the step's failover over a
# fake world: the news that a catalog refresh completed, and the log line of each
# refused acquire.
#
# The port of crates/js-lease-server/tests/scaler/failover.rs (five tests) over the
# recording fake of `js_scaler_shell.testing`. The log lines are the lines of the
# rig's `Journal`: the message and then each field as `key=value`, so a test finds
# `offer=<id> `, `zone=<zone>`, `code=Capacity` and `until_ms=<ms>` the way the
# Rust tests find them in the captured log. Time is a `ManualClock`; nothing
# sleeps.
#
# Catches: a refresh that is never told to the step, one told at every tick, a
# count read as a change when it has not moved, a request that is never retried
# without a refresh and one retried early, a refusal that is not logged, one logged
# at each tick, a capacity refusal logged as if it passed an instance type over, a
# quota refusal logged without what it passed over, a pass-over that ends at the
# wrong time, and a refusal or launch that never reaches the job's queue status, is
# handed at every tick, or is charged to the wrong job.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Reason, Refusal, RefusalCode
from js_sched.failover import PassUntil, Refused
from js_scaler import Records, Settings
from js_scaler_shell.jobs import Outcome
from js_scaler_shell.testing import (
    START,
    StdRig,
    acquired,
    count_prefix,
    job,
    live,
    offer,
    rig,
    secs,
)
from js_types import JobId, RequestId


def _settings() -> Settings:
    """Settings that wait 60 seconds between attempts and pass an instance type
    over for an hour."""
    var made = live()
    made.acquire_retry = secs(60)
    made.quota_backoff = secs(3600)
    return made^


def _refused(code: RefusalCode) -> Acquired:
    """The answer of a provider that refuses with `code`."""
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api("refused")))


def _refused_everywhere() raises -> StdRig:
    """A rig with one job queued whose every acquire is refused for capacity,
    ticked until the first refusal is taken in; the clock has not moved."""
    var r = rig(Records(), _settings())
    r.world[].queued = [job("r1")]
    var answers = List[Acquired]()
    for _ in range(8):
        answers.append(_refused(RefusalCode.Capacity))
    r.world[].acquire_answers = answers^
    for _ in range(3):
        r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 1)
    return r^


def test_the_shell_tells_the_step_a_catalog_refresh_completed() raises:
    """(ported) The shell passes a completed catalog refresh to the step: a
    request every offer was refused for waits its `acquire_retry` and asks nothing
    at a tick before it ends, as long as the provider's count of fetches has not
    moved; when the count moves, the next tick asks again at once, and the tick
    after that, with the count still, waits again."""
    var r = _refused_everywhere()
    r.advance(secs(30))
    r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 1)

    r.world[].catalog_fetches = 1
    r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 2)

    r.advance(secs(1))
    for _ in range(2):
        r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 2)


def test_a_request_every_offer_was_refused_for_is_asked_again_after_the_retry() raises:
    """(ported) A request every offer was refused for is asked about again once
    its `acquire_retry` has passed, with no refresh of the catalog: a tick just
    before it asks nothing, a tick at it acquires."""
    var r = _refused_everywhere()
    r.advance(secs(59))
    r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 1)

    r.advance(secs(1))
    r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 2)


def _refusal_lines(r: StdRig, id: String) -> List[String]:
    """The log lines that tell of a refusal for the offer `id`."""
    var needle = "offer=" + id + " "
    var out = List[String]()
    for line in r.journal.lines():
        if "acquire refused" in line and needle in line:
            out.append(line.copy())
    return out^


def _refused_once(id: String, zone: String, code: RefusalCode) raises -> StdRig:
    """A rig with one job queued, whose offer is `id` in the zone `zone` and
    which the provider refuses once with `code`; ticked three times with the clock
    still."""
    var r = rig(Records(), _settings())
    var one = offer()
    one.id = id.copy()
    one.zone = Optional[String](zone.copy())
    r.world[].offers = [one^]
    r.world[].queued = [job("r1")]
    r.world[].acquire_answers = [_refused(code)]
    for _ in range(3):
        r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 1)
    return r^


def test_a_refused_acquire_is_logged_with_its_offer_and_code() raises:
    """(ported) A refusal for capacity is logged once with its offer, zone and
    code and without an instance type to pass over."""
    var r = _refused_once("a10-logcap", "zcap", RefusalCode.Capacity)
    var lines = _refusal_lines(r, "a10-logcap")
    assert_equal(len(lines), 1)
    assert_true("zone=zcap" in lines[0], lines[0])
    assert_true("code=Capacity" in lines[0], lines[0])
    assert_false("instance_type=" in lines[0], lines[0])
    assert_false("until_ms=" in lines[0], lines[0])
    assert_true(
        lines[0].startswith(
            "INFO acquire refused: the next zone, offer or provider is asked"
        ),
        lines[0],
    )


def test_a_quota_refusal_is_logged_with_what_it_passes_over_and_until_when() raises:
    """(ported) A refusal for quota is logged once with its offer, zone and code,
    the instance type and region passed over, and the time the pass-over ends: the
    clock's time at the refusal plus the quota backoff, in milliseconds."""
    var r = _refused_once("a10-logquota", "zquota", RefusalCode.Quota)
    var lines = _refusal_lines(r, "a10-logquota")
    assert_equal(len(lines), 1)
    var until = START + 3_600_000
    assert_true("zone=zquota" in lines[0], lines[0])
    assert_true("code=Quota" in lines[0], lines[0])
    assert_true("instance_type=a10-logquota" in lines[0], lines[0])
    assert_true("region=zquota" in lines[0], lines[0])
    assert_true(("until_ms=" + String(until)) in lines[0], lines[0])
    assert_true(
        lines[0].startswith(
            "INFO acquire refused: the instance type is passed over in the region"
            " until the time given"
        ),
        lines[0],
    )


def test_the_shell_hands_a_jobs_refusal_and_launch_to_the_placement_pass() raises:
    """(ported) The shell hands the placement pass what pass 2 reached for a queued
    job, in the order it came: the machine launched for the job's request, that
    acquire's refusal for capacity (with the request it was made for), then the
    machine launched on the next offer."""
    var r = rig(Records(), _settings())
    var second = offer()
    second.id = String("second")
    r.world[].offers = [offer(), second^]
    r.world[].queued = [job("j1")]
    r.world[].acquire_answers = [_refused(RefusalCode.Capacity)]
    for _ in range(4):
        r.tick()
    var handed = r.world[].pass_two.copy()
    r.world[].pass_two.clear()
    var names = acquired(r)
    assert_equal(len(names), 2)
    assert_equal(len(handed), 3)
    var j1 = JobId.parse("j1")
    for each in handed:
        assert_true(each.job == j1)
    var refusal = Refused(
        live().provider.copy(),
        offer().id,
        Optional[String]("z1"),
        RefusalCode.Capacity,
        Optional[PassUntil](),
        Optional[RequestId](RequestId.new("j1")),
    )
    assert_true(handed[0].outcome == Outcome.Launched(names[0]))
    assert_true(handed[1].outcome == Outcome.Refused(refusal^))
    assert_true(handed[2].outcome == Outcome.Launched(names[1]))


def main() raises:
    test_the_shell_tells_the_step_a_catalog_refresh_completed()
    print("test_the_shell_tells_the_step_a_catalog_refresh_completed: PASS")
    test_a_request_every_offer_was_refused_for_is_asked_again_after_the_retry()
    print("test_a_request_every_offer_was_refused_for_is_asked_again_after_the_retry: PASS")
    test_a_refused_acquire_is_logged_with_its_offer_and_code()
    print("test_a_refused_acquire_is_logged_with_its_offer_and_code: PASS")
    test_a_quota_refusal_is_logged_with_what_it_passes_over_and_until_when()
    print("test_a_quota_refusal_is_logged_with_what_it_passes_over_and_until_when: PASS")
    test_the_shell_hands_a_jobs_refusal_and_launch_to_the_placement_pass()
    print("test_the_shell_hands_a_jobs_refusal_and_launch_to_the_placement_pass: PASS")
