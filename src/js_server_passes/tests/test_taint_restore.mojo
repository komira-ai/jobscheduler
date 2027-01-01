# =============================================================================
# test_taint_restore.mojo: the taint rows of the job store put back on the host
# bindings at start, in a file and in the store; a refusal when the rows cannot
# be read or deleted or the bindings cannot be written; the taint another
# server stored that a save takes into the registry; the stored taint or cordon
# put back on a host the registry did not know; and the operator's clear of a
# host that has no taint or that the registry does not hold. Every clock is
# manual; nothing sleeps.
#
# The port of crates/js-lease-server/src/agents_taints_tests.rs: the three tests
# a_taint_row_the_binding_lacks_is_put_on_it_and_a_held_taint_stands, the_
# restored_taints_are_committed_to_the_store_in_one_transaction and a_taint_
# table_that_cannot_be_read_or_bindings_that_cannot_be_committed_refuse_the_
# start; and tests of `take_in`, `put_back`, `keep_taints` and `clear_taint`
# whose Rust counterparts are reached through the server's heartbeat.
#
# Differences from the Rust tests: the refusals are `BindingError`s that do not
# carry the job service's flag (the flag is named by the caller that starts the
# server); what a server logs is the lines of the `LogSink` the functions are
# given.
#
# Catches a row that replaces the taint a binding holds, a host with no binding
# that fails the start, loses its row or is skipped without a word, a row
# deleted while the bindings do not hold its taint, a taint that is put on the
# binding in memory only, one transaction per host, a write repeated at every
# start, a failure taken as no rows, a start that goes on with taints it could
# not keep, rows lost to a failed delete, a save that puts a binding without
# the taint another server stored over the row that holds it, and a clear that
# answers a taint for a host that has none.
# =============================================================================

from std.memory import ArcPointer
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import HOST_JOB_TAINT, JobId
from js_jobs._log import LogSink
from js_jobs_suite.shared import Shared
from js_registry import Binding
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap
from js_server_passes.binding_file import load
from js_server_passes.binding_store import BindingStore
from js_server_passes.binding_value import BindingError
from js_server_passes.taints import clear_taint, keep_taints, put_back, restore_job_taints, save_bindings, take_in
from js_server_passes.testing import Tables, placed, tables
from js_server_passes.testing_engine import GIB, JOIN, Rig, config_of, hello_of, pool, rig_of
from js_server_passes.testing_place import booked, on_the_machine
from js_server_passes.testing_rig import Under
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId
from js_types.cordon import Cordon
from js_wire import Taint

comptime _Keeper = BindingStore[Under, ManualClock]
comptime _Held = OrderedMap[HostId, Binding]


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _host_job(job: String) -> Taint:
    """The taint a host job `job` leaves."""
    return Taint(String(HOST_JOB_TAINT), Optional[String](job.copy()), None)


def _residue() -> Taint:
    return Taint(String("residue"), None, None)


def _binding(taint: Optional[Taint]) -> Binding:
    return Binding(Credential.of_token("token"), None).with_taint(taint.copy())


def _bindings(taint: Optional[Taint]) raises -> _Held:
    """The bindings of `host-a` (no taint) and `host-b` (`taint`)."""
    var out = _Held()
    out.insert(_host("host-a"), _binding(None))
    out.insert(_host("host-b"), _binding(taint))
    return out^


def _is_bindings(got: _Held, want: _Held) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got.key_at(i) == want.key_at(i), "the host")
        assert_true(got.value_at(i) == want.value_at(i), "the binding")


def _same_taint(got: Optional[Taint], want: Taint) raises:
    assert_true(Bool(got), "a taint is held")
    assert_equal(got.value().reason, want.reason)
    assert_true(got.value().run_id == want.run_id, "the run id")
    assert_true(got.value().check == want.check, "the check")


def _kept_store() raises -> ArcPointer[Under]:
    """A store for the host bindings that can fail a commit."""
    var clock = ManualClock()
    return ArcPointer[Under](Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock))))


def _host_jobs_placed() raises -> Tables:
    """Job tables where `job-a`, `job-b` and `job-c` ran on the machine itself,
    placed on `host-a`, `host-b` and `host-c`."""
    var rig = tables()
    _ = placed(rig.jobs, "job-a", "host-a", on_the_machine(1), booked(1))
    _ = placed(rig.jobs, "job-b", "host-b", on_the_machine(1), booked(1))
    _ = placed(rig.jobs, "job-c", "host-c", on_the_machine(1), booked(1))
    return rig^


def _rows(rig: Tables) raises -> List[String]:
    """The hosts that have a taint row."""
    var out = List[String]()
    for host in rig.jobs.host_taints().keys():
        out.append(String(host.as_str()))
    return out^


def _said(log: LogSink, message: String) -> List[String]:
    """The lines of `log` that hold `message`."""
    var out = List[String]()
    for line in log.lines():
        if message in line:
            out.append(line.copy())
    return out^


