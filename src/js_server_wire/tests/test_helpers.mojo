# =============================================================================
# test_helpers.mojo: what the tests of the program share, on its own: reading
# a value out of a log line, the host's messages and the replies, the status
# a refused call carries, and the child when the program refuses its flags.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_raises, assert_true

from async_rt.runtime.tcp_stream import TcpListener

from js_server_wire.agent import HostSession, hello_json, starts
from js_server_wire.calls import grpc_call, refusal_of, status_of
from js_server_wire.running import Running, port_of, value_after
from js_server_wire.setup import PROGRAM, staged
from grpc import GrpcError
from grpc.metadata import base64_encode_standard
from js_job_service.grpc import status_response
from js_job_service.tables import id_conflict
from js_proto.job import RefusalCode


def test_a_value_is_read_after_its_key_with_its_quotes_taken_off() raises:
    """`addr=` followed by a quoted or a bare address, in the middle or at
    the end of a line; a line without the key is refused."""
    assert_equal(
        value_after('INFO listening for the job service addr="127.0.0.1:4100" tls=false', "addr="),
        "127.0.0.1:4100",
    )
    assert_equal(value_after("INFO listening addr=127.0.0.1:4101", "addr="), "127.0.0.1:4101")
    assert_equal(port_of("127.0.0.1:4101"), UInt16(4101))
    with assert_raises(contains="no addr= in the line"):
        _ = value_after("INFO the store is open", "addr=")


def test_the_hosts_messages_and_the_starts_of_a_reply() raises:
    """The welcome's epoch and secret make the heartbeat; a reply's
    `job_start` commands are read in order, other commands and a reply with
    none are not starts."""
    var session = HostSession.of("farm-1", '{"epoch":3,"session":"s3cret","heartbeat_interval_ms":5000}')
    assert_equal(session.beat(), '{"host_id":"farm-1","epoch":3,"session":"s3cret","phase":"serving"}')
    assert_true('"host_id":"farm-1"' in hello_json("farm-1"))
    var reply = '{"commands":[{"type":"job_start","job_id":"a"},{"type":"job_stop","job_id":"b"},{"job_id":"c"},{"type":"job_start","job_id":"d"}]}'
    var found = starts(reply)
    assert_equal(len(found), 2)
    assert_equal(found[0], "a")
    assert_equal(found[1], "d")
    assert_equal(len(starts("{}")), 0)


def test_a_status_without_a_detail_carries_no_refusal() raises:
    """A `google.rpc.Status` holding only its code (a varint, skipped) has no
    detail; a status with no details field carries no refusal."""
    var code_only: List[UInt8] = [UInt8(0x08), UInt8(0x05)]
    assert_false(Bool(refusal_of(code_only)))
    var status = status_of(GrpcError.simple(UInt8(5), String("unknown-job")))
    assert_equal(Int(status.code), 5)
    assert_equal(status.message, "unknown-job")
    assert_false(Bool(status.refusal))


def test_the_refusal_the_program_packs_in_its_details_is_read_back() raises:
    """The details of the program's own refused answer (`status_response` of
    a job id conflict), base64 as the trailer carries them, read back as the
    refusal `JOB_ID_CONFLICT` with its code and message."""
    var answer = status_response(id_conflict())
    assert_true(Bool(answer.grpc_status_details))
    var text = base64_encode_standard(Span(answer.grpc_status_details.value()))
    var error = GrpcError.simple(answer.grpc_status, String("the job id names a different job"))
    error.details = Optional[List[UInt8]](List[UInt8](text.as_bytes()))
    var status = status_of(error)
    assert_equal(Int(status.code), 6)
    assert_true(Bool(status.refusal))
    assert_equal(
        status.refusal.value().code.value,
        RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT,
    )


def test_a_call_to_a_port_nobody_listens_on_is_unknown() raises:
    """A port the kernel freed: the call fails on the way and raises UNKNOWN
    with the failure's text."""
    var listener = TcpListener.bind_loopback(port=UInt16(0), backlog=Int32(1))
    var port = listener.local_port()
    _ = listener^
    var raised = False
    try:
        _ = grpc_call(port, "/jobscheduler.v1.JobService/GetJob", List[UInt8]())
    except status:
        raised = True
        assert_equal(Int(status.code), 2)
        assert_true(status.message.byte_length() > 0)
    assert_true(raised)


def test_a_program_that_is_not_there_is_not_started() raises:
    """Starting a path with no program is refused with the path."""
    with assert_raises(contains="could not be started"):
        _ = Running.start(staged("no-such-program"), List[String]())


def test_the_program_refuses_an_unknown_flag_with_status_2() raises:
    """The built program given a flag it does not know writes nothing to its
    standard output, says why on its standard error, and exits 2; a wait for
    a line it never wrote fails with what it did write."""
    var args: List[String] = ["--no-such-flag"]
    var running = Running.start(staged(String(PROGRAM)), args)
    var raised = String()
    try:
        _ = running.stdout_line("listening on")
    except e:
        raised = String(e)
    assert_true("no line holding `listening on`" in raised, raised)
    var exit = running.wait()
    assert_equal(Int(exit.exit_code), 2)
    assert_equal(running.stdout, "")
    assert_true("--no-such-flag" in running.stderr, running.stderr)
    with assert_raises(contains="to its standard error"):
        _ = running.stderr_line("listening")


def main() raises:
    test_a_value_is_read_after_its_key_with_its_quotes_taken_off()
    test_the_hosts_messages_and_the_starts_of_a_reply()
    test_a_status_without_a_detail_carries_no_refusal()
    test_a_call_to_a_port_nobody_listens_on_is_unknown()
    test_a_program_that_is_not_there_is_not_started()
    test_the_program_refuses_an_unknown_flag_with_status_2()
    print("test_helpers: PASS")
