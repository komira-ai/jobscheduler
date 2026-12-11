# =============================================================================
# test_request_bytes.mojo: requests of the job service encode, through
# komira's proto_codec, to the bytes prost writes for them in Rust.
#
# The golden is crates/js-proto/tests/golden/mojo_bytes.hex, which the Rust
# test `prost_writes_the_requests_of_the_golden` (crates/js-proto/tests/
# mojo_bytes.rs) holds prost to: so a request a Mojo client sends is the
# request a Rust client sends, byte for byte, and each decodes back to itself.
# The last line is a `Source` with its implicit fields at their defaults,
# which proto_codec writes and prost leaves out; the Rust test
# `prost_reads_the_defaults_proto_codec_writes` reads it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto


from js_proto.provider import PrincipalClass, Source
from js_proto.service import CancelJobRequest, CordonHostRequest, GetJobRequest, GetLogsRequest, LogStream

comptime GOLDEN = "golden/mojo_bytes.hex"


@fieldwise_init
struct _Line(Copyable, Movable):
    """One line of a golden: its name (empty for a line without one) and its
    bytes."""

    var name: String
    var bytes: List[UInt8]


def _hex_digit(c: UInt8) raises -> Int:
    var n = Int(c)
    if n >= ord("0") and n <= ord("9"):
        return n - ord("0")
    if n >= ord("a") and n <= ord("f"):
        return n - ord("a") + 10
    if n >= ord("A") and n <= ord("F"):
        return n - ord("A") + 10
    raise Error(String("not a hex digit: ") + chr(n))


def _golden(path: String) raises -> List[_Line]:
    """The lines of the golden file `path`, as crates/js-proto reads it: hex
    pairs separated by white space, what follows `#` on a line a comment, and
    the text before a `:` the line's name. A line without a name adds its
    bytes to the last line without one; a line with only a comment is
    skipped."""
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var b = text.as_bytes()
    var n = len(b)
    var lines = List[_Line]()
    var unnamed = -1
    var i = 0
    while i < n:
        var end = i
        while end < n and Int(b[end]) != ord("\n"):
            end += 1
        var stop = i
        while stop < end and Int(b[stop]) != ord("#"):
            stop += 1
        var start = i
        var name = String()
        for k in range(i, stop):
            if Int(b[k]) == ord(":"):
                for c in range(i, k):
                    if Int(b[c]) != ord(" "):
                        name += chr(Int(b[c]))
                start = k + 1
                break
        var bytes = List[UInt8]()
        var high = -1
        for k in range(start, stop):
            var c = Int(b[k])
            if c == ord(" ") or c == ord("\t") or c == ord("\r"):
                if high >= 0:
                    raise Error(String("half a byte in ") + path)
                continue
            if high < 0:
                high = _hex_digit(b[k])
            else:
                bytes.append(UInt8(high * 16 + _hex_digit(b[k])))
                high = -1
        if high >= 0:
            raise Error(String("half a byte in ") + path)
        if start > i:
            lines.append(_Line(name^, bytes^))
        elif len(bytes) > 0:
            if unnamed < 0:
                unnamed = len(lines)
                lines.append(_Line(String(), List[UInt8]()))
            lines[unnamed].bytes.extend(Span(bytes))
        i = end + 1
    return lines^


def _line(lines: List[_Line], name: String) raises -> List[UInt8]:
    for i in range(len(lines)):
        if lines[i].name == name:
            return lines[i].bytes.copy()
    raise Error(String("no golden line ") + name)


def test_get_job_request_is_the_rust_bytes() raises:
    var want = _line(_golden(GOLDEN), "GetJobRequest")
    assert_equal(encode_proto(GetJobRequest(String("job-1"))), want)
    assert_equal(decode_proto[GetJobRequest](want^).job_id, "job-1")


def test_cancel_job_request_is_the_rust_bytes() raises:
    var want = _line(_golden(GOLDEN), "CancelJobRequest")
    assert_equal(encode_proto(CancelJobRequest(String("job-1"))), want)
    assert_equal(decode_proto[CancelJobRequest](want^).job_id, "job-1")


def test_an_optional_field_that_is_set_is_the_rust_bytes() raises:
    var want = _line(_golden(GOLDEN), "CordonHostRequest")
    assert_equal(encode_proto(CordonHostRequest(String("host-1"), Optional[UInt32](600))), want)
    var read = decode_proto[CordonHostRequest](want^)
    assert_equal(read.host_id, "host-1")
    assert_equal(read.cordon_secs.value(), UInt32(600))


def test_a_request_of_every_presence_and_an_enum_is_the_rust_bytes() raises:
    var want = _line(_golden(GOLDEN), "GetLogsRequest")
    var request = GetLogsRequest(
        String("job-1"),
        LogStream(LogStream.LOG_STREAM_STDERR),
        Optional[UInt64](4096),
        Optional[UInt32](65536),
        Optional[Bool](True),
        Optional[UInt32](2),
    )
    assert_equal(encode_proto(request), want)
    var read = decode_proto[GetLogsRequest](want^)
    assert_equal(read.job_id, "job-1")
    assert_equal(read.stream.value, LogStream.LOG_STREAM_STDERR)
    assert_equal(read.from_offset.value(), UInt64(4096))
    assert_equal(read.max_bytes.value(), UInt32(65536))
    assert_true(read.follow.value())
    assert_equal(read.attempt.value(), UInt32(2))


def test_an_unset_optional_field_is_not_written() raises:
    # Without `cordon_secs` the request is its `host_id` alone, as prost
    # writes it: the golden line less its last field (10 d8 04).
    var want = _line(_golden(GOLDEN), "CordonHostRequest")
    _ = want.pop()
    _ = want.pop()
    _ = want.pop()
    assert_equal(encode_proto(CordonHostRequest(String("host-1"), Optional[UInt32]())), want)
    assert_false(Bool(decode_proto[CordonHostRequest](want^).cordon_secs))


def test_implicit_defaults_are_written_and_read_back() raises:
    var want = _line(_golden(GOLDEN), "SourceDefaultsWritten")
    var source = Source(String("host-1"), String("js.job-1"), UInt32(2), UInt64(0), PrincipalClass(PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED))
    assert_equal(encode_proto(source), want)
    var read = decode_proto[Source](want^)
    assert_equal(read.agent, "host-1")
    assert_equal(read.run, "js.job-1")
    assert_equal(read.index, UInt32(2))
    assert_equal(read.attempt, UInt64(0))
    assert_equal(read.principal_class.value, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)


def test_the_golden_holds_the_lines_both_tests_read() raises:
    var lines = _golden(GOLDEN)
    var names = String()
    for i in range(len(lines)):
        names += lines[i].name + ";"
    assert_equal(names, "GetJobRequest;CancelJobRequest;CordonHostRequest;GetLogsRequest;SourceDefaultsWritten;")


def main() raises:
    test_get_job_request_is_the_rust_bytes()
    test_cancel_job_request_is_the_rust_bytes()
    test_an_optional_field_that_is_set_is_the_rust_bytes()
    test_a_request_of_every_presence_and_an_enum_is_the_rust_bytes()
    test_an_unset_optional_field_is_not_written()
    test_implicit_defaults_are_written_and_read_back()
    test_the_golden_holds_the_lines_both_tests_read()
    print("test_request_bytes: PASS")
