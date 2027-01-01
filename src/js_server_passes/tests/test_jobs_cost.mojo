# =============================================================================
# test_jobs_cost.mojo: what the pass over the queued jobs costs a heartbeat
# (`place_jobs_if_changed`): the job table reads it makes and the placement
# rounds it runs, counted per heartbeat. A heartbeat that changes nothing the
# pass depends on reads no job table and runs no round; one that frees a host
# takes the rows that changed from the store's feed, reading no queued job's
# row, and runs a round only for a job that has a host left to try; and each
# thing a pass depends on brings the next pass back: a job submitted or
# cancelled, a host that says hello or goes lost, a write of the last pass that
# failed, and what pass 2 told. The tick's pass always runs.
#
# The port of crates/js-lease-server/src/sched/jobs_cost_tests.rs: the seven
# tests
# a_heartbeat_that_changes_nothing_reads_no_job_table_and_runs_no_round,
# a_heartbeat_that_frees_a_host_reads_no_queued_row_and_places_the_first_on_it,
# the_tick_runs_its_pass_and_reads_no_table_that_did_not_change,
# a_submit_or_a_cancel_brings_the_next_heartbeats_pass_back,
# a_host_that_says_hello_or_goes_lost_brings_the_next_heartbeats_pass_back,
# a_failed_placement_or_what_pass_2_told_brings_the_next_heartbeats_pass_back
# and a_full_farm_with_a_long_queue_runs_no_pass_until_a_host_frees.
#
# Differences from the Rust tests: the server is the `testing_engine.Rig` over a
# pool of four hosts of eight cores and 16 GiB, whose hosts say hello through
# the registry and the route's row write (`_register`, which reports no
# `load-admission`); a heartbeat is answered by `serve_heartbeat` and followed by
# the turn of the placement poller it pokes (`place_jobs_if_changed`), counted
# as `Counted` counts it; the calls are not async; the clock `advance_both`
# moves is the server's and the store's together; a heartbeat's load reading is
# set on the beat before the route serves it.
#
# Catches: a pass over the whole queue for every heartbeat of a full farm (each
# reading or each unrelated commit bringing it back), a pass that reads every
# queued row again after each commit, a round run for a job that has no host
# left to try, and each thing a pass depends on that does not bring the next
# pass back.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobId, JobState, Needs, NewJob
from js_jobs_suite.interfere import Read
from js_placer.placer_passes import job_rounds
from js_registry.credential import Credential
from js_registry.testing import hello as said_hello
from js_sched.queue_status import Outcome as Told
from js_types import HostId, Resources, TextMap
from js_wire import HeartbeatReply, NodeLoad, Outcome, Phase

from js_server_passes.beat import heartbeat as serve_heartbeat
from js_server_passes.beat import record_hello
from js_server_passes.place import place_jobs, place_jobs_if_changed
from js_server_passes.testing import spec
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_engine import GIB, JOIN, Rig, pool, rig

comptime FARM_HOSTS = 4
"""How many hosts the full farm has, as many as the rig's pool admits: each
runs one job that takes all its cores."""

comptime FARM_QUEUED = 1_000
"""How many jobs wait behind the farm's running ones."""

comptime FARM_ROUNDS: UInt64 = 3
"""How many rounds of heartbeats, each host beating once a round, the full farm
is watched for."""


def _queued() -> List[String]:
    """The jobs queued, in queue order (one priority and one submit time, so by
    id): each asks for every core of a host, so a host runs one at a time."""
    var out = List[String]()
    out.append("a-first")
    out.append("b-second")
    out.append("c-third")
    out.append("d-fourth")
    out.append("e-fifth")
    return out^


def _queue(r: Rig, id: String, priority: Int) raises -> JobId:
    """Records the queued job `id`, asking for every core of a host, at
    `priority`."""
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(8000, 1 << 30, 0, Optional[String]()))
    return r.jobs[].insert_queued(
        NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=job^,
            priority=Int32(priority),
            client=None,
        )
    ).record.id.copy()


