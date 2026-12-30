# =============================================================================
# test_duties_save.mojo: what the shell vouches for and tells, so that the pure
# step can rely on it: the order of a save and the calls that depend on it, the
# random values for acquire ids, a registry view that is complete only when the
# shell can say so, a silent host that books nothing, machines the provider no
# longer has, launches the provider holds a call for, a release the provider does
# not confirm, and a host that has not announced itself again.
#
# The port of the first nine tests of crates/js-lease-server/tests/scaler/duties.rs
# over the recording fake of `js_scaler_shell.testing`. Time is a `ManualClock`;
# nothing sleeps. The Rust tests read a log shared by the whole test binary and
# count a text only they can have caused (a host name of their own); here each rig
# has the log of its own `Journal`, and the counts are of that journal's lines.
#
# Catches: a release that runs ahead of the record that says it was decided (which
# a crash would leave as a machine the scaler does not know it was releasing), a
# shell that reuses a random value (two launches under one acquire id would be one
# machine) or launches without randomness, a release of a machine right after a
# restart when its agent has not yet had the time to say hello again, a flag of
# work set from the wrong side (a paid machine kept for ever, or one that holds a
# job terminated), a settle on a live host's say, a read by id that is never made,
# a launch dropped while its machine may exist (an orphan nobody releases), a
# release that trusts the tick's read or the registry's marks (which do not see
# jobs), a machine that stays up and paid for with nothing an operator can see,
# and a healthy machine released, and the pool put in cooldown, after every
# restart that finds a job on a host that has not said hello yet.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Claim, Released
from js_jobs import AllocationRecord, JobRecord
from js_registry import SessionSource
from js_scaler import Blocked, Millis, Phase, Record, Records
from js_scaler_shell.complete import REGISTRY_QUIET_NS
from js_scaler_shell.testing import (
    START,
    allocation,
    any_contains,
    assert_log,
    count_prefix,
    has,
    head_of,
    job,
    joined,
    live,
    mins,
    only_saves,
    record,
    records_of,
    rig,
    rig_with,
    run_for,
    secs,
    tail_of,
    texts,
    times,
    times_on,
    view,
)
from js_types import HostState


struct _Dry(SessionSource, Movable):
    """A source of randomness that has run dry."""

    def __init__(out self):
        pass

    def fresh(self) -> Optional[List[UInt8]]:
        return Optional[List[UInt8]]()


def _registered(name: String, cloud: String) raises -> Record:
    """A record of the pool `gpu` that is registered, on the provider's machine
    `cloud`."""
    var made = record(name, Phase.Registered)
    made.cloud_id = Optional[String](cloud.copy())
    return made^


def test_a_failed_save_carries_out_no_later_action() raises:
    """(ported) A failed save carries out no later action, whatever the action
    is: a machine past its boot timeout would be marked ending and released, and
    with the disk full none of it is, not the mark, not the release. The failure
    is counted and the state does not move; when the disk works the same tick's
    decision is made again and the save comes first."""
    var r = rig(records_of(record("js-save-fail", Phase.Booting)), live())
    r.advance(mins(16))
    r.tick()
    r.advance(mins(5))
    r.world[].save_ok = False
    r.tick()
    assert_log(r.log(), texts("save"))
    assert_equal(r.scaler.save_errors(), 1)
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Booting)

    r.world[].save_ok = True
    r.tick()
    var log = r.log()
    assert_log(head_of(log, 3), texts("save", "save", "MarkEnding:js-save-fail"))
    assert_true(has(log, "release:"), joined(log))


def test_a_step_gets_one_fresh_value_for_each_launch_it_may_make() raises:
    """(ported) The random values of a step: the shell gives one for each launch
    the step may make, so with `max_step` 3 and five requests waiting three
    machines are launched, each with its own name; and a source that gives
    nothing launches nothing and writes nothing, the pool showing why."""
    var settings = live()
    settings.max_step = 3
    var r = rig(Records(), settings.copy())
    var queued = List[JobRecord]()
    for n in range(1, 6):
        queued.append(job("r" + String(n)))
    r.world[].queued = queued^
    r.tick()
    var names = List[String]()
    for each in r.scaler.state().records.instances:
        names.append(each.name.copy())
    assert_equal(len(names), 3)
    assert_true(names[0] != names[1] and names[1] != names[2] and names[0] != names[2])
    assert_equal(count_prefix(r.log(), "acquire:"), 3)

    var dry = rig_with(Records(), settings^, _Dry())
    dry.world[].queued = [job("r1")]
    dry.tick()
    assert_equal(len(dry.log()), 0)
    assert_true(dry.scaler.state().blocked.get("gpu").value() == Blocked.Entropy)


