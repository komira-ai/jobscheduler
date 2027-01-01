# =============================================================================
# test_jobs_taint.mojo: the taint a host job leaves on its host, on the server's
# side: written in the commit that places the job and then on the registry and
# the host's binding, closing the host to every other job while the host job
# itself starts and ends, kept across a restart and a hello, and the capability
# that decides which hosts a host job may go to. Every clock is manual; nothing
# sleeps.
#
# The port of crates/js-lease-server/src/sched/jobs_taint_tests.rs: the nine
# tests the_taint_is_recorded_in_the_commit_that_places_a_host_job, a_tainted_
# host_takes_no_other_job_but_finishes_the_host_job, a_host_job_is_sent_only_to_
# a_host_that_reports_host_jobs, the_first_taint_reason_stands, a_failed_binding_
# write_is_written_by_the_next_save, the_taint_survives_a_server_restart_and_a_
# hello, a_host_job_taint_survives_a_beat_that_says_the_agent_holds_none, a_live_
# tainted_host_is_logged_once_across_passes_with_its_reason and an_awaiting_
# tainted_host_is_logged_only_once_it_is_live.
#
# Differences from the Rust tests:
# - A server is a `testing_engine.Rig` with a `BindingStore` beside it, over a
#   store of its own for the bindings (`kept`), as the Rust rig's `with_kept`
#   does; `keep_taints`, `save_bindings` and `clear_taint` are the functions of
#   `taints`, called with those parts. A beat is `beat.heartbeat` followed by
#   the pass over the queued jobs, whose tainted hosts the test hands to
#   `keep_taints`, where Rust's `Rig::beat` does both.
# - The taint a host reports in a beat (`the_first_taint_reason_stands`) is not
#   written to the binding by `beat.heartbeat` (the keeping of a reported taint
#   is not ported), so the test asserts the registry's record and the binding
#   the placement wrote. The body of `GET /v1/hosts` (`HostList`, which no
#   Mojo module builds) is not asserted: its taint is the registry's
#   `HostView.taint`, which the test asserts as it holds `reason` and `run_id`.
# - A restart is a second `Rig` over the tables, the store and the files of the
#   first (`rig_over`), whose bindings are read from the `.agents` file in a
#   directory of its own, restored from the job store's taint rows and put back
#   on its registry (`restore_at_start`); the file is TOML written and read by
#   `binding_file`.
# - What a server logs is the lines of the `LogSink` the bindings' functions are
#   given and of the pass's `PlaceLog`, which a test reads back.
#
# Catches a taint written in a second transaction, a taint recorded for a
# placement that did not commit, a binding left without the taint, a row deleted
# before the binding holds it, a tainted host still offered to jobs or cut off
# from its own job, a host job placed on a host that cannot run it, a
# heartbeat's report that replaces the reason a host job gave, a failed binding
# write that undoes the taint or deletes the row the taint lives in alone, a
# taint held in memory only, a crash between the two writes that frees the host
# for other jobs, an agent's word that ends a taint it never held, a line per
# pass for a tainted host, and a line for a host that is not live.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.os.path import realpath
from std.testing import assert_equal, assert_true

from js_config.config import ServerConfig
from js_jobs import AllocationStep, HOST_JOB_TAINT, JobId, JobState
from js_jobs._log import LogSink
from js_jobs_suite.shared import Shared
from js_registry import Binding
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap
from js_server_passes.beat import heartbeat as serve_heartbeat
from js_server_passes.beat import record_hello
from js_server_passes.binding_file import load
from js_server_passes.binding_store import BindingStore
from js_server_passes.place import place_jobs
from js_server_passes.taints import clear_taint, keep_taints, restore_at_start, save_bindings
from js_server_passes.testing_agent import FakeAgent, starts
from js_server_passes.testing_engine import (
    GIB,
    JOIN,
    T0,
    Rig,
    Under,
    config_of,
    hello_of,
    pool,
    rig_of,
    rig_over,
)
from js_server_passes.testing_place import host, on_the_machine, queue_spec, sized, state
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId
from js_wire import Ack, HOST_JOBS_CAPABILITY, Hello, HeartbeatReply, Isolation, Outcome, Taint

comptime _Keeper = BindingStore[Under, ManualClock]
comptime _Tainted = List[Tuple[HostId, JobId]]


def _host_job_taint(job: String) -> Taint:
    """The taint a host job `job` leaves."""
    return Taint(String(HOST_JOB_TAINT), Optional[String](job.copy()), None)


