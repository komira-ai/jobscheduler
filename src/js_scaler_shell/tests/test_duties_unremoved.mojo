# =============================================================================
# test_duties_unremoved.mojo: the hosts the registry will not remove, and the
# alerts the shell says once.
#
# The port of the tests 10 to 16 of crates/js-lease-server/tests/scaler/duties.rs
# over the recording fake of `js_scaler_shell.testing`: a host the registry
# refuses to remove is removed again at every tick and said once; the hosts it
# refused are written to their file before the removal is asked and when they
# change, and a failed write is retried; a refusal survives a crash; a failed
# write-ahead does not stop the removal; a file that cannot be written is counted
# once per tick however many hosts are pending; `retry_removals` adds; and the
# orphans, the records of pools the server does not have and the stuck silent
# hosts are each said once. The Rust tests read a log shared by the whole test
# binary; here each rig counts the lines of its own `Journal`.
#
# Catches: a removal sent once and forgotten (which keeps the host's slot in the
# registry and makes every replacement launch refused as full), an alert that is
# never raised, one that repeats on every tick, one for a host the step keeps by
# design, a set written only after the call (a crash between the refusal and the
# write loses the host), one written at every tick, a failed write that is never
# tried again, a write that follows the refusal and may not happen, a removal
# skipped because the file could not be written, a write per host (which counts
# and logs 1 + N errors a tick), and a second `retry_removals` that replaces the
# first.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostRef, HostStatus
from js_registry import HostView
from js_scaler import Phase, Record, Records
from js_scaler_shell.testing import (
    assert_log,
    count_of,
    has,
    joined,
    live,
    mins,
    position_of,
    record,
    records_of,
    rig,
    texts,
    times,
    view,
)
from js_types import HostState


def _registered(name: String, cloud: String) raises -> Record:
    """A record of the pool `gpu` that is registered, on the provider's machine
    `cloud`."""
    var made = record(name, Phase.Registered)
    made.cloud_id = Optional[String](cloud.copy())
    return made^


def _lost(name: String) raises -> HostView:
    """A host the registry has lost, as the registry's view shows it."""
    var host = view(name)
    host.state = HostState.Lost
    return host^


def _level_lines(journal_lines: List[String], level: String, host: String, needle: String) -> Int:
    """How many lines of `level` hold both `host` and `needle`."""
    var count = 0
    for line in journal_lines:
        if line.startswith(level + " ") and host in line and needle in line:
            count += 1
    return count


def test_a_host_the_registry_will_not_remove_is_removed_again_and_said_once() raises:
    """(ported) A host the registry will not remove is removed again at every
    tick, and said once. The machine is read gone while its silent host is in the
    registry, and the registry refuses (a lease is booked on it): the removal is
    tried at each tick after that, the alert says the host's slot is not free,
    and when the registry takes it the tries and the alert stop."""
    var r = rig(records_of(_registered("js-remove-alert", "i-gone")), live())
    r.world[].hosts = [_lost("js-remove-alert")]
    r.world[].gone = texts("i-gone")
    r.world[].remove_ok = False
    for _ in range(3):
        r.tick()
    assert_equal(count_of(r.log(), "remove:js-remove-alert"), 3)
    var said = "the registry still holds the host js-remove-alert"
    assert_equal(times(r.journal, said), 1)
    assert_equal(len(r.scaler.alerts()), 1)
    # The refusal is a warning once, and a debug line at each retry.
    var lines = r.journal.lines()
    assert_equal(
        _level_lines(lines, "WARN", "js-remove-alert", "remove the host of a machine"), 1
    )
    assert_equal(
        _level_lines(lines, "DEBUG", "js-remove-alert", "remove the host of a machine"), 2
    )

    r.world[].remove_ok = True
    for _ in range(2):
        r.tick()
    assert_equal(count_of(r.log(), "remove:js-remove-alert"), 4)
    assert_equal(len(r.world[].hosts), 0)
    assert_equal(len(r.scaler.alerts()), 0)


