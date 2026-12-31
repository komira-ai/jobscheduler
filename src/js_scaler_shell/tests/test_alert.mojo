# =============================================================================
# test_alert.mojo: what the shell tells an operator, by key and by text.
#
# The port of the text of crates/js-lease-server/src/scaler/alert.rs, checked
# through `alerts` alone (the Rust tests reach the same texts through a whole
# tick: orphans_records_of_unknown_pools_and_stuck_silent_hosts_are_said_once,
# a_host_the_registry_will_not_remove_is_removed_again_and_said_once and
# a_mismatched_hello_is_marked_ending_after_the_save_and_alerted). Every text is
# compared whole, with the Rust `{:?}` spelling of strings (quoted, a quote
# escaped, a non-ASCII letter kept).
#
# Catches: an alert that is never raised, one raised for a host the step keeps
# on purpose, a key that changes between ticks (and so repeats), a text that
# loses the pool, name or provider id the operator needs, and a threshold that
# is off by one millisecond.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import AcquireId
from js_scaler import (
    Brake,
    HelloDimension,
    HostMark,
    Input,
    Millis,
    OfferCooldown,
    OrderedMap,
    Phase,
    Records,
    State,
)
from js_scaler.fixtures import HOUR, MINUTE, at, host, input, pool, record, settings
from js_scaler.record import Record
from js_scaler_shell.alert import alerts


def _input() raises -> Input:
    return input(pool(settings("gpu")))


def _state(var records: List[Record]) -> State:
    var held = Records()
    for each in records:
        held.instances.append(each.copy())
    return State.new(held^)


def _orphan() raises -> Record:
    var made = record(Phase.Orphan, 60, 0)
    made.name = String("")
    made.acquire = Optional[AcquireId]()
    made.cloud_id = Optional[String]("i-orphan")
    return made^


def _none() -> List[String]:
    return List[String]()


def test_an_orphan_record_is_one_alert_with_its_key_and_text() raises:
    """(ported) An orphan record of a known pool is one alert, keyed by pool,
    name and the provider's id, and its text names all three and the phase."""
    var records = List[Record]()
    records.append(_orphan())
    var said = alerts(_state(records^), _input(), at(0), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "orphan:gpu::i-orphan")
    assert_equal(
        said.value_at(0),
        (
            'a machine of ours that no record knows: pool "gpu", name "",'
            ' provider id "i-orphan", phase Orphan; release it at the provider'
        ),
    )


def test_a_record_of_a_pool_the_server_does_not_have_is_an_alert() raises:
    """(ported) A counted record of a pool the input lacks is an alert; a gone
    record of such a pool is not, and a record of a known pool is not."""
    var stray = record(Phase.Registered, 60, 0)
    stray.pool = String("elsewhere")
    stray.name = String("js-stray")
    stray.cloud_id = Optional[String]("i-stray")
    var gone = record(Phase.Gone, 61, 1)
    gone.pool = String("elsewhere")
    var kept = record(Phase.Registered, 62, 2)
    var records = List[Record]()
    records.append(stray^)
    records.append(gone^)
    records.append(kept^)
    var said = alerts(_state(records^), _input(), at(0), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "pool:elsewhere:js-stray:i-stray")
    assert_equal(
        said.value_at(0),
        (
            "a record of a pool this server does not have: pool"
            ' "elsewhere", name "js-stray", provider id "i-stray", phase'
            " Registered; release it at the provider"
        ),
    )


def _silent(name: String, since: Millis) raises -> State:
    var state = State.new(Records())
    state.silent.insert(name.copy(), since)
    return state^


def _with_host(
    name: String, busy: Bool, given_up: Bool, mark: Optional[HostMark]
) raises -> Input:
    var in_ = input(pool(settings("gpu")))
    var made = host(name, "gpu")
    made.busy = busy
    made.lease_given_up = given_up
    made.mark = mark
    in_.hosts.append(made^)
    return in_^


def test_a_silent_host_past_twice_unknown_hold_that_books_nothing_and_is_not_marked_is_an_alert() raises:
    """(ported) A silent host that books nothing and is unmarked, or only
    draining, is an alert from exactly twice `unknown_hold` (60 minutes by
    default) of silence and not a millisecond before; the text says so."""
    var state = _silent("js-stuck", at(0))
    var unmarked = _with_host("js-stuck", False, True, Optional[HostMark]())
    var just_before = alerts(state, unmarked, at(60 * MINUTE - 1), settings("gpu"), _none())
    assert_equal(len(just_before), 0)
    var said = alerts(state, unmarked, at(60 * MINUTE), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "silent:js-stuck")
    assert_equal(
        said.value_at(0),
        (
            "host js-stuck has been silent past twice unknown_hold, books"
            " nothing and is not marked releasing; its machine is still held"
        ),
    )
    var draining = _with_host(
        "js-stuck", False, True, Optional[HostMark](HostMark.Draining)
    )
    assert_equal(
        len(alerts(state, draining, at(HOUR), settings("gpu"), _none())), 1
    )


