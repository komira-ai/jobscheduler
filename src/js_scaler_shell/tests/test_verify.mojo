# =============================================================================
# test_verify.mojo: verify on hello through the scaler's shell over a fake world
# (design 5.6.1, step 6): a machine whose hello does not match the offer it was
# acquired for is marked ending after the records are written, released, logged and
# alerted on; a catalog row whose alias names a model the machine never has cannot
# loop acquire, release, acquire past the pool's brake; and a hello of a machine
# with no offer record is logged.
#
# The port of crates/js-lease-server/tests/scaler/verify.rs (three tests) over the
# recording fake of `js_scaler_shell.testing`. Time is a `ManualClock`; nothing
# sleeps. The log lines are the lines of the rig's `Journal`.
#
# Catches: a loop that goes on past the brake's trip, an offer cool-down that is
# skipped, a mismatch that does not count toward the trip, a release asked before
# the records are written, a host left bookable, a cool-down a restart loses, a
# lost record that is judged as an offer of nothing, and one that passes unseen.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_jobs import Needs
from js_registry import HostView
from js_scaler import Blocked, HelloDimension, Phase, Records, StoredOffer
from js_scaler_shell.testing import (
    StdRig,
    count_prefix,
    job_with,
    joined,
    live,
    offer,
    position_of,
    record,
    records_of,
    rig,
    secs,
    spec_of,
    view,
)
from js_types import (
    Accelerator,
    Capabilities,
    HostMark,
    Model,
    Resources,
    Shape,
    accelerator_of,
)

comptime ONE_HOUR: UInt64 = 3600 * 1_000_000_000


def _alias_offer() raises -> Offer:
    """The catalog row: one accelerator under the alias `nvidia-a100-sxm4-80gb`,
    which the alias table resolves to the A100 family pinned to its 80 GB
    variant."""
    var made = offer()
    made.id = String("gpu_1x_a100_sxm4")
    made.accelerator = Optional[Accelerator](
        accelerator_of(Model.parse("nvidia-a100-sxm4-80gb"), 1, Optional[UInt64]())
    )
    return made^


def _wrong_alias_rig() raises -> StdRig:
    """A rig whose provider offers only `_alias_offer` and whose one queued job,
    `r1`, asks for one A100 of any variant: only that offer fits it."""
    var r = rig(Records(), live())
    var a100 = Resources.new(1000, 1 << 30, 1, Optional[String]("nvidia-a100"))
    r.world[].offers = [_alias_offer()]
    r.world[].queued = [job_with("r1", spec_of(Needs.shape(a100^)))]
    return r^


def _delivered(name: String) raises -> HostView:
    """The hello of `name` from a machine of the size of the offer whose one
    accelerator is the 40 GB A100, the model the provider actually delivers for the
    row."""
    var host = view(name)
    var claim = Resources.new(
        8000, 64 << 30, 1, Optional[String]("nvidia-a100-sxm4-40gb")
    )
    host.claim = Optional[Shape](Shape.new(claim^, Capabilities()))
    return host^


def _hellos(r: StdRig) raises -> List[String]:
    """Has each machine the provider holds and the registry does not show yet say
    hello, as `_delivered`. Returns the names that did."""
    var new = List[String]()
    for held in r.world[].machines:
        if not held.name:
            continue
        var name = held.name.value().copy()
        var shown = False
        for host in r.world[].hosts:
            if host.id.as_str() == name:
                shown = True
        if not shown:
            new.append(name^)
    for name in new:
        r.world[].hosts.append(_delivered(name))
    return new^


def _acquires(r: StdRig) -> Int:
    """How many acquires the fake provider was asked for."""
    return count_prefix(r.log(), "acquire:")


