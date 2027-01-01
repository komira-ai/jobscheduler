# =============================================================================
# test_beat_routes.mojo: the answers of the hello and heartbeat routes over the
# job tables that no other test reaches: the status of each refusal, a hello
# the registry or the rows refuse, and a heartbeat the row refuses, has passed
# or fails to commit.
#
# New tests, over the behaviour of crates/js-lease-server/src/agent_api.rs
# (`serve_hello_in`, `heartbeat`, `add_jobs`, `rows_answer`), of agent_api/
# refused.rs (`Refused::of`) and of agent_api/rows.rs (`room_in_pool`,
# `record_hello`, `beat_row`, `settle`) as the Rust tests of agent_api_rows_
# tests.rs, agent_api_rows_beat_tests.rs, agent_api_rows_swap_tests.rs and
# agent_api_pool_tests.rs assert it.
#
# Differences from the Rust tests: a second server is `PassRig.restarted`
# (another registry over the same tables); a failed read or commit is the
# store's `fail_read_after` and `fail_after`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, JobId, JobState
from js_registry.refusal import Refusal
from js_types import HostId
from js_wire import Ack, Heartbeat, HeartbeatReply, HeldState, Outcome, Phase

from js_server_passes.beat import (
    RegistryTaints,
    Refused,
    beat_row,
    heartbeat as serve_heartbeat,
    refused_of,
    room_in_pool,
    serve_host_jobs,
)
from js_server_passes.limits import JobLimits
from js_server_passes.testing import run
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_rig import PassRig, hello_of, who_of


def _id(name: String) raises -> HostId:
    return HostId.new(name)


def _hello_refusal(r: PassRig, name: String) raises -> Optional[Refused]:
    """The refusal of the hello of `name` through the route; none when it was
    admitted."""
    try:
        _ = r.hello(hello_of(name))
    except e:
        return Optional[Refused](e^)
    return None


def _beat_refusal(
    mut r: PassRig, agent: FakeAgent
) raises -> Optional[Refused]:
    """The refusal of the next heartbeat of `agent` through the route; none
    when it was answered."""
    try:
        _ = r.beat(agent)
    except e:
        return Optional[Refused](e^)
    return None


def _beat_at(
    mut r: PassRig, agent: FakeAgent, seq: UInt64
) raises Refused -> HeartbeatReply:
    """The heartbeat of `agent` in its session with the sequence `seq`."""
    var session = r.sessions.get(agent.host).value().copy()
    var sent = agent.heartbeat(session.epoch, session.secret, Optional[UInt64](seq))
    return serve_heartbeat(r.server, sent, who_of(agent.host))


def _is(refused: Optional[Refused], status: Int, code: String) -> Bool:
    return (
        Bool(refused)
        and refused.value().status == status
        and refused.value().code == code
    )


def test_a_refusal_is_said_with_its_status_and_its_code() raises:
    """A refusal writes its status and its code."""
    assert_equal(String(Refused(409, "host-live")), "Refused(409, host-live)")


def test_a_refusal_has_the_status_of_its_kind() raises:
    """The refusals the agent says hello again for or waits out are 409, the
    refusal of a session secret that could not be made is 503, and what the
    credential or the pool does not allow is 403."""
    var live = refused_of(Refusal.HostLive())
    assert_equal(live.status, 409)
    assert_equal(live.code, "host-live")
    var stale = refused_of(Refusal.StaleEpoch())
    assert_equal(stale.status, 409)
    assert_equal(stale.code, "stale-epoch")
    var unknown = refused_of(Refusal.UnknownHost())
    assert_equal(unknown.status, 409)
    assert_equal(unknown.code, "unknown-host")
    var unavailable = refused_of(Refusal.SessionUnavailable())
    assert_equal(unavailable.status, 503)
    assert_equal(unavailable.code, "session-unavailable")
    var full = refused_of(Refusal.PoolFull())
    assert_equal(full.status, 403)
    assert_equal(full.code, "pool-full")
    var bound = refused_of(Refusal.HostBound())
    assert_equal(bound.status, 403)
    assert_equal(bound.code, String(Refusal.HostBound().code()))