def test_a_silent_host_that_holds_a_job_or_is_marked_releasing_is_not() raises:
    """(ported) A silent host that is busy, still holds a lease it has not given
    up, is marked releasing, or is not in the input at all is one the step keeps
    on purpose or cannot see: no alert, however long it is silent."""
    var state = _silent("js-stuck", at(0))
    var late = at(24 * HOUR)
    var busy = _with_host("js-stuck", True, False, Optional[HostMark]())
    assert_equal(len(alerts(state, busy, late, settings("gpu"), _none())), 0)
    var holding = _with_host("js-stuck", False, False, Optional[HostMark]())
    assert_equal(len(alerts(state, holding, late, settings("gpu"), _none())), 0)
    var releasing = _with_host(
        "js-stuck", False, True, Optional[HostMark](HostMark.Releasing)
    )
    assert_equal(len(alerts(state, releasing, late, settings("gpu"), _none())), 0)
    var other = _with_host("js-other", False, True, Optional[HostMark]())
    assert_equal(len(alerts(state, other, late, settings("gpu"), _none())), 0)


def test_a_host_the_registry_will_not_remove_is_an_alert() raises:
    """(ported) Each host in the unremoved list is an alert whose text says its
    slot is not free and the removal is tried every tick."""
    var hosts = List[String]()
    hosts.append("js-remove-alert")
    var said = alerts(State.new(Records()), _input(), at(0), settings("gpu"), hosts)
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "remove:js-remove-alert")
    assert_equal(
        said.value_at(0),
        (
            "the registry still holds the host js-remove-alert of a machine"
            " that is gone, because a lease is booked on it; its slot is not"
            " free, and the removal is tried again every tick"
        ),
    )


def test_a_releasing_machine_past_boot_timeout_plus_hold_is_an_alert() raises:
    """(ported) A record releasing for `boot_timeout` plus `unknown_hold` (45
    minutes by default) is an alert from that instant, not a millisecond
    before; one in another phase is not."""
    var releasing = record(Phase.Releasing, 60, 0)
    releasing.since = at(0)
    var booting = record(Phase.Booting, 61, 1)
    booting.since = at(0)
    var records = List[Record]()
    records.append(releasing.copy())
    records.append(booting^)
    var state = _state(records^)
    assert_equal(
        len(alerts(state, _input(), at(45 * MINUTE - 1), settings("gpu"), _none())), 0
    )
    var said = alerts(state, _input(), at(45 * MINUTE), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "releasing:gpu:js-made-0-60:i-0-60")
    assert_equal(
        said.value_at(0),
        (
            "a machine whose release the provider does not confirm: pool"
            ' "gpu", name "js-made-0-60", provider id "i-0-60", phase'
            " Releasing; release it at the provider"
        ),
    )


def test_a_tripped_brake_alert_names_the_reset_route() raises:
    """(ported) A tripped brake is an alert naming the pool in Rust's `{:?}`
    spelling (a quote escaped) and the route that resets it; a brake that has
    failures but is not tripped is not."""
    var records = Records()
    records.brake.insert(
        String('g"pu'), Brake(failures=3, tripped_at=Optional[Millis](at(1)))
    )
    records.brake.insert(String("calm"), Brake(failures=2, tripped_at=Optional[Millis]()))
    var said = alerts(State.new(records^), _input(), at(0), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), 'brake:g"pu')
    assert_equal(
        said.value_at(0),
        (
            'pool "g\\"pu" is in plan: failed boots in a row tripped the'
            " failure brake, and it launches nothing until an operator resets"
            ' it (POST /v1/pools/g"pu/brake/reset)'
        ),
    )


def _cooled(zone: Optional[String]) -> OfferCooldown:
    var failed = List[HelloDimension]()
    failed.append(HelloDimension.AcceleratorModel)
    failed.append(HelloDimension.Memory)
    return OfferCooldown(
        provider=String("lambda"),
        offer=String("gpu_1x_a100"),
        zone=zone.copy(),
        until=at(5 * MINUTE),
        pool=String("gpu"),
        host=String("js-é-1"),
        failed=failed^,
    )


