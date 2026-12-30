# =============================================================================
# test_notices.mojo: the provider's notices through the scaler's shell: a reclaim
# cordons the host and has the machine released at once, without waiting for a list
# that still shows it running.
#
# The port of crates/js-lease-server/tests/scaler/notices.rs (seven of its ten
# tests) over the recording fake of `js_scaler_shell.testing`. The Rust reader runs
# on a thread of its own and the test paces it with channels; Mojo has no detached
# thread, so the shell reads the notices when the caller asks: `Scaler.poll_notices`
# takes each notice the opened stream has waiting and acts on it, the way the
# reader's loop does. The fake provider gives `world.notice_streams` streams and
# hands the notices of `world.notices` to the one that is open; `notices_asked`
# counts how many times the shell asked the provider for a stream. Time is a
# `ManualClock`; nothing waits.
#
# Catches: a notice nobody reads (the host stays open to work until a list catches
# up), a cordon after the release, a reclaim that skips the brake, a repeat that is
# acted on twice, a notice that cordons or releases by a wrong mapping, one that
# fails on an id it does not know, a cordon asked for a host the registry does not
# hold, a reclaim dropped by a failed write, a pending repeat that cordons again, a
# scaler that needs a stream or asks again at every tick, and a mapping that crosses
# pools.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostRef, HostStatus, ProviderEvent
from js_scaler import Phase, Records
from js_scaler_shell.testing import (
    StdRig,
    count_of,
    has,
    joined,
    live,
    record,
    records_of,
    rig,
    texts,
    assert_log,
    view,
)


def _reclaims(r: StdRig, id: String) raises:
    """The provider tells of a reclaim of `id` and the shell reads it."""
    r.world[].notices.append(ProviderEvent.Reclaimed(HostRef(id.copy())))
    r.scaler.poll_notices()


def _registered() raises -> StdRig:
    """A rig whose records hold the registered machine `js-a` (provider id `i-9`),
    whose registry holds its host, and whose provider lists it active: a list that
    does not show a reclaim yet, and gives one notice stream. The first tick has run
    and opened the stream; the log is empty."""
    var r = rig(records_of(record("js-a", Phase.Registered)), live())
    r.world[].hosts = [view("js-a")]
    r.world[].machines = [
        Held(
            id=HostRef("i-9"),
            acquire=String("gpu-js-a"),
            name=Optional[String]("js-a"),
            offer=String("a10"),
            zone=Optional[String]("z1"),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        )
    ]
    r.world[].notice_streams = 1
    r.tick()
    assert_true(r.scaler.notices_open())
    r.world[].log.clear()
    return r^


def _failures(r: StdRig) -> Int:
    var state = r.scaler.state()
    var brake = state.records.brake.get("gpu")
    if not brake:
        return 0
    return Int(brake.value().failures)


def test_a_reclaim_cordons_the_host_and_releases_the_machine_at_once() raises:
    """(ported) A reclaim notice for a registered machine, while the list still
    shows it active and with no tick of the server's, cordons its host first and
    then has the machine released through the step's route: the records are written,
    the host is marked ending and the release sent; the brake counts one failure, as
    for a machine a list shows preempted, and nothing is ignored."""
    var r = _registered()
    _reclaims(r, "i-9")
    assert_log(r.log(), texts("Cordon:js-a", "save", "MarkEnding:js-a", "release:js-a"))
    assert_true(Bool(r.world[].hosts[0].cordon_until))
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Releasing)
    assert_equal(_failures(r), 1)
    assert_equal(r.scaler.reclaims_ignored(), 0)


def test_a_repeated_reclaim_is_acted_on_once() raises:
    """(ported) The same notice twice cordons once and counts once; and the server's
    next tick, whose list now shows the machine preempted, does not count it again."""
    var r = _registered()
    _reclaims(r, "i-9")
    _reclaims(r, "i-9")
    r.world[].machines[0].status = HostStatus.Preempted()
    r.tick()
    assert_equal(count_of(r.log(), "Cordon:js-a"), 1, joined(r.log()))
    assert_equal(_failures(r), 1)
    assert_equal(r.scaler.reclaims_ignored(), 0)


