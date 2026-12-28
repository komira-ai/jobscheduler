# =============================================================================
# test_reply_golden.mojo: the shared fixtures of the heartbeat reply as text,
# byte for byte, and what a reply reads from and writes to them.
#
# The port of the reply parts of crates/js-agent-wire/tests/golden.rs (the
# heartbeat_reply fixtures). The texts are the files of
# crates/js-agent-wire/tests/fixtures/wire/server/ (another test reads the
# files themselves).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.command import Command
from js_wire.reply import HeartbeatReply
from js_wire.vocab import Ack, StopReason

comptime FULL = "{\"commands\":[{\"type\":\"job_start\",\"job_id\":\"job-1\",\"allocation_id\":\"0123456789abcdef0123456789abcdef\",\"image\":\"registry.example.com/base/build:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"command\":[\"make\",\"all\"],\"os\":\"linux\",\"arch\":\"x86_64\",\"env\":{\"CI\":\"true\",\"LANG\":\"C\"},\"files\":[{\"name\":\"config.json\",\"contents\":\"{\\\"a\\\":1}\\n\"}],\"booked\":{\"cpu_millis\":4000,\"memory_bytes\":8589934592,\"disk_bytes\":21474836480,\"gpu_indices\":[0],\"open_files\":4096},\"wall_ms\":600000,\"network\":\"allow-list\",\"ports\":[{\"host\":8080,\"container\":80}],\"log_sink\":{\"endpoint\":\"https://s3.example.com\",\"region\":\"region-1\",\"bucket\":\"example-bucket\",\"prefix\":\"logs/job-1/\",\"path_style\":true},\"kind\":\"vm\",\"fuse\":true,\"layers\":[{\"type\":\"host_path\",\"path\":\"/opt/layers/base\"},{\"type\":\"image\",\"image\":\"registry.example.com/base/build:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"},{\"type\":\"provider\",\"provider\":\"registry\",\"ref\":\"ns/base:1\"}],\"mounts\":[{\"source\":{\"type\":\"host_path\",\"path\":\"/srv/data\"},\"target\":\"/data\",\"mode\":\"read_write\",\"sub_path\":\"sets/a\",\"no_exec\":true},{\"source\":{\"type\":\"provider\",\"provider\":\"cache\",\"ref\":\"cache-key-1\"},\"target\":\"/cache\",\"mode\":\"copy_on_write\"},{\"source\":{\"type\":\"host_path\",\"path\":\"/srv/ro\"},\"target\":\"/ro\"}],\"host_ports\":[{\"host_port\":9000,\"container_port\":9001},{\"host_port\":9100}],\"placed_at_ms\":1000,\"xcode\":\"16A100\",\"sizing\":{\"class\":\"root.crates.js-sched\",\"cpu\":\"class\",\"memory\":\"over-cap\"},\"egress_class\":\"target\",\"principal\":\"untrusted\",\"vm_outputs\":[\"/out/image.img\",\"/out/log.txt\"]},{\"type\":\"job_start\",\"job_id\":\"job-2\",\"allocation_id\":\"fedcba9876543210fedcba9876543210\",\"image\":\"registry.example.com/base/build:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"run\":{\"program\":\"/usr/bin/make\",\"args\":[\"-j\",\"4\"],\"env\":{\"MAKEFLAGS\":\"-s\"},\"cwd\":\"work/src\",\"inputs\":[{\"type\":\"stage\",\"stage_id\":\"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"dest\":\"in/stage\",\"placement\":\"read_only\"},{\"type\":\"mount\",\"root_name\":\"cache\",\"rel\":\"inputs/a\",\"dest\":\"in/cache\"},{\"type\":\"tree\",\"digest\":\"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"dest\":\"in/tree\",\"placement\":\"writable\",\"unavailable\":\"job_stages\"}],\"outputs\":[{\"path\":\"out/result.txt\",\"kind\":\"file\"},{\"path\":\"out/dir\",\"kind\":\"dir\"}],\"network\":\"loopback_unix\",\"local_mounts\":true},\"booked\":{\"cpu_millis\":2000,\"memory_bytes\":4294967296,\"gpu_indices\":[1]},\"wall_ms\":60000,\"isolation\":\"host\",\"placed_at_ms\":2000,\"principal\":\"trusted\"},{\"type\":\"job_start\",\"job_id\":\"job-3\",\"allocation_id\":\"00112233445566778899aabbccddeeff\",\"command\":[\"/bin/sh\",\"-c\",\"true\"],\"booked\":{\"cpu_millis\":1000,\"memory_bytes\":1073741824},\"wall_ms\":30000,\"fuse_device\":true,\"layers\":[{\"type\":\"host_path\",\"path\":\"/opt/layers/root\"}]},{\"type\":\"job_stop\",\"job_id\":\"job-1\"},{\"type\":\"job_stop\",\"job_id\":\"job-2\",\"reason\":\"cancelled\"},{\"type\":\"job_stop\",\"job_id\":\"job-3\",\"reason\":\"ended\"},{\"type\":\"job_stop\",\"job_id\":\"job-4\",\"reason\":\"replaced\"},{\"type\":\"job_stop\",\"job_id\":\"job-5\",\"reason\":\"orphan_expired\"},{\"type\":\"job_stop\",\"job_id\":\"job-6\",\"reason\":\"operator\"},{\"type\":\"job_stop\",\"job_id\":\"job-7\",\"reason\":\"unknown\"},{\"type\":\"unknown\"}],\"result_acks\":[{\"run_id\":\"run-1\",\"ack\":\"ACCEPTED\"},{\"run_id\":\"run-2\",\"ack\":\"DUPLICATE\"},{\"run_id\":\"run-3\",\"ack\":\"STALE\"},{\"run_id\":\"run-4\",\"ack\":\"MISMATCH\"},{\"run_id\":\"run-5\",\"ack\":\"UNKNOWN\"}],\"taint_ack\":true,\"taint_cleared_ack\":true,\"host_taint\":{\"reason\":\"host-job\",\"run_id\":\"run-1\",\"check\":\"new_mount\"},\"exclusive\":\"7-1\",\"job_acks\":[{\"job_id\":\"job-1\",\"ack\":\"ACCEPTED\"},{\"job_id\":\"job-2\",\"ack\":\"DUPLICATE\"},{\"job_id\":\"job-3\",\"ack\":\"STALE\"},{\"job_id\":\"job-4\",\"ack\":\"MISMATCH\"},{\"job_id\":\"job-5\",\"ack\":\"UNKNOWN\"}],\"retired_acks\":[\"job-0\",\"job-9\"],\"unknown_jobs\":[\"job-8\"],\"log_grant\":{\"access_key_id\":\"example-key-id\",\"secret_access_key\":\"example-secret-value\",\"session_token\":\"example-session-token\",\"expires_at_ms\":123456789},\"beat_now\":true}"
comptime MINIMAL = "{\"commands\":[],\"result_acks\":[],\"taint_ack\":false}"


def test_the_minimal_reply_fixture_reads_and_writes_the_same_text() raises:
    """The shortest reply a server sends decodes to an empty reply and
    encodes to the same bytes."""
    var body = HeartbeatReply.decode(MINIMAL)
    assert_equal(len(body.commands), 0)
    assert_equal(len(body.result_acks), 0)
    assert_false(body.taint_ack)
    assert_equal(body.encode(), MINIMAL)
    var check = body.validate()
    assert_equal(len(check.refused), 0)


def test_the_full_reply_fixture_reads_every_member() raises:
    """The fixture with every member set decodes to what it holds: three job
    starts, seven stops with every reason, an unknown command, the five
    verdicts, both acknowledgements of a taint, the taint, the lease, the job
    acknowledgements, the retired and unknown ids, the grant and the beat."""
    var body = HeartbeatReply.decode(FULL)
    assert_equal(len(body.commands), 11)
    assert_true(body.commands[0].is_job_start())
    assert_equal(body.commands[0].start.value().job_id, "job-1")
    assert_true(body.commands[1].is_job_start())
    assert_true(body.commands[2].is_job_start())
    assert_equal(body.commands[2].start.value().job_id, "job-3")
    for i in range(3, 10):
        assert_true(body.commands[i].is_job_stop())
        assert_equal(body.commands[i].job_id, String("job-") + String(i - 2))
    assert_false(Bool(body.commands[3].reason))
    assert_true(body.commands[4].reason.value() == StopReason.Cancelled)
    assert_true(body.commands[5].reason.value() == StopReason.Ended)
    assert_true(body.commands[6].reason.value() == StopReason.Replaced)
    assert_true(body.commands[7].reason.value() == StopReason.OrphanExpired)
    assert_true(body.commands[8].reason.value() == StopReason.Operator)
    assert_true(body.commands[9].reason.value() == StopReason.Unknown)
    assert_true(body.commands[10].is_unknown())

    assert_equal(len(body.result_acks), 5)
    assert_true(body.result_acks[0].ack == Ack.Accepted)
    assert_true(body.result_acks[1].ack == Ack.Duplicate)
    assert_true(body.result_acks[2].ack == Ack.Stale)
    assert_true(body.result_acks[3].ack == Ack.Mismatch)
    assert_true(body.result_acks[4].ack == Ack.Unknown)
    assert_equal(body.result_acks[4].run_id, "run-5")
    assert_true(body.taint_ack)
    assert_true(body.taint_cleared_ack)
    assert_equal(body.host_taint.value().reason, "host-job")
    assert_equal(body.host_taint.value().run_id.value(), "run-1")
    assert_equal(body.host_taint.value().check.value(), "new_mount")
    assert_equal(body.exclusive.value(), "7-1")
    assert_equal(len(body.job_acks), 5)
    assert_true(body.job_acks[3].ack == Ack.Mismatch)
    assert_equal(body.job_acks[3].job_id, "job-4")
    assert_equal(len(body.retired_acks), 2)
    assert_equal(body.retired_acks[1], "job-9")
    assert_equal(len(body.unknown_jobs), 1)
    assert_equal(body.unknown_jobs[0], "job-8")
    assert_equal(body.log_grant.value().access_key_id, "example-key-id")
    assert_equal(body.log_grant.value().expires_at_ms, 123456789)
    assert_true(body.beat_now)


def test_the_full_reply_fixture_encodes_to_the_same_text() raises:
    """Decoding the fixture and encoding it again gives the same bytes: no
    member is lost, renamed or reordered."""
    assert_equal(HeartbeatReply.decode(FULL).encode(), FULL)


def test_the_full_reply_fixture_is_valid() raises:
    """Every command of the fixture passes, nothing is refused and every
    other part has no verdict."""
    var body = HeartbeatReply.decode(FULL)
    var check = body.validate()
    assert_equal(len(check.commands), len(body.commands))
    assert_equal(len(check.refused), 0)
    assert_true(not Bool(check.acks))
    assert_true(not Bool(check.exclusive))
    assert_true(not Bool(check.job_acks))
    assert_true(not Bool(check.retired_acks))
    assert_true(not Bool(check.unknown_jobs))
    assert_true(not Bool(check.log_grant))
    assert_true(not Bool(check.host_taint))


def main() raises:
    test_the_minimal_reply_fixture_reads_and_writes_the_same_text()
    test_the_full_reply_fixture_reads_every_member()
    test_the_full_reply_fixture_encodes_to_the_same_text()
    test_the_full_reply_fixture_is_valid()
    print("test_reply_golden: PASS")