def _register(mut r: Rig, host: String) raises:
    """Registers `host`, whose agent reports the `per-job` capability, past the
    route: the registry takes its hello, and its row is written."""
    var said = said_hello(host)
    said.pool = String("burst")
    said.agent_version = String("0.1.0")
    said.agent_process = Optional[String]("proc-" + host)
    said.shape.cpu_millis = 8000
    said.shape.memory_bytes = 17179869184
    said.shape.gpus = 0
    var caps = TextMap()
    _ = caps.insert("per-job", "true")
    _ = caps.insert("arch", "x86_64")
    said.capabilities = caps^
    said.labels = TextMap()
    said.phase = Phase.Serving
    var welcome = r.agents.server.registry.hello(said, Credential.of_token(JOIN))
    record_hello(r.agents.server, HostId.new(host), said, welcome)
    r.sessions.append((host.copy(), welcome.epoch, welcome.session.copy()))


def _beat_unpolled(mut r: Rig, agent: FakeAgent, load: Optional[NodeLoad]) raises -> HeartbeatReply:
    """The heartbeat of `agent`'s host carrying `load`, answered by the route."""
    var sent = Optional[UInt64](r.next_seq())
    var held = r.heartbeat(agent.host, None)
    var beat = agent.heartbeat(held.epoch, held.session, sent)
    beat.load = load.copy()
    return serve_heartbeat(r.agents.server, beat, Credential.of_token(JOIN))


def _tick(mut r: Rig) raises:
    """The job half of one tick of the server, in its order: the job pass, the
    registry's advance and the pass over the queued jobs."""
    _ = r.agents.server.job_pass()
    r.agents.server.registry.advance()
    _ = place_jobs(r.agents)


struct Counted(Copyable, Movable):
    """What one heartbeat or tick cost."""

    var reads: List[Read]
    """The reads of the store it made."""
    var rounds: UInt64
    """The placement rounds it ran."""
    var skipped: UInt64
    """The passes it skipped."""

    def __init__(out self, var reads: List[Read], rounds: UInt64, skipped: UInt64):
        """A count."""
        self.reads = reads^
        self.rounds = rounds
        self.skipped = skipped

    def table_scans(self) -> List[String]:
        """The scans of a whole job table space: what a pass reads and a
        heartbeat's own half (which reads its host's rows alone, beside the rows
        this build cannot read) never does."""
        var out = List[String]()
        for read in self.reads:
            if not read.is_scan():
                continue
            if (
                read.key == "idx/job/active/"
                or read.key == "idx/job/queued/"
                or read.key == "idx/alloc/host/"
                or read.key == "mark/"
            ):
                out.append(read.key.copy())
        return out^

    def read_job(self, id: String) -> Bool:
        """Whether the row of the job `id` was read."""
        var want = Read.get("job/" + id)
        for read in self.reads:
            if read == want:
                return True
        return False


def _start(r: Rig) -> Tuple[UInt64, UInt64]:
    """The rounds run and the passes skipped so far; the reads are forgotten."""
    var marks = (job_rounds(r.agents.placer), r.agents.placer.passes_skipped())
    _ = r.store[].take_reads()
    return marks


def _counted(r: Rig, since: Tuple[UInt64, UInt64]) -> Counted:
    """What was read, run and skipped since `since`."""
    return Counted(
        r.store[].take_reads(),
        job_rounds(r.agents.placer) - since[0],
        r.agents.placer.passes_skipped() - since[1],
    )


def _is_count(counted: Counted, rounds: UInt64, skipped: UInt64) raises:
    assert_equal(counted.rounds, rounds, "the placement rounds")
    assert_equal(counted.skipped, skipped, "the passes skipped")


def _no_scans(counted: Counted) raises:
    assert_equal(len(counted.table_scans()), 0, "a whole job table was scanned")


def _beat_polled(mut r: Rig, agent: FakeAgent) raises -> HeartbeatReply:
    """The heartbeat of `agent`'s host, answered by the route, and then the turn
    of the placement poller it poked: a job the beat made room for is placed
    before this returns, and its start rides on the next beat."""
    var reply = _beat_unpolled(r, agent, None)
    _ = place_jobs_if_changed(r.agents)
    return reply^


def _started(mut r: Rig, mut agent: FakeAgent) raises:
    """Beats `agent` until it runs the one job it was started."""
    agent.take(_beat_polled(r, agent))
    var held = List[String]()
    for job in agent.listing():
        held.append(job.job_id.copy())
    assert_equal(len(held), 1, "each host was started one job")
    agent.run(held[0])
    agent.take(_beat_polled(r, agent))