def _tainted_by(name: String, job: String) raises -> Tuple[HostId, JobId]:
    """A host the pass tainted, with the job whose placement tainted it."""
    return (host(name), JobId.parse(job))


def _only(name: String, job: String) raises -> _Tainted:
    var out = _Tainted()
    out.append(_tainted_by(name, job))
    return out^


def _is_only(got: _Tainted, name: String, job: String) raises:
    """Asserts that `got` is the one host `name` tainted by `job`."""
    assert_equal(len(got), 1)
    assert_equal(String(got[0][0].as_str()), name)
    assert_equal(String(got[0][1].as_str()), job)


def _same(got: Optional[Taint], want: Optional[Taint]) raises:
    """Asserts that two optional taints are equal field for field."""
    assert_true(Bool(got) == Bool(want), "both hold a taint or neither does")
    if got:
        assert_equal(got.value().reason, want.value().reason)
        assert_true(got.value().run_id == want.value().run_id, "the run id")
        assert_true(got.value().check == want.value().check, "the check")


def _registry_taint(r: Rig, name: String) raises -> Optional[Taint]:
    """The taint the registry holds for `name`."""
    for view in r.registry().hosts():
        if view.id == host(name):
            return view.taint.copy()
    return Optional[Taint]()


def _kept_store() raises -> ArcPointer[Under]:
    """A store for the host bindings that can fail a commit."""
    var clock = ManualClock()
    return ArcPointer[Under](Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock))))


def _keeper(kept: ArcPointer[Under]) raises -> _Keeper:
    """A keeper of the bindings in `kept`."""
    return _Keeper.in_store(kept.copy(), ManualClock())


def _bound_taint(kept: ArcPointer[Under], name: String) raises -> Optional[Taint]:
    """The taint the binding of `name` holds in `kept`, read as a server reads
    it at start."""
    var made = _Keeper.in_store(kept.copy(), ManualClock())
    var binding = made.written.bindings.get(host(name))
    if binding:
        return binding.value().taint()
    return Optional[Taint]()


def _server(max_hosts: Int = 1) raises -> Rig:
    """The agent side of a server placing with `js-sched` over job tables."""
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    return rig_of(config_of(pool(max_hosts, 8000, ""), extra), Optional[List[ProviderId]]())


def _hello(name: String, host_jobs: Bool) raises -> Hello:
    """A hello of `name` reporting `per-job`, and `host-jobs` when it can run
    host jobs."""
    var said = hello_of(name, 16_000, 32 * GIB)
    _ = said.capabilities.insert("per-job", "true")
    if host_jobs:
        _ = said.capabilities.insert(String(HOST_JOBS_CAPABILITY), "true")
    said.agent_process = Optional[String]("process-" + name)
    return said^


def _register(mut r: Rig, name: String, host_jobs: Bool) raises:
    """`name` says hello: to the registry and as the row a hello writes."""
    var said = _hello(name, host_jobs)
    var welcome = r.agents.server.registry.hello(said, Credential.of_token(JOIN))
    record_hello(r.agents.server, host(name), said, welcome)
    r.sessions.append((name.copy(), welcome.epoch, welcome.session.copy()))


def _beat(mut r: Rig, agent: FakeAgent, reported: Optional[Taint] = None) raises -> HeartbeatReply:
    """A heartbeat of `agent`, reporting `reported` as a taint of its own."""
    var sent = Optional[UInt64](r.next_seq())
    var held = r.heartbeat(agent.host, None)
    var beat = agent.heartbeat(held.epoch, held.session, sent)
    beat.taint = reported.copy()
    return serve_heartbeat(r.agents.server, beat, Credential.of_token(JOIN))


def _row(r: Rig, name: String) raises -> Bool:
    """Whether the job store holds the `taint/` row of `name`."""
    return Bool(r.store[].get(String("taint/") + name))