def test_a_reclaim_of_an_unknown_machine_is_ignored_and_counted() raises:
    """(ported) A notice naming no machine of the records changes nothing: no call is
    made, the host is not cordoned, the machine stays registered, and the notice is
    counted as ignored."""
    var r = _registered()
    _reclaims(r, "i-404")
    assert_equal(len(r.log()), 0, joined(r.log()))
    assert_false(Bool(r.world[].hosts[0].cordon_until))
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    assert_equal(r.scaler.reclaims_ignored(), 1)
    assert_equal(_failures(r), 0)


def test_a_reclaimed_booting_machine_is_released_without_a_cordon() raises:
    """(ported) A booting machine named by a notice is released with no cordon (it
    has no host to cordon yet)."""
    var r = rig(records_of(record("js-b", Phase.Booting)), live())
    r.world[].notice_streams = 1
    r.tick()
    r.world[].log.clear()
    _reclaims(r, "i-9")
    var log = r.log()
    for each in log:
        assert_false(each.startswith("Cordon"), joined(log))
    var released = False
    for each in log:
        if each.startswith("release:"):
            released = True
    assert_true(released, joined(log))
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Releasing)


def test_a_reclaim_is_kept_until_its_records_are_written() raises:
    """(ported) A reclaim acted on while the records cannot be written is kept: the
    host is cordoned, the failed write leaves the machine registered and releases
    nothing, a repeat while it is pending does nothing more, and the next tick that
    can write releases it."""
    var r = _registered()
    r.world[].save_ok = False
    _reclaims(r, "i-9")
    assert_log(r.log(), texts("Cordon:js-a", "save"))
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    _reclaims(r, "i-9")
    assert_log(r.log(), texts("Cordon:js-a", "save"))
    r.world[].save_ok = True
    r.tick()
    assert_true(has(r.log(), "release:js-a"), joined(r.log()))
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Releasing)


def test_a_provider_that_sends_no_notices_is_asked_once() raises:
    """(ported) A provider that sends no notices is asked once, no stream is opened
    and it is not asked again, and the scaler ticks on as before."""
    var r = rig(Records(), live())
    r.tick()
    r.tick()
    assert_equal(r.world[].notices_asked, 1)
    assert_false(r.scaler.notices_open())
    assert_equal(r.scaler.reclaims_ignored(), 0)


def test_a_reclaim_is_matched_only_in_the_scalers_pool() raises:
    """(ported) A notice is matched only to a record of the scaler's own pool: a
    record of another pool (one taken out of the file, whose records the scaler
    still holds) with the same provider id is not cordoned or released, and the
    notice is counted as ignored."""
    var other = record("js-o", Phase.Registered)
    other.pool = String("old")
    var r = rig(records_of(other^), live())
    r.world[].hosts = [view("js-o")]
    r.world[].notice_streams = 1
    r.tick()
    r.world[].log.clear()
    _reclaims(r, "i-9")
    assert_equal(len(r.log()), 0, joined(r.log()))
    assert_equal(r.scaler.reclaims_ignored(), 1)
    assert_false(Bool(r.world[].hosts[0].cordon_until))


def main() raises:
    test_a_reclaim_cordons_the_host_and_releases_the_machine_at_once()
    print("test_a_reclaim_cordons_the_host_and_releases_the_machine_at_once: PASS")
    test_a_repeated_reclaim_is_acted_on_once()
    print("test_a_repeated_reclaim_is_acted_on_once: PASS")
    test_a_reclaim_of_an_unknown_machine_is_ignored_and_counted()
    print("test_a_reclaim_of_an_unknown_machine_is_ignored_and_counted: PASS")
    test_a_reclaimed_booting_machine_is_released_without_a_cordon()
    print("test_a_reclaimed_booting_machine_is_released_without_a_cordon: PASS")
    test_a_reclaim_is_kept_until_its_records_are_written()
    print("test_a_reclaim_is_kept_until_its_records_are_written: PASS")
    test_a_provider_that_sends_no_notices_is_asked_once()
    print("test_a_provider_that_sends_no_notices_is_asked_once: PASS")
    test_a_reclaim_is_matched_only_in_the_scalers_pool()
    print("test_a_reclaim_is_matched_only_in_the_scalers_pool: PASS")