def test_a_machine_missing_from_the_registry_is_released_only_on_a_view_the_shell_vouches_for() raises:
    """(ported) The shell vouches for the registry's view only once the server has
    been up for the settle time. A machine whose host the registry does not show is
    held while the view cannot be vouched for, a first complete view only starts
    the count, the count needs `unknown_hold` more, and then the machine is
    released; and each tick asked the provider whether the machine is gone."""
    var r = rig(records_of(_registered("js-missing", "i-m")), live())
    r.tick()
    run_for(r, r.scaler, REGISTRY_QUIET_NS - secs(5))
    assert_true(only_saves(r.log()), joined(r.log()))

    run_for(r, r.scaler, secs(5))
    assert_true(only_saves(r.log()), "the first complete view only starts the count")
    r.advance(mins(30) - secs(1))
    r.tick()
    assert_true(only_saves(r.log()), joined(r.log()))
    r.advance(secs(1))
    r.tick()
    r.tick()
    var log = r.log()
    assert_true(has(log, "forget:js-missing"), joined(log))
    assert_true(len(r.world[].gone_asked) > 0)
    for asked in r.world[].gone_asked:
        assert_equal(asked, "i-m")


def test_a_silent_host_that_books_nothing_is_released_and_one_that_holds_a_job_is_not() raises:
    """(ported) The work flag of a silent host. Two machines whose hosts are
    silent: the host that books nothing is, at `unknown_hold` of silence, drained
    and marked for release, then released once the mark is read back, and the step
    names it for the log, which says so; the host a live job allocation is still
    on gets no call at all, since silence frees no allocation."""
    var r = rig(
        records_of(
            _registered("js-silent-free", "i-f"),
            _registered("js-silent-working", "i-l"),
        ),
        live(),
    )
    var free = view("js-silent-free")
    free.state = HostState.Lost
    var working = view("js-silent-working")
    working.state = HostState.Awaiting
    r.world[].hosts = [free^, working^]
    r.world[].live = [allocation("j-silent", "js-silent-working")]
    r.tick()
    r.advance(mins(30) - secs(1))
    r.tick()
    assert_true(only_saves(r.log()), joined(r.log()))

    r.advance(secs(1))
    r.tick()
    var log = r.log()
    assert_true(only_saves(head_of(log, len(log) - 3)), joined(log))
    assert_log(
        tail_of(log, 3),
        texts("save", "Drain:js-silent-free", "ReleaseHost:js-silent-free"),
    )
    assert_equal(len(r.scaler.state().silent_released), 0)

    r.advance(secs(5))
    r.tick()
    var released = r.scaler.state().silent_released.copy()
    assert_equal(len(released), 1)
    assert_equal(released[0], "js-silent-free")
    assert_true(
        r.journal.contains(
            "WARN released a machine whose host was silent and booked nothing"
            " host=js-silent-free"
        ),
        joined(r.journal.lines()),
    )
    assert_true(times(r.journal, "host=js-silent-free") >= 1)
    var after = r.log()
    assert_true(has(after, "release:"), joined(after))
    assert_false(any_contains(after, "js-silent-working"), joined(after))


def test_a_machine_the_provider_no_longer_has_is_settled_when_its_host_is_silent() raises:
    """(ported) A read by id settles a machine only where the registry cannot: the
    provider is asked about a registered machine whose host is lost, and when it
    says gone its network device is forgotten and its host removed; it is not
    asked about a machine whose host is live."""
    var r = rig(
        records_of(
            _registered("js-gone-lost", "i-gone"),
            _registered("js-gone-live", "i-live"),
        ),
        live(),
    )
    var lost = view("js-gone-lost")
    lost.state = HostState.Lost
    r.world[].live = [allocation("j-gone", "js-gone-lost")]
    r.world[].hosts = [lost^, view("js-gone-live")]
    r.world[].gone = texts("i-gone", "i-live")
    r.tick()
    assert_log(r.world[].gone_asked, texts("i-gone"))
    var log = r.log()
    assert_true(has(log, "forget:js-gone-lost"), joined(log))
    assert_true(has(log, "remove:js-gone-lost"), joined(log))
    assert_false(any_contains(log, "js-gone-live"), joined(log))


def test_a_planned_launch_is_kept_while_the_provider_holds_a_call_for_it() raises:
    """(ported) The shell tells the step which acquire ids the provider holds a
    call for. A launch told to wait that no request waits for any more is
    forgotten; the same launch is kept, untouched, while the provider holds an
    unresolved call for its acquire id."""
    var planned = record("js-planned", Phase.Planned)
    planned.retry_at = Optional[Millis](Millis.new(START + 600_000))
    var kept = rig(records_of(planned.copy()), live())
    kept.world[].unresolved = [planned.acquire.value().copy()]
    kept.tick()
    assert_equal(len(kept.log()), 0)
    assert_equal(len(kept.scaler.state().records.instances), 1)

    var dropped = rig(records_of(planned^), live())
    dropped.tick()
    assert_equal(len(dropped.scaler.state().records.instances), 0)
    assert_true(has(dropped.log(), "forget:js-planned"), joined(dropped.log()))


