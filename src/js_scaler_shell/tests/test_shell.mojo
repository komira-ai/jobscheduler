# =============================================================================
# test_shell.mojo: the scaler's shell over a fake world: what it writes first,
# what it does when a call fails, what it remembers for the next tick, and what it
# does before the first tick of a restarted server.
#
# The port of crates/js-lease-server/tests/scaler/shell.rs (sixteen tests, fourteen
# of them here: the two that start a thread or a gate are `Not ported` below) over
# the recording fake of `js_scaler_shell.testing`. Time is a `ManualClock` the test
# moves; nothing sleeps. A call that changes something is a line of the fake's log
# (`save`, `acquire:<name>`, `Drain:<host>`, `release:<name>`, `remove:<host>`,
# `forget:<host>`), in order.
#
# Not ported: `the_state_is_read_while_a_provider_call_is_blocked` as written (a
# second thread held at a gate, which is a timing race); its behaviour is
# `test_the_state_is_read_while_a_provider_call_is_blocked`, which reads the state
# from inside the fake's `list`. `the_log_lines_of_a_launch_are_the_rust_ones` has
# no Rust test (a launch logs nothing); the log lines of a tick that cannot go on
# are `test_the_log_lines_of_a_tick_that_cannot_go_on_are_the_rust_ones`.
#
# Catches: a call made before its record is on disk, a second launch for a
# request that already has a machine coming, a state that moves on although the
# file did not, a restart that leaves a host being released to say hello
# unmarked, a failed list read as an empty one (which would launch without seeing
# what exists), a launch while the checks fail, a launch from a plan pool, an
# order of calls that could cut work, a drain that ignores the job allocation on
# the host, a launch for a job a drained host could serve, a list that is read
# and not used, a release on silence alone (which would terminate a machine that
# may hold work the registry cannot see), a tick that holds the lock of the
# shell's memory across a provider call, a shell that falls back to the floor for
# a host it has not heard announce, and a shell that tells the step every host has
# been heard since its hello.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostRef, HostStatus
from js_scaler import (
    Blocked,
    CooldownReason,
    Health,
    LaunchMode,
    NS_PER_MS,
    Phase,
    Records,
    Settings,
    State,
)
from js_scaler_shell.testing import (
    StdRig,
    allocation,
    assert_log,
    count_prefix,
    has,
    job,
    joined,
    live,
    mins,
    only_saves,
    position_of,
    record,
    records_of,
    rig,
    secs,
    texts,
    view,
)
from js_types import HostMark, HostState


def _first_name(state: State) -> String:
    """The name of the first machine the scaler has a record of."""
    return state.records.instances[0].name.copy()


def _no_unsafe(log: List[String]) -> Bool:
    for entry in log:
        if "UNSAFE" in entry:
            return False
    return True


def test_a_waiting_request_is_launched_once_with_its_records_written_first() raises:
    """(ported) The order of a launch: the records are written, then the acquire is
    made, and the next ticks, with the request still waiting, make no call for it
    except to write the record that the answer moved on."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.tick()
    var name = _first_name(r.scaler.state())
    var expected = texts("save", "acquire:" + name)
    assert_log(r.log(), expected)
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Launching)
    assert_true(Bool(r.world[].saved))
    assert_equal(len(r.world[].saved.value().instances), 1)

    r.advance(secs(5))
    r.tick()
    r.advance(secs(5))
    r.tick()
    var state = r.scaler.state()
    assert_equal(len(state.records.instances), 1)
    assert_true(state.records.instances[0].phase == Phase.Booting)
    assert_equal(state.records.instances[0].cloud_id.value(), "i-1")
    assert_log(r.log(), texts("save", "acquire:" + name, "save"))


def test_records_that_cannot_be_written_stop_the_tick() raises:
    """(ported) Records that cannot be written stop the tick: nothing else is
    called, the failure is counted, and the step's decision is dropped, so the
    next tick decides again from the same state and, once the disk works,
    launches once."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.world[].save_ok = False
    r.tick()
    assert_log(r.log(), texts("save"))
    assert_equal(r.scaler.save_errors(), 1)
    assert_equal(len(r.scaler.state().records.instances), 0)

    r.world[].save_ok = True
    r.tick()
    assert_equal(len(r.log()), 3)
    assert_equal(r.scaler.save_errors(), 1)
    assert_equal(len(r.scaler.state().records.instances), 1)