def test_a_wrong_alias_cannot_loop_past_the_brake() raises:
    """(ported) A catalog row whose alias names a model the machine never has stops
    after the brake's trip: a demand only that offer fits, a live pool, and a clock
    stepped an hour at a time through eight rounds of launch and hello. Exactly
    `boot_fail_trip_after` (3) machines are acquired, each mismatch cools the offer
    down (provider, instance type and zone) and counts a failed boot, the pool then
    reports the brake as what blocks it, and no further acquire is made until the
    brake is reset, after which one is."""
    var r = _wrong_alias_rig()
    var judged = List[Int]()
    for _ in range(8):
        r.tick()
        var said = _hellos(r)
        r.tick()
        var state = r.scaler.state()
        for name in said:
            var found = False
            for each in state.records.instances:
                if each.name == name:
                    found = True
                    assert_true(each.phase == Phase.Releasing, name)
                    assert_true(each.condemned, name)
            assert_true(found, "the machine has a record")
            var cooled = state.records.cooled_offers.copy()
            assert_equal(len(cooled), 1)
            assert_equal(cooled[0].offer, "gpu_1x_a100_sxm4")
            assert_equal(cooled[0].zone.value(), "z1")
            assert_equal(cooled[0].host, name)
            assert_equal(len(cooled[0].failed), 1)
            assert_true(cooled[0].failed[0] == HelloDimension.AcceleratorModel)
            judged.append(Int(state.records.brake.get("gpu").value().failures))
        r.advance(ONE_HOUR)
    assert_equal(_acquires(r), 3, joined(r.log()))
    assert_equal(len(judged), 3)
    assert_equal(judged[0], 1)
    assert_equal(judged[1], 2)
    assert_equal(judged[2], 3)
    var state = r.scaler.state()
    assert_true(state.records.tripped("gpu"))
    assert_true(state.blocked.get("gpu").value() == Blocked.Tripped)
    assert_equal(count_prefix(r.log(), "UNSAFE"), 0)

    assert_true(r.scaler.reset_brake("gpu"))
    r.tick()
    assert_equal(_acquires(r), 4, joined(r.log()))


def _cooled_alerts(alerts: List[String]) -> List[String]:
    var out = List[String]()
    for alert in alerts:
        if "is cooled down" in alert:
            out.append(alert.copy())
    return out^


def test_a_mismatched_hello_is_marked_ending_after_the_save_and_alerted() raises:
    """(ported) What the shell does with one mismatched hello: the records that
    release the machine and cool its offer down are written first, the registry is
    then told the host is ending (so nothing more is booked on it) before the
    machine's release is asked; the log names the host, the offer and the dimension
    that failed; an alert names the offer while its cool-down holds; and a scaler
    started from the written records keeps the cool-down and the alert."""
    var r = _wrong_alias_rig()
    r.tick()
    var name = _hellos(r)[0].copy()
    r.world[].log.clear()
    r.tick()
    var log = r.log()
    var saved = position_of(log, "save")
    var marked = position_of(log, "MarkEnding:" + name)
    var released = position_of(log, "release:" + name)
    assert_true(saved >= 0 and marked >= 0 and released >= 0, joined(log))
    assert_true(saved < marked and marked < released, joined(log))
    assert_true(r.world[].hosts[0].mark.value() == HostMark.Releasing)

    var line = String("")
    for each in r.journal.lines():
        if "does not match the offer" in each and name in each:
            line = each.copy()
    assert_true(line.byte_length() > 0, "the mismatch is logged")
    assert_true("gpu_1x_a100_sxm4" in line, line)
    assert_true("accelerator_model" in line, line)
    var alerts = _cooled_alerts(r.scaler.alerts())
    assert_equal(len(alerts), 1)
    assert_true(name in alerts[0], alerts[0])

    var written = r.world[].saved.value().copy()
    assert_equal(len(written.cooled_offers), 1)
    var again = rig(written^, live())
    again.advance(secs(1))
    again.tick()
    assert_equal(len(again.scaler.state().records.cooled_offers), 1)
    assert_equal(len(_cooled_alerts(again.scaler.alerts())), 1)


def test_a_hello_with_no_offer_record_is_logged() raises:
    """(ported) The hello of a booting machine whose record holds no offer (made by
    `StoredOffer.nothing`) registers it, condemns nothing, cools nothing down, and
    is logged as a hello with no offer record, naming the host."""
    var lost = record("js-lost-offer", Phase.Booting)
    lost.offer = StoredOffer.nothing("gpu_1x_a10", Optional[String]("z1"))
    var r = rig(records_of(lost^), live())
    r.world[].hosts = [view("js-lost-offer")]
    r.tick()
    var state = r.scaler.state()
    assert_true(state.records.instances[0].phase == Phase.Registered)
    assert_false(state.records.instances[0].condemned)
    assert_equal(len(state.records.cooled_offers), 0)
    assert_equal(len(state.records.cooldowns), 0)
    var found = False
    for line in r.journal.lines():
        if "no offer record" in line and "js-lost-offer" in line:
            found = True
    assert_true(found, joined(r.journal.lines()))


def main() raises:
    test_a_wrong_alias_cannot_loop_past_the_brake()
    print("test_a_wrong_alias_cannot_loop_past_the_brake: PASS")
    test_a_mismatched_hello_is_marked_ending_after_the_save_and_alerted()
    print("test_a_mismatched_hello_is_marked_ending_after_the_save_and_alerted: PASS")
    test_a_hello_with_no_offer_record_is_logged()
    print("test_a_hello_with_no_offer_record_is_logged: PASS")