def test_the_taint_is_recorded_in_the_commit_that_places_a_host_job() raises:
    """A host job's placement is one commit that holds the job's move to
    placed, its booked allocation and the host's taint row; the taint reaches
    the registry at once and the host's binding only after: a failed commit
    leaves the job queued with no taint row and the host untainted; the commit
    that succeeds is one transaction, after which the registry holds reason
    `host-job` with the job's id as the run id and the binding does not yet;
    writing the binding then deletes the job store's taint row; the next beat
    carries the start with host isolation."""
    var kept = _kept_store()
    var keeper = _keeper(kept)
    var r = _server()
    _register(r, "host-a", True)
    var agent = FakeAgent("host-a")
    var id = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    var log = LogSink.capturing()

    r.store[].fail_next()
    assert_equal(len(place_jobs(r.agents)), 0)
    assert_true(state(r.jobs[], "job-h") == JobState.Queued, "the job stays queued")
    assert_true(not _row(r, "host-a"), "no taint row")
    _same(_registry_taint(r, "host-a"), Optional[Taint]())

    var commits = r.store[].commit_stats().txns
    var tainted = place_jobs(r.agents)
    _is_only(tainted, "host-a", "job-h")
    assert_equal(r.store[].commit_stats().txns, commits + 1)
    assert_true(r.jobs[].get_job(id).value().state == JobState.Placed, "the job is placed")
    assert_true(r.jobs[].get_allocation(id).value().step == AllocationStep.Booked, "the allocation is booked")
    assert_true(_row(r, "host-a"), "the taint row is written")
    var taint = _host_job_taint("job-h")
    _same(_registry_taint(r, "host-a"), Optional[Taint](taint.copy()))
    _same(_bound_taint(kept, "host-a"), Optional[Taint]())

    keep_taints(keeper, r.registry(), r.jobs[], tainted, log)
    _same(_bound_taint(kept, "host-a"), Optional[Taint](taint.copy()))
    assert_true(not _row(r, "host-a"), "the taint row is deleted once the binding holds it")

    var reply = _beat(r, agent)
    var sent = starts(reply)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].job_id, "job-h")
    assert_true(sent[0].isolation == Isolation.Host, "the start is isolated by the host")


def test_a_tainted_host_takes_no_other_job_but_finishes_the_host_job() raises:
    """Once a host job is placed its host takes no other job, though a contained
    job that fits is queued, and the host job itself still goes through its life
    there: its start is sent, the host lists it starting and then running, its
    result is accepted and the job ends with it; the contained job stays queued
    afterwards too."""
    var r = _server()
    _register(r, "host-a", True)
    var agent = FakeAgent("host-a")
    var host_job = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    _ = _beat(r, agent)
    _ = place_jobs(r.agents)
    var other = queue_spec(r.jobs[], "job-c", sized(1), 0)

    var reply = _beat(r, agent)
    _ = place_jobs(r.agents)
    var sent = starts(reply)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].job_id, "job-h")
    assert_true(r.jobs[].get_job(other).value().state == JobState.Queued, "the contained job waits")
    assert_true(not r.jobs[].get_allocation(other), "it has no allocation")

    agent.take(reply)
    _ = _beat(r, agent)
    assert_true(r.jobs[].get_job(host_job).value().state == JobState.Starting, "the host job starts")
    agent.run("job-h")
    _ = _beat(r, agent)
    assert_true(r.jobs[].get_job(host_job).value().state == JobState.Running, "the host job runs")
    agent.end("job-h", Outcome.Succeeded, Optional[Int32](0))
    reply = _beat(r, agent)
    assert_equal(len(reply.job_acks), 1)
    assert_true(reply.job_acks[0].ack == Ack.Accepted, "the result is accepted")
    assert_true(r.jobs[].get_job(host_job).value().state == JobState.Succeeded, "the host job ends")

    agent.take(reply)
    _ = _beat(r, agent)
    _ = place_jobs(r.agents)
    _ = _beat(r, agent)
    _ = place_jobs(r.agents)
    assert_true(r.jobs[].get_job(other).value().state == JobState.Queued, "the contained job stays queued")
    assert_true(not r.jobs[].get_allocation(other), "it still has no allocation")


def test_a_host_job_is_sent_only_to_a_host_that_reports_host_jobs() raises:
    """A host job goes only to a host whose hello reported `host-jobs`: with a
    host that did and one that did not, the job lands on the first and only that
    one is tainted; with only the second the job stays queued, no start is sent,
    nothing is tainted and no taint row is written."""
    var r = _server(2)
    _register(r, "host-a", False)
    _register(r, "host-b", True)
    var id = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    _is_only(place_jobs(r.agents), "host-b", "job-h")
    assert_equal(String(r.jobs[].get_allocation(id).value().host.as_str()), "host-b")
    _same(_registry_taint(r, "host-a"), Optional[Taint]())
    _same(_registry_taint(r, "host-b"), Optional[Taint](_host_job_taint("job-h")))

    var plain = _server()
    _register(plain, "host-a", False)
    var agent = FakeAgent("host-a")
    var other = queue_spec(plain.jobs[], "job-h", on_the_machine(1), 0)
    for _ in range(2):
        var reply = _beat(plain, agent)
        _ = place_jobs(plain.agents)
        assert_equal(len(starts(reply)), 0)
    assert_true(plain.jobs[].get_job(other).value().state == JobState.Queued, "the job stays queued")
    assert_true(not plain.jobs[].get_allocation(other), "no allocation")
    assert_true(not _row(plain, "host-a"), "no taint row")
    _same(_registry_taint(plain, "host-a"), Optional[Taint]())