def test_a_restart_marks_what_was_being_released_before_anything_else() raises:
    """(ported) The records name a machine being released, one registered and one
    gone; before any tick, and so before the server admits a hello, the machine
    being released is marked ending in the registry and the others are not. The
    first tick then releases it."""
    var r = rig(
        records_of(
            record("js-leaving", Phase.Releasing),
            record("js-staying", Phase.Registered),
            record("js-gone", Phase.Gone),
        ),
        live(),
    )
    assert_log(r.log(), texts("MarkEnding:js-leaving"))

    r.world[].hosts = [view("js-leaving"), view("js-staying")]
    r.tick()
    var log = r.log()
    assert_equal(log[1], "release:")
    assert_true(_no_unsafe(log), joined(log))


def test_a_pool_whose_checks_or_list_fail_launches_nothing() raises:
    """(ported) A pool whose checks do not pass, or whose list cannot be read,
    launches nothing and says why: while the checks have not finished (`Checking`)
    and while one fails, and while the provider's list fails, though the checks
    pass."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.world[].health = Health.Checking
    r.tick()
    assert_equal(len(r.log()), 0)
    assert_true(r.scaler.state().blocked.get("gpu").value() == Blocked.Checking)

    r.world[].health = Health.Unavailable
    r.tick()
    assert_equal(len(r.log()), 0)
    assert_true(r.scaler.state().blocked.get("gpu").value() == Blocked.Unavailable)

    r.world[].health = Health.Available
    r.world[].list_fails = True
    r.tick()
    assert_equal(len(r.log()), 0)
    assert_true(r.scaler.state().blocked.get("gpu").value() == Blocked.ListFailed)

    r.world[].list_fails = False
    r.tick()
    assert_equal(len(r.log()), 2)


def test_a_plan_pool_launches_nothing() raises:
    """(ported) A pool in `plan` mode calls nothing and writes nothing however
    long it runs and however much waits: no acquire, no record. It shows what it
    would launch, and that it is in plan."""
    var plan = live()
    plan.launch = LaunchMode.Plan
    var r = rig(Records(), plan^)
    r.world[].queued = [job("r1"), job("r2")]
    for _ in range(5):
        r.tick()
        r.advance(mins(1))
    assert_equal(len(r.log()), 0)
    assert_false(Bool(r.world[].saved))
    var state = r.scaler.state()
    assert_equal(len(state.records.instances), 0)
    assert_true(state.blocked.get("gpu").value() == Blocked.Plan)
    assert_equal(len(state.plan), 1)
    assert_equal(state.plan[0].offer, "a10")


def test_a_machine_is_launched_registered_idle_drained_released_and_removed() raises:
    """(ported) A machine's whole life through the shell, over a registry that
    marks the way the real one does: launched, booted, registered, idle for the
    idle time, drained, marked releasing, terminated, read back terminating and
    then gone, removed from the registry and forgotten. No release is made of a
    host that is not marked releasing and quiet, the removal is after the last
    release, and no tick after that calls anything."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.tick()
    r.tick()
    var name = _first_name(r.scaler.state())
    r.world[].queued.clear()
    r.world[].hosts = [view(name)]
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)

    r.advance(mins(10) - secs(1))
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    r.advance(secs(1))
    for _ in range(8):
        r.tick()
        r.advance(secs(5))
    var state = r.scaler.state()
    assert_true(state.records.instances[0].phase == Phase.Gone)
    var log = r.log()
    var drain = position_of(log, "Drain:" + name)
    var release_host = position_of(log, "ReleaseHost:" + name)
    var release = position_of(log, "release:" + name)
    var remove = position_of(log, "remove:" + name)
    assert_true(drain >= 0 and release_host >= 0 and release >= 0 and remove >= 0, joined(log))
    assert_true(drain < release_host and release_host < release)
    assert_true(release < remove)
    assert_true(has(log, "forget:" + name))
    assert_equal(count_prefix(log, "release:"), 2)
    assert_true(_no_unsafe(log), joined(log))
    assert_equal(len(r.world[].hosts), 0)
    assert_equal(len(r.world[].machines), 0)

    var before = len(r.log())
    r.tick()
    assert_equal(len(r.log()), before)