def test_a_cooled_down_offer_alert_names_the_hello_and_the_failed_dimensions() raises:
    """(ported) A cooled-down offer is an alert keyed by provider, offer and
    zone ("-" without one), whose text names the offer, provider, zone, the end
    of the cool-down in milliseconds, the host (a non-ASCII letter kept), the
    pool and the dimensions that failed."""
    var with_zone = Records()
    with_zone.cooled_offers.append(_cooled(Optional[String]("us-east-1")))
    var said = alerts(State.new(with_zone^), _input(), at(0), settings("gpu"), _none())
    assert_equal(len(said), 1)
    assert_equal(said.key_at(0), "offer:lambda:gpu_1x_a100:us-east-1")
    assert_equal(
        said.value_at(0),
        (
            'offer "gpu_1x_a100" of provider "lambda" in zone "us-east-1" is'
            " cooled down until 1000000300000 ms: the hello of host"
            ' "js-é-1" of pool "gpu" did not match it in accelerator_model,'
            " memory; the machine was released and a failed boot counted"
            " toward the pool's brake, so check the provider's catalog row and"
            " the accelerator alias for the offer"
        ),
    )
    var without_zone = Records()
    without_zone.cooled_offers.append(_cooled(Optional[String]()))
    var bare = alerts(State.new(without_zone^), _input(), at(0), settings("gpu"), _none())
    assert_equal(bare.key_at(0), "offer:lambda:gpu_1x_a100:-")
    assert_true(
        bare.value_at(0).find('in zone "-" is cooled down until').or_else(-1) >= 0
    )


def test_the_alerts_come_in_the_rust_order_and_keys_are_unique() raises:
    """(ported) With every kind present the alerts are one map ordered by key
    (as a `BTreeMap` is), so the same condition keeps the same key from tick to
    tick and is said once; two conditions never share a key."""
    var orphan = _orphan()
    var releasing = record(Phase.Releasing, 60, 0)
    releasing.since = at(0)
    var records = Records()
    records.instances.append(orphan^)
    records.instances.append(releasing^)
    records.brake.insert(String("gpu"), Brake(failures=3, tripped_at=Optional[Millis](at(1))))
    records.cooled_offers.append(_cooled(Optional[String]("z1")))
    var state = State.new(records^)
    state.silent.insert(String("js-quiet"), at(0))
    var in_ = _with_host("js-quiet", False, True, Optional[HostMark]())
    var hosts = List[String]()
    hosts.append("js-b")
    hosts.append("js-a")
    var said = alerts(state, in_, at(2 * HOUR), settings("gpu"), hosts)
    var keys = said.keys()
    assert_equal(len(keys), 7)
    assert_equal(keys[0], "brake:gpu")
    assert_equal(keys[1], "offer:lambda:gpu_1x_a100:z1")
    assert_equal(keys[2], "orphan:gpu::i-orphan")
    assert_equal(keys[3], "releasing:gpu:js-made-0-60:i-0-60")
    assert_equal(keys[4], "remove:js-a")
    assert_equal(keys[5], "remove:js-b")
    assert_equal(keys[6], "silent:js-quiet")
    var again = alerts(state, in_, at(2 * HOUR), settings("gpu"), hosts)
    assert_equal(len(again), 7)
    for i in range(7):
        assert_equal(again.key_at(i), keys[i])
        assert_equal(again.value_at(i), said.value_at(i))
    assert_equal(len(alerts(State.new(Records()), _input(), at(0), settings("gpu"), _none())), 0)


def main() raises:
    test_an_orphan_record_is_one_alert_with_its_key_and_text()
    print("test_an_orphan_record_is_one_alert_with_its_key_and_text: PASS")
    test_a_record_of_a_pool_the_server_does_not_have_is_an_alert()
    print("test_a_record_of_a_pool_the_server_does_not_have_is_an_alert: PASS")
    test_a_silent_host_past_twice_unknown_hold_that_books_nothing_and_is_not_marked_is_an_alert()
    print("test_a_silent_host_past_twice_unknown_hold_that_books_nothing_and_is_not_marked_is_an_alert: PASS")
    test_a_silent_host_that_holds_a_job_or_is_marked_releasing_is_not()
    print("test_a_silent_host_that_holds_a_job_or_is_marked_releasing_is_not: PASS")
    test_a_host_the_registry_will_not_remove_is_an_alert()
    print("test_a_host_the_registry_will_not_remove_is_an_alert: PASS")
    test_a_releasing_machine_past_boot_timeout_plus_hold_is_an_alert()
    print("test_a_releasing_machine_past_boot_timeout_plus_hold_is_an_alert: PASS")
    test_a_tripped_brake_alert_names_the_reset_route()
    print("test_a_tripped_brake_alert_names_the_reset_route: PASS")
    test_a_cooled_down_offer_alert_names_the_hello_and_the_failed_dimensions()
    print("test_a_cooled_down_offer_alert_names_the_hello_and_the_failed_dimensions: PASS")
    test_the_alerts_come_in_the_rust_order_and_keys_are_unique()
    print("test_the_alerts_come_in_the_rust_order_and_keys_are_unique: PASS")