def _server() raises -> Rig:
    """The agent side of a server whose registry holds `host-a`."""
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    var r = rig_of(config_of(pool(2, 8000, ""), extra), Optional[List[ProviderId]]())
    r.hello(hello_of("host-a", 16_000, 32 * GIB))
    return r^


def test_a_taint_row_the_binding_lacks_is_put_on_it_and_a_held_taint_stands() raises:
    """In file mode a taint row whose host's binding holds none is put on the
    binding (reason `host-job`, run id the job's id); a binding that holds a
    taint keeps it; a row of a host with no binding is skipped, logged with its
    host and job, makes no binding and is kept; the rows of the hosts with a
    binding are deleted, and the file holds the bindings as merged."""
    var dir = realpath(mkdtemp())
    var path = dir + "/bindings"
    var log = LogSink.capturing()
    var rig = _host_jobs_placed()
    var held = _bindings(Optional[Taint](_residue()))
    var keeper = _Keeper(path, held.copy(), ManualClock())
    restore_job_taints(rig.jobs, keeper, held, log)
    var said = _said(log, "its taint is not restored")
    assert_equal(len(said), 1)
    assert_true("host=host-c" in said[0], said[0])
    assert_true("job=job-c" in said[0], said[0])
    assert_true("a host job tainted a host with no binding" in said[0], said[0])
    assert_equal(len(held), 2)
    _same_taint(held.get(_host("host-a")).value().taint(), _host_job("job-a"))
    _same_taint(held.get(_host("host-b")).value().taint(), _residue())
    var rows = _rows(rig)
    assert_equal(len(rows), 1)
    assert_equal(rows[0], "host-c")
    _is_bindings(load(path), held)
    assert_equal(len(_said(log, "is put back on the host's binding")), 1)


def test_the_restored_taints_are_committed_to_the_store_in_one_transaction() raises:
    """In the store the bindings that gain a taint are committed in one
    transaction, and read back as the next start reads them; a second
    reconcile has nothing to write and commits nothing."""
    var kept = _kept_store()
    var keeper = _Keeper.in_store(kept.copy(), ManualClock())
    var rig = _host_jobs_placed()
    var held = _bindings(None)
    var before = kept[].commit_stats().txns
    restore_job_taints(rig.jobs, keeper, held, LogSink.capturing())
    assert_equal(kept[].commit_stats().txns, before + 1)

    var read = _Keeper.in_store(kept.copy(), ManualClock()).written.bindings.copy()
    assert_equal(len(read), 2)
    _same_taint(read.get(_host("host-a")).value().taint(), _host_job("job-a"))
    _same_taint(read.get(_host("host-b")).value().taint(), _host_job("job-b"))
    restore_job_taints(rig.jobs, keeper, held, LogSink.capturing())
    assert_equal(kept[].commit_stats().txns, before + 1)


def test_a_taint_table_that_cannot_be_read_or_bindings_that_cannot_be_committed_refuse_the_start() raises:
    """A start is refused when the taint rows cannot be read, when the bindings
    cannot be committed (leaving the bindings as they were: the store holds none
    of them) and when the rows cannot be deleted (the rows stay), and the same
    call succeeds once the store works."""
    var kept = _kept_store()
    var keeper = _Keeper.in_store(kept.copy(), ManualClock())
    var rig = _host_jobs_placed()
    var held = _bindings(None)
    var log = LogSink.capturing()

    rig.store[].fail_read_after(0)
    var unread = String()
    try:
        restore_job_taints(rig.jobs, keeper, held, log)
    except e:
        unread = e.message.copy()
    assert_true("injected" in unread, unread)
    _is_bindings(held, _bindings(None))

    kept[].fail_next()
    var unwritten = String()
    try:
        restore_job_taints(rig.jobs, keeper, held, log)
    except e:
        unwritten = e.message.copy()
    assert_true(unwritten.startswith("cannot write the host bindings: "), unwritten)
    _is_bindings(held, _bindings(None))
    assert_equal(len(_Keeper.in_store(kept.copy(), ManualClock()).written.bindings), 0)

    rig.store[].fail_next()
    var undeleted = String()
    try:
        restore_job_taints(rig.jobs, keeper, held, log)
    except e:
        undeleted = e.message.copy()
    assert_true("injected" in undeleted, undeleted)
    assert_equal(len(_rows(rig)), 3)

    restore_job_taints(rig.jobs, keeper, held, log)
    assert_equal(len(_rows(rig)), 1)
    _same_taint(held.get(_host("host-a")).value().taint(), _host_job("job-a"))