struct _Settled(Movable):
    """A server with two hosts, `host-a` and `host-b`, each running one of the
    queued jobs (the first two) and the other three queued behind them; every
    heartbeat since has been answered, so the next one of either host, with an
    unchanged listing, changes nothing."""

    var rig: Rig
    var a: FakeAgent
    var b: FakeAgent

    def __init__(out self) raises:
        """The settled server."""
        var r = rig(pool(4, 8000, ""), List[String](), List[String]())
        _register(r, "host-a")
        _register(r, "host-b")
        for id in _queued():
            _ = _queue(r, id, 0)
        _tick(r)
        var a = FakeAgent("host-a")
        var b = FakeAgent("host-b")
        _started(r, a)
        _started(r, b)
        self.rig = r^
        self.a = a^
        self.b = b^
        var names = _queued()
        for i in range(2):
            assert_true(self.state(names[i]) == JobState.Running, names[i])
        for i in range(2, len(names)):
            assert_true(self.state(names[i]) == JobState.Queued, names[i])
        # One beat each with nothing new, so the last pass saw what the next
        # beat sees.
        self.quiet_beats()

    def state(self, id: String) raises -> JobState:
        """The state of the job `id`."""
        return self.rig.jobs[].get_job(JobId.parse(id)).value().state

    def running_on(self, host: String) -> String:
        """The job `host`'s agent runs."""
        var listed = self.a.listing() if host == "host-a" else self.b.listing()
        return listed[0].job_id.copy()

    def quiet_beats(mut self) raises:
        """A heartbeat of each host with its listing as it was."""
        _ = _beat_polled(self.rig, self.a)
        _ = _beat_polled(self.rig, self.b)

    def beat_a(mut self) raises -> Tuple[HeartbeatReply, Counted]:
        """What a heartbeat of `host-a` costs, with its reply."""
        var since = _start(self.rig)
        var reply = _beat_polled(self.rig, self.a)
        return (reply^, _counted(self.rig, since))

    def beat_b(mut self) raises -> Tuple[HeartbeatReply, Counted]:
        """What a heartbeat of `host-b` costs, with its reply."""
        var since = _start(self.rig)
        var reply = _beat_polled(self.rig, self.b)
        return (reply^, _counted(self.rig, since))

    def quiet_cost(mut self) raises -> Counted:
        """What the two quiet heartbeats cost together."""
        var since = _start(self.rig)
        self.quiet_beats()
        return _counted(self.rig, since)


def test_a_heartbeat_that_changes_nothing_reads_no_job_table_and_runs_no_round() raises:
    var settled = _Settled()
    var names = _queued()
    for which in range(2):
        var beat = settled.beat_a() if which == 0 else settled.beat_b()
        var counted = beat[1].copy()
        _no_scans(counted)
        for i in range(2, len(names)):
            assert_true(not counted.read_job(names[i]), names[i] + " was read")
        _is_count(counted, 0, 1)


def test_a_heartbeat_that_frees_a_host_reads_no_queued_row_and_places_the_first_on_it() raises:
    var settled = _Settled()
    var names = _queued()
    var ending = settled.running_on("host-a")
    var other = settled.running_on("host-b")
    settled.a.end(ending, Outcome.Succeeded, Optional[Int32](0))
    var first = settled.beat_a()
    var ended = first[1].copy()
    assert_true(settled.state(ending) == JobState.Succeeded)
    assert_true(settled.state("c-third") == JobState.Queued)
    assert_true(not ended.read_job(other), "the other host's job was read")
    _is_count(ended, 0, 0)
    settled.a.take(first[0])
    var second = settled.beat_a()
    var freed = second[1].copy()
    assert_true(settled.state("c-third") == JobState.Placed)
    var host = settled.rig.jobs[].get_allocation(JobId.parse("c-third")).value().host.copy()
    assert_true(host == HostId.new("host-a"))
    assert_true(not freed.read_job(other), "the other host's job was read")
    for i in range(2, len(names)):
        assert_true(not freed.read_job(names[i]), names[i] + " was read")
    _no_scans(freed)
    _is_count(freed, 1, 0)
    assert_true(settled.state("d-fourth") == JobState.Queued)