def test_a_hello_of_a_host_id_no_host_has_is_refused_bad_request() raises:
    """A hello whose host id is no id is refused 400 `invalid-hello` before the
    registry is asked, and no row is written."""
    var r = PassRig.clocked(JobLimits.default())
    var refused = _hello_refusal(r, "not a host!")
    assert_true(_is(refused, 400, "invalid-hello"), "bad request")
    assert_equal(len(r.jobs[].nodes().rows), 0)


def test_a_hello_the_registry_refuses_is_refused_with_its_status() raises:
    """A hello for a pool the registry does not serve is refused as the
    registry refuses it, and nothing of it is written."""
    var r = PassRig.clocked(JobLimits.default())
    var said = hello_of("host-a")
    said.pool = String("nowhere")
    var refused = Optional[Refused]()
    try:
        _ = r.hello(said)
    except e:
        refused = Optional[Refused](e^)
    assert_true(Bool(refused), "refused")
    assert_equal(refused.value().status, 403)
    assert_equal(refused.value().code, String(Refusal.UnknownPool().code()))
    assert_equal(len(r.jobs[].nodes().rows), 0)


def test_a_hello_whose_row_cannot_be_written_leaves_nothing_held() raises:
    """A hello whose row cannot be written is refused 503 `state-write-failed`,
    the registry gives its session up (the retried hello is admitted, not
    refused `host-live`) and no row is left by the failure."""
    var r = PassRig.clocked(JobLimits.default())
    r.store[].fail_after(0)
    var refused = _hello_refusal(r, "host-a")
    assert_true(_is(refused, 503, "state-write-failed"), "the row cannot be written")
    assert_true(not r.jobs[].read_node(_id("host-a")))

    var welcome = r.hello(hello_of("host-a"))
    assert_equal(welcome.epoch, UInt64(1))
    assert_equal(r.server.registry.own_host(_id("host-a")).value().host.epoch, UInt64(1))


def test_a_hello_into_a_row_another_agent_holds_live_is_refused_host_live() raises:
    """A hello of a host whose row holds a live session of another agent
    process, taken to a server whose registry does not hold the host, is
    refused 409 `host-live` and the row keeps its session."""
    var first = PassRig.clocked(JobLimits.default())
    var second = PassRig.restarted(first, JobLimits.default())
    first.join("host-a")
    var said = hello_of("host-a")
    said.agent_process = Optional[String]("proc-other")
    var refused = Optional[Refused]()
    try:
        _ = second.hello(said)
    except e:
        refused = Optional[Refused](e^)
    assert_true(_is(refused, 409, "host-live"), "host-live")
    assert_equal(first.jobs[].read_node(_id("host-a")).value().record.epoch, UInt64(1))


def test_a_pool_whose_rows_cannot_be_read_refuses_the_hello_until_they_can() raises:
    """A hello judged against a pool whose rows cannot be read is refused 503
    `state-write-failed`, with no host held and no row written, and the next
    hello is admitted."""
    var r = PassRig.clocked(JobLimits.default())
    r.store[].fail_read_after(0)
    var refused = _hello_refusal(r, "host-a")
    r.store[].fail_read_after(1_000_000)
    assert_true(_is(refused, 503, "state-write-failed"), "the rows cannot be read")
    assert_true(not r.server.registry.own_host(_id("host-a")))
    assert_true(not r.jobs[].read_node(_id("host-a")))
    var admitted = r.hello(hello_of("host-a"))
    assert_equal(admitted.epoch, UInt64(1))


def test_a_pool_with_no_cap_is_not_counted() raises:
    """The room in a pool the registry holds no cap for is not read: a hello
    naming such a pool is not refused by the count."""
    var r = PassRig.clocked(JobLimits.default())
    var said = hello_of("host-a")
    said.pool = String("nowhere")
    r.store[].fail_read_after(0)
    room_in_pool(r.server, _id("host-a"), said)
    r.store[].fail_read_after(1_000_000)