def test_a_taint_another_server_stored_is_taken_into_the_registry_by_a_save() raises:
    """A save of a binding whose row another server wrote since this one read it
    is not made: the taint that server stored is taken into the registry and
    logged, and the bindings are then written; a host the registry does not hold
    has its stored taint put back instead."""
    var kept = _kept_store()
    var keeper = _Keeper.in_store(kept.copy(), ManualClock())
    var rival = _Keeper.in_store(kept.copy(), ManualClock())
    var r = _server()
    var registry = r.registry()
    var log = LogSink.capturing()
    assert_true(save_bindings(keeper, registry, log), "the first save")

    _ = rival.stored(_host("host-a"))
    var change = rival.change(_host("host-a"), _binding(Optional[Taint](_residue())))
    var revision = rival.commit_taint(change, None)
    rival.applied(change, revision)

    _ = registry.set_cordon(
        _host("host-a"), Optional[Cordon[UInt64]](Cordon[UInt64](until=60_000_000_000, holder=None))
    )
    assert_true(save_bindings(keeper, registry, log), "the save that lost")
    var taken = _said(log, "a taint another server stored is taken into the registry")
    assert_equal(len(taken), 1)
    assert_true("host=host-a" in taken[0], taken[0])
    assert_true('when=save' in taken[0], taken[0])
    _same_taint(registry.own_host(_host("host-a")).value().host.taint.copy(), _residue())

    # A host the registry does not hold is put back from the binding.
    var away = _binding(Optional[Taint](Taint(String("residue"), Optional[String]("run-9"), Optional[String]("tmp"))))
    away = away^.with_cordon(Optional[UInt64](UInt64.MAX))
    take_in(registry, _host("host-z"), away, "hello", log)
    var back = _said(log, "a host's stored taint or cordon is put back")
    assert_equal(len(back), 1)
    assert_true("host=host-z" in back[0], back[0])
    assert_true('when=hello' in back[0], back[0])
    assert_true('reason="residue"' in back[0], back[0])
    assert_true('check="tmp"' in back[0], back[0])
    assert_true('run_id="run-9"' in back[0], back[0])
    assert_true("cordon_until_ms=" + String(UInt64.MAX) in back[0], back[0])
    _same_taint(registry.own_host(_host("host-z")).value().host.taint.copy(), _residue_run())

    # A host the registry holds, with a taint of its own, keeps it.
    take_in(registry, _host("host-z"), _binding(Optional[Taint](_residue())), "hello", log)
    assert_equal(len(_said(log, "a taint another server stored is taken into the registry")), 1)


def _residue_run() -> Taint:
    return Taint(String("residue"), Optional[String]("run-9"), Optional[String]("tmp"))


def test_a_binding_with_neither_a_taint_nor_a_cordon_is_not_put_back() raises:
    """A binding with no taint and no cordon still to run puts nothing on the
    registry and logs nothing."""
    var r = _server()
    var log = LogSink.capturing()
    put_back(r.registry(), _host("host-q"), _binding(None), "start", log)
    assert_false(Bool(r.registry().own_host(_host("host-q"))), "the host is not held")
    assert_equal(len(log.lines()), 0)


def test_a_failed_save_names_every_host_it_left_to_the_next_tick() raises:
    """A save that fails leaves the taint rows, and the line says every host
    and job whose taint is left to the next tick."""
    var kept = _kept_store()
    var keeper = _Keeper.in_store(kept.copy(), ManualClock())
    var r = _server()
    var log = LogSink.capturing()
    var hosts = List[Tuple[HostId, JobId]]()
    hosts.append((_host("host-a"), JobId.parse("job-a")))
    hosts.append((_host("host-b"), JobId.parse("job-b")))
    kept[].fail_next()
    keep_taints(keeper, r.registry(), r.jobs[], hosts, log)
    var said = _said(log, "is not written to the binding")
    assert_equal(len(said), 1)
    assert_true("[(host-a, job-a), (host-b, job-b)]" in said[0], said[0])
    assert_equal(len(_said(log, "cannot save the host bindings")), 1)


def test_the_clear_of_a_host_with_no_taint_or_that_is_not_held_writes_nothing() raises:
    """The operator's clear of a host the registry does not hold is refused, and
    of a host that has no taint answers none, saving the bindings all the same."""
    var kept = _kept_store()
    var keeper = _Keeper.in_store(kept.copy(), ManualClock())
    var r = _server()
    var log = LogSink.capturing()
    var refused = String()
    var stranger = _host("host-z")
    try:
        _ = clear_taint(keeper, r.registry(), stranger, log)
    except e:
        refused = e.message.copy()
    assert_equal(refused, "the registry does not hold the host")

    var commits = kept[].commit_stats().txns
    var cleared = clear_taint(keeper, r.registry(), _host("host-a"), log)
    assert_false(Bool(cleared), "no taint to clear")
    assert_equal(kept[].commit_stats().txns, commits + 1)
    assert_equal(len(_said(log, "a host's taint is cleared")), 0)


def main() raises:
    test_a_taint_row_the_binding_lacks_is_put_on_it_and_a_held_taint_stands()
    test_the_restored_taints_are_committed_to_the_store_in_one_transaction()
    test_a_taint_table_that_cannot_be_read_or_bindings_that_cannot_be_committed_refuse_the_start()
    test_a_taint_another_server_stored_is_taken_into_the_registry_by_a_save()
    test_a_binding_with_neither_a_taint_nor_a_cordon_is_not_put_back()
    test_a_failed_save_names_every_host_it_left_to_the_next_tick()
    test_the_clear_of_a_host_with_no_taint_or_that_is_not_held_writes_nothing()
    print("test_taint_restore: PASS")