def test_the_first_taint_reason_stands() raises:
    """After a host job tainted a host, a heartbeat that reports another taint
    (`residue`) leaves `host-job` in the registry and in the host's binding,
    which names the job as the run id."""
    var kept = _kept_store()
    var keeper = _keeper(kept)
    var r = _server()
    _register(r, "host-a", True)
    var agent = FakeAgent("host-a")
    _ = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    _ = _beat(r, agent)
    var tainted = place_jobs(r.agents)
    keep_taints(keeper, r.registry(), r.jobs[], tainted, LogSink.capturing())
    var residue = Taint(String("residue"), Optional[String]("run-9"), None)
    _ = _beat(r, agent, Optional[Taint](residue^))

    var taint = _host_job_taint("job-h")
    _same(_registry_taint(r, "host-a"), Optional[Taint](taint.copy()))
    _same(_bound_taint(kept, "host-a"), Optional[Taint](taint^))
    var views = r.registry().hosts()
    assert_equal(len(views), 1)
    var listed = views[0].taint.value().copy()
    assert_equal(listed.reason, "host-job")
    assert_true(listed.run_id == Optional[String]("job-h"), "the taint names the job")


def test_a_failed_binding_write_is_written_by_the_next_save() raises:
    """A binding write that fails after the placement leaves the host tainted in
    the registry, so no other job lands on it, keeps the job store's taint row,
    and the next save of the bindings writes the taint; a failed delete of the
    row leaves it for the next try; a host with no binding keeps its row; and no
    hosts to keep writes nothing. Each failure logs what is left for later: the
    failed write that the next tick writes the taint, naming the host, and the
    failed delete that the next start deletes the row."""
    var log = LogSink.capturing()
    var kept = _kept_store()
    var keeper = _keeper(kept)
    var r = _server()
    _register(r, "host-a", True)
    _ = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    var tainted = place_jobs(r.agents)
    _is_only(tainted, "host-a", "job-h")

    var before = kept[].commit_stats().txns
    keep_taints(keeper, r.registry(), r.jobs[], _Tainted(), log)
    assert_equal(kept[].commit_stats().txns, before)

    var seen = len(log.lines())
    kept[].fail_next()
    keep_taints(keeper, r.registry(), r.jobs[], tainted, log)
    var text = String("\n").join(log.lines()[seen:])
    var said = "a host job's taint is not written to the binding; the next tick writes it"
    assert_true(said in text, text)
    assert_true("host-a" in text, text)
    _same(_bound_taint(kept, "host-a"), Optional[Taint]())
    _same(_registry_taint(r, "host-a"), Optional[Taint](_host_job_taint("job-h")))
    assert_true(_row(r, "host-a"), "the taint row stays")
    assert_true(save_bindings(keeper, r.registry(), log), "the next save writes the bindings")
    _same(_bound_taint(kept, "host-a"), Optional[Taint](_host_job_taint("job-h")))

    seen = len(log.lines())
    r.store[].fail_next()
    keep_taints(keeper, r.registry(), r.jobs[], _only("host-a", "job-h"), log)
    text = String("\n").join(log.lines()[seen:])
    said = "a host job's taint row is not deleted; the next start deletes it"
    assert_true(said in text, text)
    assert_true(_row(r, "host-a"), "the row stays after a failed delete")
    keep_taints(keeper, r.registry(), r.jobs[], _only("host-z", "job-h"), log)
    assert_true(_row(r, "host-a"), "a host with no binding keeps its row")
    keep_taints(keeper, r.registry(), r.jobs[], _only("host-a", "job-h"), log)
    assert_true(not _row(r, "host-a"), "the next try deletes the row")
    _same(_bound_taint(kept, "host-a"), Optional[Taint](_host_job_taint("job-h")))