def test_the_hosts_the_registry_refused_are_written_when_they_change_and_a_failure_is_retried() raises:
    """(ported) The hosts the registry refused to remove are written before the
    removal call, with the host in the set (a write-ahead), and not again while
    the set does not change, so that a refusal needs no write of its own; and,
    when the registry takes the host later and the disk is full, the failure is
    counted, the file keeps the old set, and the next tick writes the empty set
    without a new count."""
    var r = rig(records_of(_registered("js-unremoved-file", "i-gone")), live())
    r.world[].hosts = [_lost("js-unremoved-file")]
    r.world[].gone = texts("i-gone")
    r.world[].remove_ok = False
    r.tick()
    var log = r.log()
    var at_write = position_of(log, "save-unremoved")
    var at_remove = position_of(log, "remove:js-unremoved-file")
    assert_true(at_write >= 0 and at_remove >= 0, joined(log))
    assert_true(at_write < at_remove, joined(log))
    assert_equal(len(r.world[].unremoved_writes), 1)
    assert_log(r.world[].unremoved_writes[0], texts("js-unremoved-file"))
    assert_true(Bool(r.world[].saved_unremoved))
    assert_log(r.world[].saved_unremoved.value(), texts("js-unremoved-file"))

    r.tick()
    assert_equal(count_of(r.log(), "save-unremoved"), 1)

    r.world[].remove_ok = True
    r.world[].save_unremoved_ok = False
    r.tick()
    assert_equal(r.scaler.save_errors(), 1)
    assert_log(r.world[].saved_unremoved.value(), texts("js-unremoved-file"))
    r.world[].save_unremoved_ok = True
    r.tick()
    assert_equal(r.scaler.save_errors(), 1)
    assert_true(Bool(r.world[].saved_unremoved))
    assert_equal(len(r.world[].saved_unremoved.value()), 0)
    assert_equal(len(r.world[].hosts), 0)


def test_a_refusal_is_in_the_file_without_any_later_write() raises:
    """(ported) A refusal survives a crash right after it: the first scaler's file
    is written before the registry is asked and holds the host after the refusal,
    with no later write; a second scaler built from that file alone (the first is
    dropped, and the second starts on no record of the machine) asks the registry
    to remove the host at its first tick."""
    var file = List[String]()
    var writes = 0
    var first = rig(records_of(_registered("js-unremoved-crash", "i-gone")), live())
    first.world[].hosts = [_lost("js-unremoved-crash")]
    first.world[].gone = texts("i-gone")
    first.world[].remove_ok = False
    first.tick()
    file = first.world[].saved_unremoved.value().copy()
    writes = len(first.world[].unremoved_writes)
    assert_log(file, texts("js-unremoved-crash"))
    assert_equal(writes, 1)

    var restarted = rig(Records(), live())
    restarted.scaler.retry_removals(file)
    restarted.tick()
    assert_true(
        has(restarted.log(), "remove:js-unremoved-crash"), joined(restarted.log())
    )


def test_a_failed_write_ahead_still_asks_for_the_removal() raises:
    """(ported) A write-ahead that fails does not stop the removal: the host is
    removed and the failure counted once; the empty set, which the next tick
    writes, is the only thing left to write."""
    var r = rig(records_of(_registered("js-unremoved-ahead", "i-gone")), live())
    r.world[].hosts = [_lost("js-unremoved-ahead")]
    r.world[].gone = texts("i-gone")
    r.world[].save_unremoved_ok = False
    r.tick()
    assert_true(has(r.log(), "remove:js-unremoved-ahead"))
    assert_equal(len(r.world[].hosts), 0)
    assert_equal(r.scaler.save_errors(), 1)
    assert_false(Bool(r.world[].saved_unremoved))

    r.world[].save_unremoved_ok = True
    r.tick()
    assert_equal(r.scaler.save_errors(), 1)
    assert_true(Bool(r.world[].saved_unremoved))
    assert_equal(len(r.world[].saved_unremoved.value()), 0)


def test_a_file_that_cannot_be_written_is_counted_once_per_tick() raises:
    """(ported) A file that cannot be written is counted once per tick however
    many hosts are pending: two hosts the registry refuses, and a disk that is
    full, make one error in the tick that adds them and one in each tick after,
    and the write is not tried once per host."""
    var a = String("js-unremoved-a")
    var b = String("js-unremoved-b")
    var r = rig(
        records_of(_registered(a, "i-" + a), _registered(b, "i-" + b)), live()
    )
    r.world[].hosts = [_lost(a), _lost(b)]
    r.world[].gone = texts("i-" + a, "i-" + b)
    r.world[].remove_ok = False
    r.world[].save_unremoved_ok = False
    r.tick()
    assert_true(has(r.log(), "remove:" + a), joined(r.log()))
    assert_true(has(r.log(), "remove:" + b), joined(r.log()))
    assert_equal(r.scaler.save_errors(), 1)
    assert_equal(len(r.world[].unremoved_writes), 1)
    r.tick()
    assert_equal(r.scaler.save_errors(), 2)
    assert_equal(len(r.world[].unremoved_writes), 2)
    assert_equal(count_of(r.log(), "remove:" + a), 2)
    assert_equal(count_of(r.log(), "remove:" + b), 2)


