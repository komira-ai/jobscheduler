# =============================================================================
# test_rig_support.mojo: the doubles the tests of this package are built on: the
# files a rig's flags are served from, the pool the registry serves for the
# settings of a pool, the engine's settings from the server's configuration, a
# rig's heartbeat of a host that never said hello, a second pool, and the agent
# that takes the allocation a reply names and the stops a reply gives.
#
# These are not a port of a Rust file: the doubles stand for the Rust tests'
# `Rig` (crates/js-lease-server/src/api/rig.rs and the `job_rig` of
# crates/js-lease-server/src/agent_api/), and each test shows what a double
# does so that the tests built on it are read on what it gives them. Every
# clock is manual; nothing sleeps.
#
# Catches a rig that serves a file the flags did not name, a pool whose
# whole-node, host contract, share class or hello placement is lost on the way
# to the registry, an engine that ignores a tuning flag or the curves mode, an
# agent that keeps an allocation the server no longer names or starts a job it
# was told to stop, and a stop for a job it never held that is not retired.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.pool_settings import PoolSettings, WholeNode
from js_server_passes.testing_agent import FakeAgent, starts, stops
from js_server_passes.testing_engine import (
    GIB,
    _Files,
    config_of,
    hello_of,
    pool,
    pool_config_of,
    rig_of,
    settings_of,
)
from js_sched.headroom import MemoryPercent
from js_placer.sizes_class import Curves
from js_types import (
    Admission,
    ClassId,
    Dims,
    ExecMode,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
)
from js_wire import Ack, BookedResources, Command, HeartbeatReply, JobResultAck, JobStartSpec, Outcome, Phase, RefusalReason


def _shape() raises -> Shape:
    return Shape.new(Resources.new(4000, 8 * GIB, 0, Optional[String]()), TextMap())


def _book() raises -> ResourceClass:
    return ResourceClass.new(ClassId.new("any"), Admission.Book(Dims()), 0)


def _start(job: String, allocation: String) -> JobStartSpec:
    return JobStartSpec(job.copy(), allocation.copy(), BookedResources(1000, GIB), 86_400_000, image=String("img"))


def _reply_with(var command: Command) -> HeartbeatReply:
    var commands = List[Command]()
    commands.append(command^)
    return HeartbeatReply(commands=commands^)


def test_the_flags_files_are_served_from_memory_and_no_other() raises:
    """The token file and the pool file the rig's flags name are served from
    memory; any other path is a file that does not exist."""
    var files = _Files(pool(1, 8000, ""))
    assert_equal(len(files.read_private("/p/token")), 40)
    assert_true("burst" in files.read_plain("/p/agent-pool.toml"), "the pool file")
    var private = String()
    try:
        _ = files.read_private("/p/other")
    except e:
        private = e.reason.copy()
    assert_equal(private, "/p/other: No such file or directory (os error 2)")
    var plain = String()
    try:
        _ = files.read_plain("/p/other")
    except e:
        plain = e.reason.copy()
    assert_equal(plain, "No such file or directory (os error 2)")