def test_the_tick_runs_its_pass_and_reads_no_table_that_did_not_change() raises:
    var settled = _Settled()
    var quiet = settled.quiet_cost()
    assert_equal(quiet.skipped, UInt64(2), "the quiet beats skipped their passes")
    var since = _start(settled.rig)
    _tick(settled.rig)
    var ticked = _counted(settled.rig, since)
    _is_count(ticked, 0, 0)
    since = _start(settled.rig)
    _ = place_jobs(settled.rig.agents)
    var passed = _counted(settled.rig, since)
    _is_count(passed, 0, 0)
    # It reads the hosts' rows it offers, and no job table.
    assert_equal(len(passed.reads), 3)
    assert_true(passed.reads[0] == Read.scan("node/"))
    assert_true(passed.reads[1] == Read.scan("taint/"))
    assert_true(passed.reads[2] == Read.scan("hostmark/"))


def test_a_submit_or_a_cancel_brings_the_next_heartbeats_pass_back() raises:
    var settled = _Settled()
    var names = _queued()
    var urgent = _queue(settled.rig, "urgent", 5)
    var submitted = settled.beat_a()[1].copy()
    assert_equal(submitted.skipped, UInt64(0))
    _no_scans(submitted)
    assert_true(submitted.read_job("urgent"))
    for i in range(2, len(names)):
        assert_true(not submitted.read_job(names[i]), names[i] + " was read")
    # The new job is first and waits for both hosts, which are booked full: no
    # round runs.
    assert_equal(submitted.rounds, UInt64(0))
    _ = settled.rig.jobs[].request_cancel(urgent)
    var cancelled = settled.beat_a()[1].copy()
    _is_count(cancelled, 0, 0)
    assert_true(not cancelled.read_job("urgent"))
    var quiet = settled.quiet_cost()
    _is_count(quiet, 0, 2)


def test_a_host_that_says_hello_or_goes_lost_brings_the_next_heartbeats_pass_back() raises:
    var settled = _Settled()
    _register(settled.rig, "host-c")
    var joined = settled.beat_a()[1].copy()
    assert_equal(joined.skipped, UInt64(0))
    var placed = settled.rig.jobs[].get_allocation(JobId.parse("c-third")).value().host.copy()
    assert_true(placed == HostId.new("host-c"))
    settled.rig.advance_both(60_000)
    var lost = settled.beat_a()[1].copy()
    assert_equal(lost.skipped, UInt64(0))


def test_a_failed_placement_or_what_pass_2_told_brings_the_next_heartbeats_pass_back() raises:
    var settled = _Settled()
    var ending = settled.running_on("host-a")
    settled.a.end(ending, Outcome.Succeeded, Optional[Int32](0))
    var reply = _beat_polled(settled.rig, settled.a)
    settled.a.take(reply)
    # The beat's own writes (its node row, the free, the listing's flags)
    # commit; the placement after them fails.
    settled.rig.store[].fail_after(3)
    _ = _beat_polled(settled.rig, settled.a)
    assert_true(settled.state("c-third") == JobState.Queued)
    var again = settled.beat_b()[1].copy()
    assert_equal(again.skipped, UInt64(0))
    assert_true(settled.state("c-third") == JobState.Placed)
    # The pass's own placement changed the tables it read (the job left the
    # queue and booked a host), so the first beat's pass runs once more; the
    # second is skipped.
    var quiet = settled.quiet_cost()
    assert_equal(quiet.skipped, UInt64(1), "the first beat confirms the placement")
    var fourth = JobId.parse("d-fourth")
    var before = len(settled.rig.jobs[].get_job(fourth).value().queue.events())
    var told = List[Tuple[JobId, Told]]()
    told.append((fourth.copy(), Told.Launched(String("m-1"))))
    settled.rig.agents.placer.note_outcomes(told^)
    var after_beat = settled.beat_a()[1].copy()
    assert_equal(after_beat.skipped, UInt64(0))
    var after = len(settled.rig.jobs[].get_job(fourth).value().queue.events())
    assert_equal(after, before + 1, "the launch was not written")


def _farm_job(n: Int) -> String:
    """The id of the `n`-th job of the full farm: the first `FARM_HOSTS` run,
    the rest wait."""
    var text = String(n)
    while text.byte_length() < 5:
        var joined = "0" + text
        text = joined^
    return "job-" + text


def _full_host_load(seq: UInt64) -> NodeLoad:
    """The load reading the agent of a full host sends with its `seq`-th
    heartbeat: every core busy over the five seconds since the last one, so it
    moves with every beat."""
    var load = NodeLoad(seq, seq * 5_000_000, seq * 40_000_000 + seq % 7, (UInt64(6) << 30) + seq * 4096)
    load.actions_cpu_limited = True
    return load^