def test_a_host_the_registry_holds_is_tainted_once_by_a_refused_prepare() raises:
    """The taint a refused `host-unsafe` prepare puts on a host is the
    registry's: the first taints the host it holds, a repeat and a host it does
    not hold change nothing."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var taints = RegistryTaints(r.server.registry)
    assert_true(taints.taint(_id("host-a")))
    assert_true(not taints.taint(_id("host-a")))
    assert_true(not taints.taint(_id("host-z")))


def test_a_heartbeat_of_a_host_id_no_host_has_is_refused_bad_request() raises:
    """A heartbeat whose host id is no id is refused 400 `invalid-heartbeat` by
    the registry, by the row's write and by the per-job half alike."""
    var r = PassRig.clocked(JobLimits.default())
    var sent = Heartbeat(String("not a host!"), UInt64(1), String("s"), Phase.Serving)
    var routed = Optional[Refused]()
    try:
        _ = serve_heartbeat(r.server, sent, who_of("not a host!"))
    except e:
        routed = Optional[Refused](e^)
    assert_true(_is(routed, 400, "invalid-heartbeat"), "the route")
    var written = Optional[Refused]()
    try:
        _ = beat_row(r.server, sent)
    except e:
        written = Optional[Refused](e^)
    assert_true(_is(written, 400, "invalid-heartbeat"), "the row")
    var served = Optional[Refused]()
    try:
        _ = serve_host_jobs(r.server, sent, None, 8)
    except e:
        served = Optional[Refused](e^)
    assert_true(_is(served, 400, "invalid-heartbeat"), "the per-job half")


def test_a_host_that_reports_no_per_job_capability_is_served_none_of_it() raises:
    """The per-job half serves no host the registry does not hold and no host
    whose claim lacks the `per-job` capability: no reply of it, and its beat is
    answered by the registry alone."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-b", False)
    var plain = Heartbeat(String("host-b"), UInt64(1), String("s"), Phase.Serving)
    assert_true(not serve_host_jobs(r.server, plain, None, 8), "no capability")
    var stranger = Heartbeat(String("host-z"), UInt64(1), String("s"), Phase.Serving)
    assert_true(not serve_host_jobs(r.server, stranger, None, 8), "no host")
    var reply = r.beat(FakeAgent("host-b"))
    assert_equal(len(reply.job_acks), 0)
    assert_equal(len(reply.commands), 0)


def test_a_beat_of_an_epoch_a_later_hello_passed_is_stale_and_one_of_a_gone_row_unknown() raises:
    """A beat whose epoch another server's hello passed is refused 409
    `stale-epoch`, and one whose row is gone is refused 409 `unknown-host`,
    which makes the agent say hello."""
    var first = PassRig.clocked(JobLimits.default())
    var second = PassRig.restarted(first, JobLimits.default())
    first.join("host-a")
    first.join("host-b")
    _ = second.hello(hello_of("host-a"))
    assert_equal(first.jobs[].read_node(_id("host-a")).value().record.epoch, UInt64(2))
    var stale = _beat_refusal(first, FakeAgent("host-a"))
    assert_true(_is(stale, 409, "stale-epoch"), "stale")

    var row = first.jobs[].read_node(_id("host-b")).value().copy()
    assert_true(first.jobs[].forget_node(_id("host-b"), row.version))
    var gone = _beat_refusal(first, FakeAgent("host-b"))
    assert_true(_is(gone, 409, "unknown-host"), "unknown")


def test_a_beat_the_row_has_passed_is_answered_from_the_rows_and_writes_nothing() raises:
    """A beat whose sequence the row has already passed is answered with no
    verdict on any result, the jobs it lists the store does not know named
    unknown, and writes nothing."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var agent = FakeAgent("host-a")
    _ = _beat_at(r, agent, 5)
    assert_equal(r.jobs[].read_node(_id("host-a")).value().record.last_beat.value().seq.value(), UInt64(5))
    var commits = r.commits()
    for seq in [UInt64(5), UInt64(3)]:
        var reply = _beat_at(r, agent, seq)
        assert_equal(len(reply.job_acks), 0)
        assert_equal(len(reply.commands), 0)
    assert_equal(r.commits(), commits, "a passed beat writes nothing")
    agent.hold("job-ghost", "00", HeldState.Running)
    var reply = _beat_at(r, agent, 4)
    assert_equal(len(reply.unknown_jobs), 1)
    assert_equal(reply.unknown_jobs[0], "job-ghost")
    assert_equal(r.commits(), commits, "a passed beat writes nothing")