def test_a_busy_host_is_kept_and_a_drained_host_is_taken_back_for_a_request() raises:
    """(ported) A host that holds work is not drained and one that a request fits
    is taken back: a registered host with a live job allocation is left alone for
    any time; a drained host that a queued job arrives for is undrained and no
    machine is launched for it."""
    var r = rig(records_of(record("js-held", Phase.Registered)), live())
    r.world[].hosts = [view("js-held")]
    r.world[].live = [allocation("j-held", "js-held")]
    r.tick()
    r.advance(mins(60))
    r.tick()
    assert_equal(len(r.log()), 0)

    r.world[].live.clear()
    r.tick()
    r.advance(mins(10))
    r.tick()
    assert_log(r.log(), texts("save", "Drain:js-held"))
    assert_true(r.world[].hosts[0].mark.value() == HostMark.Draining)

    r.world[].queued = [job("r1")]
    r.tick()
    var log = r.log()
    assert_equal(log[len(log) - 1], "Undrain:js-held")
    assert_equal(count_prefix(log, "acquire:"), 0)
    assert_false(Bool(r.world[].hosts[0].mark))


def test_the_providers_list_reaches_the_step() raises:
    """(ported) A machine the provider lists as terminated is released whatever
    the registry says, the list's status reaches the step, and a machine the shell
    has never heard of is adopted as an orphan, counted and left alone."""
    var r = rig(records_of(record("js-lost", Phase.Registered)), live())
    r.world[].hosts = [view("js-lost")]
    r.world[].machines = [
        Held(
            id=HostRef("i-9"),
            acquire=String("gpu-js-lost"),
            name=Optional[String]("js-lost"),
            offer=String("a10"),
            zone=Optional[String]("z1"),
            status=HostStatus.Terminated(),
            ends_unix_seconds=Optional[UInt64](),
        ),
        Held(
            id=HostRef("i-77"),
            acquire=String("stranger"),
            name=Optional[String](),
            offer=String("a10"),
            zone=Optional[String]("z1"),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        ),
    ]
    r.tick()
    var state = r.scaler.state()
    assert_equal(len(state.records.instances), 2)
    assert_true(state.records.instances[0].phase == Phase.Releasing)
    assert_true(state.records.instances[1].phase == Phase.Orphan)
    assert_true(has(r.log(), "release:js-lost"), joined(r.log()))


def test_silent_hosts_that_hold_jobs_and_hosts_it_did_not_launch_are_left_alone() raises:
    """(ported) Hosts the scaler must leave alone are left alone, whatever the
    registry says of them: two machines of the pool whose hosts are silent (lost,
    and waiting to say hello again after a restart) and still hold a job
    allocation are held and never released on their silence, however long, and
    hosts it did not launch (set aside for a request, held, finishing runs) are
    not drained or released."""
    var r = rig(
        records_of(
            record("js-lost", Phase.Registered),
            record("js-waiting", Phase.Registered),
        ),
        live(),
    )
    var lost = view("js-lost")
    lost.state = HostState.Lost
    var awaiting = view("js-waiting")
    awaiting.state = HostState.Awaiting
    r.world[].live = [
        allocation("j-lost", "js-lost"),
        allocation("j-waiting", "js-waiting"),
    ]
    var reserved = view("other-1")
    reserved.mark = Optional[HostMark](HostMark.Reserved)
    var held = view("other-2")
    held.mark = Optional[HostMark](HostMark.Held)
    var finishing = view("other-3")
    finishing.releasing = True
    r.world[].hosts = [lost^, awaiting^, reserved^, held^, finishing^]
    r.tick()
    r.advance(mins(600))
    r.tick()
    assert_true(only_saves(r.log()), joined(r.log()))
    for each in r.scaler.state().records.instances:
        assert_true(each.phase == Phase.Registered)


