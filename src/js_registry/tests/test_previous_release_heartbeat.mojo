# Ported from crates/js-registry/tests/previous_release_heartbeat.rs, on the
# files of release v0.1.208 that BUCK stages in the test's directory
# (`test_data`). Difference: a Mojo `HeartbeatReply` has no equality, so the
# round trip through the wire compares the reply's encoding with that of the
# decoded copy.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import PoolConfig
from js_registry.testing import Fixture, class_, cred, fixture_of, heartbeat, host, map
from js_types import ProviderId, Resources, Shape
from js_wire import Heartbeat, HeartbeatReply, HeldRun, HeldState, Hello, Welcome


def _read(path: String) raises -> String:
    var text: String
    with open(path, "r") as f:
        text = f.read()
    return text


def pool(os: String, arch: String) raises -> PoolConfig:
    var resources = Resources.new(4000, UInt64(8) << 30, 0, Optional[String]()).with_disk_bytes(UInt64(100) << 30)
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", os.copy()))
    pairs.append(("arch", arch.copy()))
    var shape = Shape.new(resources^, map(pairs))
    return PoolConfig.new(ProviderId.new("builders"), class_(), shape^, 2)


def hello_of(path: String) raises -> Hello:
    return Hello.decode(_read(path))


def heartbeat_of(welcome: Welcome) raises -> Heartbeat:
    var beat = Heartbeat.decode(_read("v0.1.208/heartbeat.json"))
    beat.epoch = welcome.epoch
    beat.session = welcome.session.copy()
    return beat^


def assert_no_command(reply: HeartbeatReply) raises:
    assert_equal(len(reply.commands), 0)
    assert_equal(len(reply.result_acks), 0)
    assert_false(reply.taint_ack)
    assert_false(Bool(reply.exclusive))
    assert_equal(len(reply.job_acks), 0)
    assert_equal(len(reply.retired_acks), 0)
    assert_false(Bool(reply.log_grant))


# (ported)
def test_the_v0_1_208_heartbeat_is_answered_with_no_command_and_no_result_acknowledgement() raises:
    var fx = fixture_of(pool("linux", "x86_64"))
    var welcome = fx.hello(hello_of("v0.1.208/hello_per_job.json"), cred("t"))
    var beat = heartbeat_of(welcome)
    assert_equal(len(beat.held), 2)
    assert_equal(len(beat.results), 2)

    var reply = fx.registry.heartbeat(beat, cred("t"))
    assert_no_command(reply)
    assert_equal(len(fx.registry.hosts()), 1)
    assert_true(fx.registry.hosts()[0].id == host("builder-01"))

    var wire = reply.encode()
    var back = HeartbeatReply.decode(wire)
    assert_equal(back.encode(), wire)
    assert_equal(len(back.validate().refused), 0)


# (ported)
def test_the_v0_1_208_heartbeat_is_answered_the_same_when_it_is_repeated() raises:
    var fx = fixture_of(pool("linux", "x86_64"))
    var welcome = fx.hello(hello_of("v0.1.208/hello_per_job.json"), cred("t"))
    var beat = heartbeat_of(welcome)
    var first = fx.registry.heartbeat(beat, cred("t"))
    var second = fx.registry.heartbeat(beat, cred("t"))
    assert_equal(second.encode(), first.encode())
    assert_equal(len(second.commands), 0)
    assert_equal(len(fx.registry.hosts()), 1)
    assert_true(fx.registry.hosts()[0].id == host("builder-01"))


# (ported)
def test_a_v0_1_208_native_hello_with_a_held_run_is_released_by_the_next_heartbeat() raises:
    var fx = fixture_of(pool("macos", "aarch64"))
    var said = hello_of("v0.1.208/hello_native.json")
    assert_equal(len(said.held), 1)
    assert_true(said.held[0].state == HeldState.Running)
    var welcome = fx.hello(said, cred("t"))
    assert_true(fx.registry.hosts()[0].releasing)

    var beat = fx.heartbeat("mac-01", welcome.epoch)
    beat.held = said.held.copy()
    var reply = fx.registry.heartbeat(beat, cred("t"))
    assert_equal(len(reply.commands), 0)
    assert_equal(len(reply.result_acks), 0)
    assert_true(fx.registry.hosts()[0].releasing)

    beat.held = List[HeldRun]()
    var quiet = fx.registry.heartbeat(beat, cred("t"))
    assert_equal(len(quiet.commands), 0)
    assert_false(fx.registry.hosts()[0].releasing)


def main() raises:
    test_the_v0_1_208_heartbeat_is_answered_with_no_command_and_no_result_acknowledgement()
    test_the_v0_1_208_heartbeat_is_answered_the_same_when_it_is_repeated()
    test_a_v0_1_208_native_hello_with_a_held_run_is_released_by_the_next_heartbeat()
    print("test_previous_release_heartbeat: PASS")