def test_retry_removals_adds_to_the_hosts_it_has() raises:
    """(ported) Calling `retry_removals` again adds to the hosts it was given
    before: both sets are asked of the registry."""
    var r = rig(Records(), live())
    r.scaler.retry_removals(texts("js-retry-a"))
    r.scaler.retry_removals(texts("js-retry-b"))
    r.tick()
    var log = r.log()
    assert_true(has(log, "remove:js-retry-a"), joined(log))
    assert_true(has(log, "remove:js-retry-b"), joined(log))


def test_orphans_records_of_unknown_pools_and_stuck_silent_hosts_are_said_once() raises:
    """(ported) The alerts. A machine of ours that no record knows (an orphan), a
    record of a pool the server does not have, and a silent host that books
    nothing, runs nothing and is still not marked releasing past twice
    `unknown_hold` (the registry refuses the mark) are each logged, and each only
    once however many ticks it holds for; a silent host that finishes runs is kept
    on purpose and is not one."""
    var orphan = record("unused", Phase.Orphan)
    orphan.name = String("")
    orphan.cloud_id = Optional[String]("i-orphan-alert")
    var stray = _registered("js-stray-alert", "i-stray")
    stray.pool = String("elsewhere")
    var stuck = _registered("js-stuck-alert", "i-stuck")
    var refused = _registered("js-refused-alert", "i-refused")
    var r = rig(records_of(orphan^, stray^, stuck^, refused^), live())
    r.world[].marks_refused = True
    r.world[].machines = [
        Held(
            id=HostRef("i-orphan-alert"),
            acquire=String("strange"),
            name=Optional[String](),
            offer=String("a10"),
            zone=Optional[String]("z1"),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        )
    ]
    var finishing = _lost("js-stuck-alert")
    finishing.releasing = True
    var quiet = _lost("js-refused-alert")
    r.world[].hosts = [finishing^, quiet^]
    r.tick()
    r.tick()
    assert_equal(times(r.journal, "i-orphan-alert"), 1)
    assert_equal(times(r.journal, "js-stray-alert"), 1)
    assert_equal(times(r.journal, "js-stuck-alert"), 0)
    assert_equal(times(r.journal, "js-refused-alert"), 0)

    r.advance(mins(60))
    r.tick()
    r.tick()
    assert_equal(times(r.journal, "i-orphan-alert"), 1)
    assert_equal(times(r.journal, "js-stray-alert"), 1)
    assert_equal(times(r.journal, "host js-stuck-alert has been silent"), 0)
    assert_equal(times(r.journal, "host js-refused-alert has been silent"), 1)


def main() raises:
    test_a_host_the_registry_will_not_remove_is_removed_again_and_said_once()
    print("test_a_host_the_registry_will_not_remove_is_removed_again_and_said_once: PASS")
    test_the_hosts_the_registry_refused_are_written_when_they_change_and_a_failure_is_retried()
    print("test_the_hosts_the_registry_refused_are_written_when_they_change_and_a_failure_is_retried: PASS")
    test_a_refusal_is_in_the_file_without_any_later_write()
    print("test_a_refusal_is_in_the_file_without_any_later_write: PASS")
    test_a_failed_write_ahead_still_asks_for_the_removal()
    print("test_a_failed_write_ahead_still_asks_for_the_removal: PASS")
    test_a_file_that_cannot_be_written_is_counted_once_per_tick()
    print("test_a_file_that_cannot_be_written_is_counted_once_per_tick: PASS")
    test_retry_removals_adds_to_the_hosts_it_has()
    print("test_retry_removals_adds_to_the_hosts_it_has: PASS")
    test_orphans_records_of_unknown_pools_and_stuck_silent_hosts_are_said_once()
    print("test_orphans_records_of_unknown_pools_and_stuck_silent_hosts_are_said_once: PASS")