def test_a_machine_is_not_released_while_a_job_allocation_is_on_its_host() raises:
    """(ported) A machine is not released while a job allocation is on its host,
    read just before the release, though the tick read the job tables without it:
    the host of a machine whose release is under way is placed a job after the
    records were written. No release is sent that tick, the refusal is logged, and
    the release goes out at the first tick after the allocation is freed."""
    var r = rig(records_of(record("js-job-late", Phase.Booting)), live())
    r.advance(mins(16))
    r.tick()
    r.advance(mins(5))
    var said = times(r.journal, "the host holds a job allocation")
    var late = List[AllocationRecord]()
    late.append(allocation("j-late", "js-job-late"))
    r.world[].after_save_live = Optional[List[AllocationRecord]](late^)
    r.tick()
    assert_equal(count_prefix(r.log(), "release:"), 0)
    assert_true(times(r.journal, "the host holds a job allocation") > said)

    r.world[].live.clear()
    r.advance(secs(5))
    r.tick()
    assert_equal(count_prefix(r.log(), "release:"), 1)


def test_a_release_the_provider_does_not_confirm_is_said() raises:
    """(ported) What is said of a release the provider does not carry out: a
    refused release and one with no answer are each logged at every tick, and a
    record that has been releasing for longer than the boot timeout and the hold
    together is an alert, said once, shown in the scaler's alerts."""
    var host = String("js-stuck-release")
    var stuck = record(host, Phase.Releasing)
    stuck.since = Millis.new(START)
    var r = rig(records_of(stuck^), live())
    r.world[].release_answer = Optional[Released](Released.Refused(Claim.Foreign))
    r.tick()
    assert_equal(times_on(r.journal, host, "the provider refused to release the machine"), 1)
    assert_equal(len(r.scaler.alerts()), 0)

    r.world[].release_answer = Optional[Released](Released.Unknown())
    r.advance(mins(60))
    for _ in range(2):
        r.tick()
    assert_true(times_on(r.journal, host, "the provider gave no answer to a release") >= 2)
    var alert = "a machine whose release the provider does not confirm"
    assert_equal(times_on(r.journal, host, alert), 1)
    assert_equal(len(r.scaler.alerts()), 1)


def test_a_host_that_has_not_announced_itself_again_is_not_condemned_as_short() raises:
    """(ported) A booting machine whose host was put back after a restart and has
    not announced itself again (a job allocation is on it) is not condemned as
    short: it reaches the step with no shape, and a host with no shape is below
    nothing, where the pool's floor would be below every offer."""
    var r = rig(records_of(record("js-awaiting-shape", Phase.Booting)), live())
    var waiting = view("js-awaiting-shape")
    waiting.state = HostState.Awaiting
    waiting.claim = None
    r.world[].live = [allocation("j-awaiting", "js-awaiting-shape")]
    var unknown = view("js-awaiting-unknown")
    unknown.state = HostState.Awaiting
    unknown.claim = None
    r.world[].hosts = [waiting^, unknown^]
    r.tick()
    var state = r.scaler.state()
    assert_true(state.records.instances[0].phase == Phase.Registered)
    assert_false(state.records.instances[0].condemned)
    assert_equal(len(state.records.cooldowns), 0)


def main() raises:
    test_a_failed_save_carries_out_no_later_action()
    print("test_a_failed_save_carries_out_no_later_action: PASS")
    test_a_step_gets_one_fresh_value_for_each_launch_it_may_make()
    print("test_a_step_gets_one_fresh_value_for_each_launch_it_may_make: PASS")
    test_a_machine_missing_from_the_registry_is_released_only_on_a_view_the_shell_vouches_for()
    print("test_a_machine_missing_from_the_registry_is_released_only_on_a_view_the_shell_vouches_for: PASS")
    test_a_silent_host_that_books_nothing_is_released_and_one_that_holds_a_job_is_not()
    print("test_a_silent_host_that_books_nothing_is_released_and_one_that_holds_a_job_is_not: PASS")
    test_a_machine_the_provider_no_longer_has_is_settled_when_its_host_is_silent()
    print("test_a_machine_the_provider_no_longer_has_is_settled_when_its_host_is_silent: PASS")
    test_a_planned_launch_is_kept_while_the_provider_holds_a_call_for_it()
    print("test_a_planned_launch_is_kept_while_the_provider_holds_a_call_for_it: PASS")
    test_a_machine_is_not_released_while_a_job_allocation_is_on_its_host()
    print("test_a_machine_is_not_released_while_a_job_allocation_is_on_its_host: PASS")
    test_a_release_the_provider_does_not_confirm_is_said()
    print("test_a_release_the_provider_does_not_confirm_is_said: PASS")
    test_a_host_that_has_not_announced_itself_again_is_not_condemned_as_short()
    print("test_a_host_that_has_not_announced_itself_again_is_not_condemned_as_short: PASS")