def test_a_pool_of_every_kind_becomes_the_pool_the_registry_serves() raises:
    """A pool with no machine cap is uncapped; a dedicated whole-node pool keeps
    its whole-node settings field for field, a pool that requires the container
    contract keeps it, a pool that names a share class keeps it, and a pool that
    places by hello is placed by it."""
    var plain = PoolSettings.new(ProviderId.new("p"), _book(), _shape(), Optional[UInt64](UInt64(3)))
    var capped = pool_config_of(plain)
    assert_equal(capped.max_machines().value(), 3)
    assert_false(Bool(capped.exec()))
    assert_false(Bool(capped.whole_node()))
    assert_false(Bool(capped.share_class()))
    assert_false(capped.places_by_hello())

    var uncapped = PoolSettings.new(ProviderId.new("p"), _book(), _shape(), Optional[UInt64]())
    var config = pool_config_of(
        uncapped.with_exec(ExecMode.Container).with_share_class(
            ResourceClass.new(ClassId.new("part"), Admission.Book(Dims()), 0)
        ).placing_by_hello()
    )
    assert_false(Bool(config.max_machines()), "no cap")
    assert_true(config.exec().value() == ExecMode.Container, "the host contract")
    assert_equal(String(config.share_class().value().id().as_str()), "part")
    assert_true(config.places_by_hello(), "placed by hello")

    var whole = WholeNode.dedicated(Optional[UInt64](UInt64(4)))
    whole.max_draining = 2
    whole.max_whole_node_per_consumer = Optional[UInt64](UInt64(3))
    whole.allow_last_capable = True
    whole.drain_after_ms = 11
    whole.drain_deadline_ms = Optional[UInt64](UInt64(12))
    whole.reserve_backoff_ms = 13
    whole.max_reserve_attempts = 14
    whole.prepare_timeout_ms = 15
    whole.max_replace = 16
    whole.regain_grace_ms = 17
    var dedicated = PoolSettings.new(
        ProviderId.new("w"), ResourceClass.whole_node(), _shape(), Optional[UInt64](UInt64(4))
    ).with_whole_node(whole)
    var kept = pool_config_of(dedicated).whole_node().value().copy()
    assert_equal(kept.max_whole_node.value(), 4)
    assert_equal(kept.max_draining, 2)
    assert_equal(kept.max_whole_node_per_consumer.value(), 3)
    assert_true(kept.allow_last_capable, "allow_last_capable")
    assert_equal(kept.drain_after_ms, 11)
    assert_equal(kept.drain_deadline_ms.value(), 12)
    assert_equal(kept.reserve_backoff_ms, 13)
    assert_equal(kept.max_reserve_attempts, 14)
    assert_equal(kept.prepare_timeout_ms, 15)
    assert_equal(kept.max_replace, 16)
    assert_equal(kept.regain_grace_ms, 17)


def test_the_engine_takes_each_tuning_flag_and_the_curves_mode() raises:
    """The engine's settings carry the score balance, the slack tolerance and
    the key share the flags gave, and the curves mode of `--placement-curves`:
    on, shadow, or off when it is not given."""
    var flags = List[String]()
    flags.append("--score-balance")
    flags.append("3")
    flags.append("--score-slack-tolerance-ppm")
    flags.append("5000")
    flags.append("--key-share-percent")
    flags.append("40")
    flags.append("--placement-curves")
    flags.append("on")
    var on = settings_of(config_of(pool(1, 8000, ""), flags).agents, MemoryPercent.FULL)
    assert_equal(on.load.score_balance, 3)
    assert_equal(on.load.score_slack_tol_ppm, 5000)
    assert_equal(on.load.key_share_percent, 40)
    assert_true(on.curves == Curves.On, "curves on")

    var shadow_flags = List[String]()
    shadow_flags.append("--placement-curves")
    shadow_flags.append("shadow")
    var shadow = settings_of(config_of(pool(1, 8000, ""), shadow_flags).agents, MemoryPercent.FULL)
    assert_true(shadow.curves == Curves.Shadow, "curves shadow")
    var off = settings_of(config_of(pool(1, 8000, ""), List[String]()).agents, MemoryPercent.FULL)
    assert_true(off.curves == Curves.Off, "curves off")
    assert_true(off.load.score_balance != 3, "the default balance")


def test_a_rig_has_no_heartbeat_for_a_host_that_never_said_hello() raises:
    """The heartbeat of a host with no session is a failure of the test, naming
    the host; a rig built over a configuration with a second pool serves both."""
    var r = rig_of(config_of(pool(1, 8000, ""), List[String]()), Optional[List[ProviderId]]())
    var said = String()
    try:
        _ = r.heartbeat("ghost", None)
    except e:
        said = String(e)
    assert_equal(said, "no session of host ghost")

    var config = config_of(pool(1, 8000, ""), List[String]())
    var second = PoolSettings.new(ProviderId.new("second"), _book(), _shape(), Optional[UInt64](UInt64(5)))
    config.agents.more.append(second^)
    var two = rig_of(config, Optional[List[ProviderId]]())
    assert_equal(two.registry().pool_cap("second").value(), 5)
    assert_equal(two.registry().pool_cap("burst").value(), 1)