struct _Booted(Movable):
    """A server and the keeper of its bindings."""

    var rig: Rig
    var keeper: _Keeper

    def __init__(out self, var rig: Rig, var keeper: _Keeper):
        self.rig = rig^
        self.keeper = keeper^


def _config() raises -> ServerConfig:
    """The configuration of a server placing with `js-sched`, of one machine."""
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    return config_of(pool(1, 8000, ""), extra)


def _start(dir: String, var made: Rig, log: LogSink) raises -> _Booted:
    """The server `made` over the files in `dir`: the bindings are read from the
    `.agents` file, the job store's taint rows put on them and each binding with
    a taint put back on the registry."""
    var path = dir + "/leases.toml.agents"
    var bindings = load(path)
    var keeper = _Keeper(path, bindings.copy(), made.clock.copy())
    restore_at_start(keeper, made.registry(), made.jobs[], bindings^, log)
    return _Booted(made^, keeper^)


def _boot(dir: String, log: LogSink) raises -> _Booted:
    """The agent side of a server over the files in `dir`, holding job tables
    of its own."""
    return _start(dir, rig_of(_config(), Optional[List[ProviderId]]()), log)


def _boot_again(dir: String, before: Rig, log: LogSink) raises -> _Booted:
    """The agent side of a server started again over the files in `dir` and the
    job tables, the store and its clock of `before`, with a registry and a
    placer of its own."""
    var made = rig_over(
        _config(),
        Optional[List[ProviderId]](),
        ManualClock(T0 * 1_000_000),
        before.store.copy(),
        before.store_clock.copy(),
        before.jobs.copy(),
    )
    return _start(dir, made^, log)


def _restarted_after_placing_a_host_job(binding_written: Bool) raises:
    """A server that ran a host job to its placement and stopped
    (`binding_written` says whether the binding got the taint before it did),
    started again over its files: the host is tainted `host-job` in the
    registry, and stays so through its own hello; the job store holds no taint
    row after the start (the binding does); once the bindings are saved, the
    file holds the taint."""
    var dir = realpath(mkdtemp())
    var log = LogSink.capturing()
    var cred = Credential.of_token(JOIN)
    var said = _hello("h1", True)
    var first = _boot(dir, log)
    _ = first.rig.registry().hello(said, cred)
    assert_true(save_bindings(first.keeper, first.rig.registry(), log), "the first save")
    _ = queue_spec(first.rig.jobs[], "job-h", on_the_machine(2), 0)
    var tainted = place_jobs(first.rig.agents)
    _is_only(tainted, "h1", "job-h")
    if binding_written:
        keep_taints(first.keeper, first.rig.registry(), first.rig.jobs[], tainted, log)

    var second = _boot_again(dir, first.rig, log)
    assert_equal(len(second.rig.jobs[].host_taints()), 0)
    var taint = _host_job_taint("job-h")
    _same(_registry_taint(second.rig, "h1"), Optional[Taint](taint.copy()))
    _ = second.rig.registry().hello(said, cred)
    _same(_registry_taint(second.rig, "h1"), Optional[Taint](taint.copy()))
    assert_true(save_bindings(second.keeper, second.rig.registry(), log), "the second save")
    var bindings = load(dir + "/leases.toml.agents")
    _same(bindings.get(host("h1")).value().taint(), Optional[Taint](taint^))


def test_the_taint_survives_a_server_restart_and_a_hello() raises:
    """A host job's taint survives a server restart over the same files and the
    host's own hello, both when the binding got the taint and when the server
    stopped between the placement and the binding's write (the job store's taint
    row is put on the binding at start)."""
    _restarted_after_placing_a_host_job(True)
    _restarted_after_placing_a_host_job(False)


def test_a_host_job_taint_survives_a_beat_that_says_the_agent_holds_none() raises:
    """A host job's taint outlives a clean agent: after the placement taints the
    host `host-job` and the binding holds it, a heartbeat that says `tainted`
    false (the agent holds no marker, since the server made this taint) leaves
    the taint in the registry, in the binding and in the reply's `host_taint`,
    and commits nothing; only the operator's clear ends it."""
    var kept = _kept_store()
    var keeper = _keeper(kept)
    var r = _server()
    _register(r, "host-a", True)
    var agent = FakeAgent("host-a")
    _ = queue_spec(r.jobs[], "job-h", on_the_machine(1), 0)
    var tainted = place_jobs(r.agents)
    var log = LogSink.capturing()
    keep_taints(keeper, r.registry(), r.jobs[], tainted, log)
    var taint = _host_job_taint("job-h")
    _same(_bound_taint(kept, "host-a"), Optional[Taint](taint.copy()))

    agent.tainted = Optional[Bool](False)
    var commits = kept[].commit_stats().txns
    var reply = _beat(r, agent)
    _same(reply.host_taint.copy(), Optional[Taint](taint.copy()))
    _same(_registry_taint(r, "host-a"), Optional[Taint](taint.copy()))
    _same(_bound_taint(kept, "host-a"), Optional[Taint](taint.copy()))
    assert_equal(kept[].commit_stats().txns, commits)

    var cleared = clear_taint(keeper, r.registry(), host("host-a"), log)
    _same(cleared, Optional[Taint](taint^))
    _same(_registry_taint(r, "host-a"), Optional[Taint]())


