# =============================================================================
# test_provider_bytes.mojo: the messages of the mount-provider protocol
# (`jobscheduler.provider.v1`) against crates/js-proto/tests/golden/
# provider_messages.hex, the bytes a provider built elsewhere is held to and
# the Rust test `every_message_of_the_protocol_has_its_golden_bytes`
# (crates/js-proto/tests/provider_service.rs) holds prost to.
#
# Every line decodes to the message it names. A message whose fields without
# presence are all set encodes to its line byte for byte; one with such a
# field at its default (a `Source` before attempts) encodes with that field
# written as 0, which prost leaves out (test_request_bytes.mojo holds those
# bytes to what prost reads).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from js_proto.provider import (
    KeptAttempt,
    MountMode,
    MountRequest,
    MountResponse,
    PrepareRequest,
    PrepareResponse,
    PrincipalClass,
    ReleaseRequest,
    ReleaseResponse,
    Source,
    SweepRequest,
    SweepResponse,
)

comptime GOLDEN = "golden/provider_messages.hex"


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


def _source(attempt: UInt64, principal_class: Int) -> Source:
    """The source of every line: the third source of the run `js.job-1`, as
    the agent of `host-1` names it."""
    return Source(String("host-1"), String("js.job-1"), UInt32(2), attempt, PrincipalClass(principal_class))


def _assert_source(source: Source, attempt: UInt64, principal_class: Int) raises:
    assert_equal(source.agent, "host-1")
    assert_equal(source.run, "js.job-1")
    assert_equal(source.index, UInt32(2))
    assert_equal(source.attempt, attempt)
    assert_equal(source.principal_class.value, principal_class)


def test_every_source_line_decodes() raises:
    var lines = _golden(GOLDEN)
    _assert_source(decode_proto[Source](_line(lines, "Source")), 0, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)
    _assert_source(decode_proto[Source](_line(lines, "SourceWithAttempt")), 3, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)
    _assert_source(decode_proto[Source](_line(lines, "SourceTrusted")), 3, PrincipalClass.PRINCIPAL_CLASS_TRUSTED)
    _assert_source(decode_proto[Source](_line(lines, "SourceUntrusted")), 3, PrincipalClass.PRINCIPAL_CLASS_UNTRUSTED)


def test_a_source_with_every_field_set_is_the_rust_bytes() raises:
    var lines = _golden(GOLDEN)
    assert_equal(encode_proto(_source(3, PrincipalClass.PRINCIPAL_CLASS_TRUSTED)), _line(lines, "SourceTrusted"))
    assert_equal(encode_proto(_source(3, PrincipalClass.PRINCIPAL_CLASS_UNTRUSTED)), _line(lines, "SourceUntrusted"))


def test_a_source_before_attempts_is_the_rust_bytes_with_its_defaults_written() raises:
    var lines = _golden(GOLDEN)
    # 20 00: attempt 0; 28 00: principal_class UNSPECIFIED.
    var want = _line(lines, "Source")
    want.append(0x20)
    want.append(0x00)
    want.append(0x28)
    want.append(0x00)
    assert_equal(encode_proto(_source(0, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)), want)
    var with_attempt = _line(lines, "SourceWithAttempt")
    with_attempt.append(0x28)
    with_attempt.append(0x00)
    assert_equal(encode_proto(_source(3, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)), with_attempt)


def test_the_requests_that_carry_a_source_decode() raises:
    var lines = _golden(GOLDEN)
    var prepare = decode_proto[PrepareRequest](_line(lines, "PrepareRequest"))
    _assert_source(prepare.source.value(), 0, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)
    assert_equal(prepare.ref_, "toolchains/clang-18")
    assert_equal(prepare.mode.value, MountMode.MOUNT_MODE_COPY_ON_WRITE)
    _assert_source(decode_proto[MountRequest](_line(lines, "MountRequest")).source.value(), 0, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)
    _assert_source(decode_proto[ReleaseRequest](_line(lines, "ReleaseRequest")).source.value(), 0, PrincipalClass.PRINCIPAL_CLASS_UNSPECIFIED)


def test_the_answers_are_the_rust_bytes() raises:
    var lines = _golden(GOLDEN)
    assert_equal(len(_line(lines, "PrepareResponse")), 0)
    assert_equal(len(encode_proto(PrepareResponse())), 0)
    assert_equal(len(_line(lines, "ReleaseResponse")), 0)
    assert_equal(len(encode_proto(ReleaseResponse())), 0)
    var mounted = _line(lines, "MountResponse")
    assert_equal(encode_proto(MountResponse(String("/srv/tier/job-1/2"))), mounted)
    assert_equal(decode_proto[MountResponse](mounted^).path, "/srv/tier/job-1/2")
    var swept = _line(lines, "SweepResponse")
    assert_equal(encode_proto(SweepResponse(UInt32(5))), swept)
    assert_equal(decode_proto[SweepResponse](swept^).released, UInt32(5))


def test_a_sweep_is_the_rust_bytes_with_and_without_attempts() raises:
    var lines = _golden(GOLDEN)
    var keep: List[String] = ["js.job-1", "js.job-2"]
    var plain = SweepRequest(String("host-1"), keep.copy(), List[KeptAttempt]())
    assert_equal(encode_proto(plain), _line(lines, "SweepRequest"))
    var kept: List[KeptAttempt] = [KeptAttempt(String("js.job-1"), UInt64(3))]
    assert_equal(encode_proto(kept[0]), _line(lines, "KeptAttempt"))
    var with_attempts = SweepRequest(String("host-1"), keep.copy(), kept.copy())
    var want = _line(lines, "SweepRequestWithAttempts")
    assert_equal(encode_proto(with_attempts), want)
    var read = decode_proto[SweepRequest](want^)
    assert_equal(read.agent, "host-1")
    assert_equal(len(read.keep), 2)
    assert_equal(read.keep[1], "js.job-2")
    assert_equal(len(read.keep_attempts), 1)
    assert_equal(read.keep_attempts[0].run, "js.job-1")
    assert_equal(read.keep_attempts[0].attempt, UInt64(3))


def test_the_golden_holds_one_line_per_sample() raises:
    var lines = _golden(GOLDEN)
    var names = String()
    for i in range(len(lines)):
        names += lines[i].name + ";"
    assert_equal(
        names,
        "Source;PrepareRequest;PrepareResponse;MountRequest;MountResponse;ReleaseRequest;ReleaseResponse;SweepRequest;SourceWithAttempt;KeptAttempt;SweepRequestWithAttempts;SourceTrusted;SourceUntrusted;SweepResponse;",
    )


def main() raises:
    test_every_source_line_decodes()
    test_a_source_with_every_field_set_is_the_rust_bytes()
    test_a_source_before_attempts_is_the_rust_bytes_with_its_defaults_written()
    test_the_requests_that_carry_a_source_decode()
    test_the_answers_are_the_rust_bytes()
    test_a_sweep_is_the_rust_bytes_with_and_without_attempts()
    test_the_golden_holds_one_line_per_sample()
    print("test_provider_bytes: PASS")