def _beat_with_load(mut r: Rig, agent: FakeAgent, seq: UInt64) raises -> Tuple[HeartbeatReply, Counted]:
    """The reply to a heartbeat of `agent`'s host that carries the load reading
    `seq`, and what it cost with the turn of the placement poller it pokes."""
    var since = _start(r)
    var reply = _beat_unpolled(r, agent, Optional[NodeLoad](_full_host_load(seq)))
    _ = place_jobs_if_changed(r.agents)
    return (reply^, _counted(r, since))


def _queued_rows(counted: Counted) raises -> Int:
    """How many rows of the farm's queued jobs were read."""
    var found = 0
    for read in counted.reads:
        if read.is_get() and read.key.startswith("job/job-"):
            var n = atol(read.key[byte=8:])
            if n >= FARM_HOSTS and n < FARM_HOSTS + FARM_QUEUED:
                found += 1
    return found


def test_a_full_farm_with_a_long_queue_runs_no_pass_until_a_host_frees() raises:
    var r = rig(pool(4, 8000, ""), List[String](), List[String]())
    var hosts = List[String]()
    for n in range(FARM_HOSTS):
        hosts.append("host-0" + String(n))
    for host in hosts:
        _register(r, host)
    for n in range(FARM_HOSTS + FARM_QUEUED):
        _ = _queue(r, _farm_job(n), 0)
    _tick(r)
    var agents = List[FakeAgent]()
    for host in hosts:
        agents.append(FakeAgent(host))
    for i in range(len(agents)):
        _started(r, agents[i])
    for i in range(len(agents)):
        _ = _beat_polled(r, agents[i])

    var beats = List[Counted]()
    for round in range(1, Int(FARM_ROUNDS) + 1):
        r.advance_both(5_000)
        _ = r.agents.server.job_pass()
        for i in range(len(agents)):
            beats.append(_beat_with_load(r, agents[i], UInt64(round))[1].copy())
    var passes = 0
    var rows = 0
    var scans = 0
    var rounds: UInt64 = 0
    for counted in beats:
        if counted.skipped == 0:
            passes += 1
        rows += _queued_rows(counted)
        scans += len(counted.table_scans())
        rounds += counted.rounds
    assert_equal(passes, 0, "heartbeats with a load reading ran a pass over the queue")
    assert_equal(rows, 0, "queued rows were read")
    assert_equal(scans, 0, "job tables were scanned")
    assert_equal(rounds, UInt64(0), "placement rounds were run")

    var ending = _farm_job(0)
    var first = 0
    for i in range(len(agents)):
        if agents[i].holds(ending):
            first = i
            break
    agents[first].end(ending, Outcome.Succeeded, Optional[Int32](0))
    var ended = _beat_with_load(r, agents[first], FARM_ROUNDS + 1)
    assert_equal(ended[1].skipped, UInt64(0), "the end moves the allocation")
    agents[first].take(ended[0])
    var freed = _beat_with_load(r, agents[first], FARM_ROUNDS + 2)[1].copy()
    var head = JobId.parse(_farm_job(FARM_HOSTS))
    assert_true(r.jobs[].get_job(head).value().state == JobState.Placed)
    assert_equal(freed.skipped, UInt64(0), "the free ran the pass")
    assert_equal(freed.rounds, UInt64(1), "the pass placed the first queued job in one round")
    assert_equal(_queued_rows(freed), 0, "the pass read no queued row")
    var behind = JobId.parse(_farm_job(FARM_HOSTS + 1))
    assert_true(r.jobs[].get_job(behind).value().state == JobState.Queued)


def main() raises:
    test_a_heartbeat_that_changes_nothing_reads_no_job_table_and_runs_no_round()
    test_a_heartbeat_that_frees_a_host_reads_no_queued_row_and_places_the_first_on_it()
    test_the_tick_runs_its_pass_and_reads_no_table_that_did_not_change()
    test_a_submit_or_a_cancel_brings_the_next_heartbeats_pass_back()
    test_a_host_that_says_hello_or_goes_lost_brings_the_next_heartbeats_pass_back()
    test_a_failed_placement_or_what_pass_2_told_brings_the_next_heartbeats_pass_back()
    test_a_full_farm_with_a_long_queue_runs_no_pass_until_a_host_frees()
    print("test_jobs_cost: PASS")