def test_a_passed_beat_whose_rows_cannot_be_read_is_refused() raises:
    """A beat the row has passed, whose answer from the rows cannot be read, is
    refused 503 `state-write-failed` and writes nothing: the agent reports
    again. Whichever read of the beat fails, no write is made, and the next
    beat is served."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var agent = FakeAgent("host-a")
    _ = _beat_at(r, agent, 5)
    var commits = r.commits()
    var refusals = 0
    for reads in range(0, 8):
        r.store[].fail_read_after(reads)
        var refused = Optional[Refused]()
        try:
            _ = _beat_at(r, agent, 5)
        except e:
            refused = Optional[Refused](e^)
        r.store[].fail_read_after(1_000_000)
        if refused:
            refusals += 1
            assert_true(_is(refused, 503, "state-write-failed"), "read " + String(reads))
    assert_true(refusals >= 2, "the reads of the beat and of its answer")
    assert_equal(r.commits(), commits, "a passed beat writes nothing")
    _ = _beat_at(r, agent, 6)


def test_a_listing_flag_that_cannot_be_written_leaves_the_first_listing_pending() raises:
    """A settle that fails is warned, the beat is still answered, and the row
    keeps its first listing pending, so the next beat's listing is judged as the
    first again."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    assert_true(r.jobs[].read_node(_id("host-a")).value().record.state.first_listing_pending)
    r.store[].fail_after(1)
    _ = r.beat(FakeAgent("host-a"))
    var text = r.server.log.text()
    assert_true("a heartbeat's listing flags could not be written to its host's row" in text, text)
    assert_true("host-a" in text, text)
    assert_true(r.jobs[].read_node(_id("host-a")).value().record.state.first_listing_pending)
    _ = r.beat(FakeAgent("host-a"))
    assert_true(not r.jobs[].read_node(_id("host-a")).value().record.state.first_listing_pending)


def test_a_listing_that_cannot_be_committed_is_refused_and_the_next_beat_serves_it() raises:
    """A beat whose listing of a result fails to commit is refused 503
    `state-write-failed` and warned with the host, the job stays running, and
    the agent's next beat lists the result again and has it accepted."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var agent = FakeAgent("host-a")
    var id = r.place("job-a", "host-a")
    agent.take(r.beat(agent))
    agent.run("job-a")
    _ = r.beat(agent)
    agent.end("job-a", Outcome.Succeeded, Optional[Int32](Int32(0)))
    r.store[].fail_after(1)
    var refused = _beat_refusal(r, agent)
    assert_true(_is(refused, 503, "state-write-failed"), "the commit failed")
    var text = r.server.log.text()
    assert_true("a heartbeat's job listing could not be committed" in text, text)
    assert_true("host-a" in text, text)
    assert_true(r.job(id).state == JobState.Running)
    var reply = r.beat(agent)
    assert_equal(len(reply.job_acks), 1)
    assert_true(reply.job_acks[0].ack == Ack.Accepted)
    assert_true(r.job(id).state == JobState.Succeeded)


def test_a_first_listing_that_retires_a_job_does_not_lose_it() raises:
    """The first listing after a hello loses the jobs that ran and are not
    listed, but not one the host retires: the retired id is answered and the
    job keeps running."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var id = r.place("job-a", "host-a")
    _ = run(r.jobs[], id)
    var agent = FakeAgent("host-a")
    _ = agent.retired.insert("job-a")
    var reply = r.beat(agent)
    assert_equal(len(reply.retired_acks), 1)
    assert_equal(reply.retired_acks[0], "job-a")
    assert_true(r.job(id).state == JobState.Running)