def _said(mut r: Rig, message: String) -> List[String]:
    """The fields after `message` of each line the pass said since the last
    call."""
    var out = List[String]()
    for line in r.agents.log.taken():
        var at = line.find(message).or_else(-1)
        if at >= 0:
            out.append(String(line[byte = at + message.byte_length() :]))
    return out^


def _is_lines(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want), String(" | ").join(got))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_a_live_tainted_host_is_logged_once_across_passes_with_its_reason() raises:
    """A live host that holds a taint is logged once by the pass over the queued
    jobs, as a warning with the host and the taint's reason and run id, however
    many passes run; a clean live host is not logged; the host is logged again
    when it is tainted again after its taint ended."""
    var r = _server(2)
    _register(r, "host-a", True)
    _register(r, "host-b", True)
    var message = "a live host is skipped by placement for the taint the server holds"
    var registry = r.registry()
    var fields = List[String]()
    fields.append(' host=host-a reason="host-job" run_id="job-x"')

    assert_true(registry.taint_host(host("host-a"), _host_job_taint("job-x")), "the taint is set")
    _ = place_jobs(r.agents)
    _ = place_jobs(r.agents)
    _is_lines(_said(r, message), fields)
    _ = place_jobs(r.agents)
    _is_lines(_said(r, message), List[String]())

    _ = registry.clear_taint(host("host-a"))
    _ = place_jobs(r.agents)
    _is_lines(_said(r, message), List[String]())
    assert_true(registry.taint_host(host("host-a"), _host_job_taint("job-x")), "tainted again")
    _ = place_jobs(r.agents)
    _is_lines(_said(r, message), fields)


def test_an_awaiting_tainted_host_is_logged_only_once_it_is_live() raises:
    """A host put back tainted after a restart, which has not said hello yet
    (awaiting), is not logged by the pass as skipped, and is, once, after its
    hello makes it live."""
    var dir = realpath(mkdtemp())
    var log = LogSink.capturing()
    var cred = Credential.of_token(JOIN)
    var said = _hello("h1", True)
    var first = _boot(dir, log)
    _ = first.rig.registry().hello(said, cred)
    assert_true(first.rig.registry().taint_host(host("h1"), _host_job_taint("job-x")), "the taint is set")
    assert_true(save_bindings(first.keeper, first.rig.registry(), log), "the bindings are saved")

    var second = _boot_again(dir, first.rig, log)
    _same(_registry_taint(second.rig, "h1"), Optional[Taint](_host_job_taint("job-x")))
    var message = "a live host is skipped by placement for the taint the server holds"
    _ = place_jobs(second.rig.agents)
    _is_lines(_said(second.rig, message), List[String]())
    _ = second.rig.registry().hello(said, cred)
    _ = place_jobs(second.rig.agents)
    _ = place_jobs(second.rig.agents)
    var fields = List[String]()
    fields.append(' host=h1 reason="host-job" run_id="job-x"')
    _is_lines(_said(second.rig, message), fields)


def main() raises:
    test_the_taint_is_recorded_in_the_commit_that_places_a_host_job()
    test_a_tainted_host_takes_no_other_job_but_finishes_the_host_job()
    test_a_host_job_is_sent_only_to_a_host_that_reports_host_jobs()
    test_the_first_taint_reason_stands()
    test_a_failed_binding_write_is_written_by_the_next_save()
    test_the_taint_survives_a_server_restart_and_a_hello()
    test_a_host_job_taint_survives_a_beat_that_says_the_agent_holds_none()
    test_a_live_tainted_host_is_logged_once_across_passes_with_its_reason()
    test_an_awaiting_tainted_host_is_logged_only_once_it_is_live()