def test_the_state_is_read_while_a_provider_call_is_blocked() raises:
    """(ported, no second thread) The scaler's state and its count of failed saves,
    which the status page and the checks read, are answered while a tick is inside
    a provider's call: the fake reads both from inside its `list` and its
    `acquire`, and each read finishes."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.world[].probe = True
    r.tick()
    var probes = r.world[].probes.copy()
    assert_true(len(probes) >= 2)
    assert_equal(probes[0].call, "list")
    assert_equal(len(probes[0].state.records.instances), 0)
    assert_equal(probes[0].save_errors, 0)
    var acquire = -1
    for i in range(len(probes)):
        if probes[i].call == "acquire":
            acquire = i
    assert_true(acquire >= 1)
    # The memory is swapped in at the end of the tick, so a reader inside the
    # provider's call still sees the records of the tick before.
    assert_equal(len(probes[acquire].state.records.instances), 0)
    assert_equal(len(r.scaler.state().records.instances), 1)


def test_an_unannounced_host_reaches_the_step_with_no_shape() raises:
    """(ported) A live host which has announced no shape reaches the step with
    none, not with the pool's floor: a host that announced a shape which fits the
    waiting request covers it and nothing is launched, and the same host
    unannounced covers nothing, so a machine is launched for the request."""
    var announced = rig(Records(), live())
    announced.world[].hosts = [view("js-announced")]
    announced.world[].queued = [job("r1")]
    announced.tick()
    assert_equal(len(announced.log()), 0)

    var silent = rig(Records(), live())
    var unannounced = view("js-unannounced")
    unannounced.claim = None
    silent.world[].hosts = [unannounced^]
    silent.world[].queued = [job("r1")]
    silent.tick()
    var log = silent.log()
    assert_equal(len(log), 2)
    assert_equal(log[0], "save")
    assert_true(log[1].startswith("acquire:"), joined(log))


def _hello_admitted(heard: Bool) raises -> StdRig:
    """A rig whose machine was launched at the start of the clock, said hello and
    has not been heard from since: the host reads silent, and
    `heard_since_hello` is `heard`."""
    var lost = record("js-lost", Phase.Registered)
    lost.seen_live = False
    var r = rig(records_of(lost^), live())
    var host = view("js-lost")
    host.state = HostState.Lost
    host.heard_since_hello = heard
    r.world[].hosts = [host^]
    return r^


def test_a_lost_welcome_is_released_at_boot_timeout() raises:
    """(ported) A machine whose hello was admitted but whose Welcome was lost, so
    it never heartbeats, is left alone until `boot_timeout` after its launch and is
    then released with the boot-failure cooldown started."""
    var r = _hello_admitted(False)
    var boot_timeout = live().boot_timeout
    r.advance(boot_timeout - NS_PER_MS)
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    assert_equal(len(r.scaler.state().records.cooldowns), 0)

    r.advance(NS_PER_MS)
    r.tick()
    var state = r.scaler.state()
    assert_true(state.records.instances[0].phase == Phase.Releasing)
    assert_true(state.records.cooldowns.get("gpu").value().reason == CooldownReason.BootFailed)


def test_a_host_heard_since_its_hello_is_not_released_at_boot_timeout() raises:
    """(ported) The same silent host, once it has heartbeated since its hello, is
    not released at `boot_timeout`."""
    var r = _hello_admitted(True)
    r.advance(live().boot_timeout)
    r.tick()
    var state = r.scaler.state()
    assert_true(state.records.instances[0].phase == Phase.Registered)
    assert_equal(len(state.records.cooldowns), 0)


def test_the_log_lines_of_a_tick_that_cannot_go_on_are_the_rust_ones() raises:
    """(new) What an operator reads when a tick cannot go on, word for word: the
    records that cannot be written, the job tables that cannot be read, the
    provider's list that cannot be had, each as a warning with the reason after
    the text."""
    var saving = rig(Records(), live())
    saving.world[].queued = [job("r1")]
    saving.world[].save_ok = False
    saving.tick()
    assert_true(
        saving.journal.contains(
            "WARN cannot write the scaler's records; nothing else is done this"
            " tick why=the disk is full"
        ),
        joined(saving.journal.lines()),
    )

    var tables = rig(Records(), live())
    tables.world[].jobs_fail = True
    tables.tick()
    var found = False
    for line in tables.journal.lines():
        if "cannot read the job tables; the scaler does nothing this tick" in line:
            found = True
            assert_true(line.startswith("WARN "), line)
            assert_true("the job tables are gone" in line, line)
    assert_true(found)

    var listing = rig(Records(), live())
    listing.world[].list_fails = True
    listing.tick()
    assert_true(
        listing.journal.contains(
            "WARN cannot list the provider's machines; nothing is launched"
            " err=the list failed"
        ),
        joined(listing.journal.lines()),
    )


def main() raises:
    test_a_waiting_request_is_launched_once_with_its_records_written_first()
    print("test_a_waiting_request_is_launched_once_with_its_records_written_first: PASS")
    test_records_that_cannot_be_written_stop_the_tick()
    print("test_records_that_cannot_be_written_stop_the_tick: PASS")
    test_a_restart_marks_what_was_being_released_before_anything_else()
    print("test_a_restart_marks_what_was_being_released_before_anything_else: PASS")
    test_a_pool_whose_checks_or_list_fail_launches_nothing()
    print("test_a_pool_whose_checks_or_list_fail_launches_nothing: PASS")
    test_a_plan_pool_launches_nothing()
    print("test_a_plan_pool_launches_nothing: PASS")
    test_a_machine_is_launched_registered_idle_drained_released_and_removed()
    print("test_a_machine_is_launched_registered_idle_drained_released_and_removed: PASS")
    test_a_busy_host_is_kept_and_a_drained_host_is_taken_back_for_a_request()
    print("test_a_busy_host_is_kept_and_a_drained_host_is_taken_back_for_a_request: PASS")
    test_the_providers_list_reaches_the_step()
    print("test_the_providers_list_reaches_the_step: PASS")
    test_silent_hosts_that_hold_jobs_and_hosts_it_did_not_launch_are_left_alone()
    print("test_silent_hosts_that_hold_jobs_and_hosts_it_did_not_launch_are_left_alone: PASS")
    test_the_state_is_read_while_a_provider_call_is_blocked()
    print("test_the_state_is_read_while_a_provider_call_is_blocked: PASS")
    test_an_unannounced_host_reaches_the_step_with_no_shape()
    print("test_an_unannounced_host_reaches_the_step_with_no_shape: PASS")
    test_a_lost_welcome_is_released_at_boot_timeout()
    print("test_a_lost_welcome_is_released_at_boot_timeout: PASS")
    test_a_host_heard_since_its_hello_is_not_released_at_boot_timeout()
    print("test_a_host_heard_since_its_hello_is_not_released_at_boot_timeout: PASS")
    test_the_log_lines_of_a_tick_that_cannot_go_on_are_the_rust_ones()
    print("test_the_log_lines_of_a_tick_that_cannot_go_on_are_the_rust_ones: PASS")