def test_an_agent_with_no_sequence_frees_a_container_after_two_beats_that_omit_it() raises:
    """When the agent sends no beat sequence (the server cannot tell an old
    beat from a new one) a container it no longer lists is freed only once two
    applied beats in a row omit it: omitted once it is kept and counted in the
    host's row; listed again the count starts over; omitted once more it is
    kept; omitted again it is freed."""
    var r = PassRig.clocked(JobLimits.default())
    r.unsequenced()
    r.register("host-a", True)
    var agent = FakeAgent("host-a")
    var job = r.place("job-a", "host-a")
    agent.take(r.beat(agent))
    agent.run("job-a")
    _ = r.beat(agent)
    agent.end("job-a", Outcome.Succeeded, Optional[Int32](Int32(0)))
    var reply = r.beat(agent)
    assert_true(reply.job_acks[0].ack == Ack.Accepted)
    var allocation = String(r.allocation(job).allocation_id)
    var nothing = FakeAgent("host-a")

    _ = r.beat(nothing)
    _expect_releasing(r, job, "omitted once: kept")
    var missing = r.jobs[].read_node(_id("host-a")).value().record.state.missing_in_a_row.copy()
    assert_equal(len(missing), 1)
    assert_equal(missing.get(job).value(), UInt32(1))

    agent.hold("job-a", allocation, HeldState.Running)
    _ = r.beat(agent)
    assert_equal(
        len(r.jobs[].read_node(_id("host-a")).value().record.state.missing_in_a_row),
        0,
        "listed again: the count starts over",
    )
    _ = r.beat(nothing)
    _expect_releasing(r, job, "omitted once since: kept")

    _ = r.beat(nothing)
    var states = r.states(job)
    assert_true(states[0] == JobState.Succeeded and states[1] == AllocationStep.Freed, "omitted twice: freed")
    assert_equal(len(r.jobs[].read_node(_id("host-a")).value().record.state.missing_in_a_row), 0)


def _expect_releasing(r: PassRig, job: JobId, what: String) raises:
    var states = r.states(job)
    assert_true(states[0] == JobState.Succeeded, what)
    assert_true(states[1] == AllocationStep.Releasing, what)


def test_the_swap_facts_of_a_beat_reach_the_row() raises:
    """A heartbeat that reports 64 GiB of swap and zswap on writes both into
    the host's row: its swap size and the `swap-bytes` and `zswap` of its
    claim."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var agent = FakeAgent("host-a")
    var session = r.sessions.get("host-a").value().copy()
    var big = UInt64(64) << 30
    var sent = agent.heartbeat(session.epoch, session.secret, Optional[UInt64](1))
    sent.swap_bytes = Optional[UInt64](big)
    sent.zswap = Optional[Bool](True)
    _ = serve_heartbeat(r.server, sent, who_of("host-a"))
    var record = r.jobs[].read_node(_id("host-a")).value().record.copy()
    assert_equal(record.swap_bytes.value(), big)
    var capabilities = record.claim.value().capabilities()
    assert_equal(capabilities.get("swap-bytes").value(), String(big))
    assert_equal(capabilities.get("zswap").value(), "true")


def main() raises:
    test_a_refusal_is_said_with_its_status_and_its_code()
    test_a_refusal_has_the_status_of_its_kind()
    test_a_hello_of_a_host_id_no_host_has_is_refused_bad_request()
    test_a_hello_the_registry_refuses_is_refused_with_its_status()
    test_a_hello_whose_row_cannot_be_written_leaves_nothing_held()
    test_a_hello_into_a_row_another_agent_holds_live_is_refused_host_live()
    test_a_pool_whose_rows_cannot_be_read_refuses_the_hello_until_they_can()
    test_a_pool_with_no_cap_is_not_counted()
    test_a_host_the_registry_holds_is_tainted_once_by_a_refused_prepare()
    test_a_heartbeat_of_a_host_id_no_host_has_is_refused_bad_request()
    test_a_host_that_reports_no_per_job_capability_is_served_none_of_it()
    test_a_beat_of_an_epoch_a_later_hello_passed_is_stale_and_one_of_a_gone_row_unknown()
    test_a_beat_the_row_has_passed_is_answered_from_the_rows_and_writes_nothing()
    test_a_passed_beat_whose_rows_cannot_be_read_is_refused()
    test_a_listing_flag_that_cannot_be_written_leaves_the_first_listing_pending()
    test_a_listing_that_cannot_be_committed_is_refused_and_the_next_beat_serves_it()
    test_a_first_listing_that_retires_a_job_does_not_lose_it()
    test_an_agent_with_no_sequence_frees_a_container_after_two_beats_that_omit_it()
    test_the_swap_facts_of_a_beat_reach_the_row()
    print("test_beat_routes: PASS")