def test_an_agent_follows_the_allocation_a_reply_names() raises:
    """An agent that is told to prepare for an allocation reports itself
    preparing, keeps what it reported while the same allocation is named again,
    and once a reply names none drops what it reported and restores."""
    var agent = FakeAgent("h1")
    var said = String()
    try:
        agent.report_ready()
    except e:
        said = String(e)
    assert_equal(said, "no reply named an allocation")
    said = String()
    try:
        agent.refuse(RefusalReason.NotQuiet)
    except e:
        said = String(e)
    assert_equal(said, "no reply named an allocation")
    agent.take(HeartbeatReply(exclusive=Optional[String]("7-1")))
    assert_equal(agent.exclusive.value(), "7-1")
    assert_true(agent.phase == Phase.Preparing, "preparing")
    agent.report_ready()
    assert_equal(agent.ready.value(), "7-1")
    assert_true(agent.phase == Phase.Serving, "serving once ready")
    agent.take(HeartbeatReply(exclusive=Optional[String]("7-1")))
    assert_equal(agent.ready.value(), "7-1")
    assert_true(agent.phase == Phase.Serving, "the same allocation changes nothing")

    agent.take(HeartbeatReply(exclusive=Optional[String]("8-1")))
    assert_true(agent.phase == Phase.Preparing, "another allocation is prepared for")
    agent.refuse(RefusalReason.NotQuiet)
    assert_true(Bool(agent.refused), "the refusal is reported")
    agent.take(HeartbeatReply())
    assert_false(Bool(agent.exclusive))
    assert_false(Bool(agent.ready))
    assert_false(Bool(agent.refused))
    assert_true(agent.phase == Phase.Restoring, "restoring once none is named")


def test_an_agent_retires_a_stop_for_a_job_it_never_held_and_will_not_start_it() raises:
    """A stop for a job the agent does not hold is retired and fences the job,
    which a later start of it does not start; a retired id is dropped once the
    reply acknowledges it."""
    var agent = FakeAgent("h1")
    agent.take(_reply_with(Command.job_stop(String("job-x"))))
    assert_equal(len(agent.retired.keys()), 1)
    assert_equal(agent.heartbeat(1, "s", None).retired_jobs[0], "job-x")
    agent.take(_reply_with(Command.job_start(_start("job-x", "a-1"))))
    assert_false(agent.holds("job-x"), "a fenced job is not started")
    agent.take(_reply_with(Command.job_start(_start("job-y", "a-2"))))
    assert_true(agent.holds("job-y"), "another job is started")

    var acknowledged = HeartbeatReply()
    acknowledged.retired_acks.append(String("job-x"))
    agent.take(acknowledged^)
    assert_equal(len(agent.retired.keys()), 0)
    assert_equal(len(starts(_reply_with(Command.job_start(_start("job-z", "a-3"))))), 1)
    assert_equal(len(stops(_reply_with(Command.job_stop(String("job-z"))))), 1)


def test_an_agent_does_not_start_a_job_whose_result_was_answered() raises:
    """A job whose result the server acknowledged is not started again under the
    allocation it ran under, and is under another."""
    var agent = FakeAgent("h1")
    agent.take(_reply_with(Command.job_start(_start("job-a", "a-1"))))
    agent.end("job-a", Outcome.Succeeded, Optional[Int32](0))
    var answered = HeartbeatReply()
    answered.job_acks.append(JobResultAck(String("job-a"), Ack.Accepted))
    agent.take(answered^)
    assert_false(agent.holds("job-a"), "the result is dropped")
    agent.take(_reply_with(Command.job_start(_start("job-a", "a-1"))))
    assert_false(agent.holds("job-a"), "the answered start is not made again")
    agent.take(_reply_with(Command.job_start(_start("job-a", "a-2"))))
    assert_true(agent.holds("job-a"), "a new allocation is started")


def main() raises:
    test_the_flags_files_are_served_from_memory_and_no_other()
    test_a_pool_of_every_kind_becomes_the_pool_the_registry_serves()
    test_the_engine_takes_each_tuning_flag_and_the_curves_mode()
    test_a_rig_has_no_heartbeat_for_a_host_that_never_said_hello()
    test_an_agent_follows_the_allocation_a_reply_names()
    test_an_agent_retires_a_stop_for_a_job_it_never_held_and_will_not_start_it()
    test_an_agent_does_not_start_a_job_whose_result_was_answered()
    print("test_rig_support: PASS")
