# =============================================================================
# test_submit_bytes.mojo: the bytes a Rust client sends for a fully
# populated submit, crates/js-proto/tests/golden/submit_job_request.hex
# (the request tests/common/mod.rs builds, which the Rust tests of
# tests/wire.rs hold prost to), decode through komira's proto_codec to that
# request, field by field, and what proto_codec writes for it decodes back to
# the same request.
#
# proto_codec does not write these bytes back exactly: it writes map entries
# in the order it holds them and the fields of a message with no presence
# even at their defaults, which prost does not (test_request_bytes.mojo holds
# the requests both write alike).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from js_proto.job import ExecMode, NetworkLevel, Runtime
from js_proto.service import SubmitJobRequest

comptime GOLDEN = "golden/submit_job_request.hex"
comptime IMAGE = "registry.example/app@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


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


def _assert_the_submit(request: SubmitJobRequest) raises:
    """Asserts that `request` is the request of tests/common/mod.rs."""
    var spec = request.spec.value().copy()
    assert_equal(spec.job_id, "job-1")
    assert_equal(spec.image, IMAGE)
    assert_equal(spec.command, "/bin/run")
    assert_equal(len(spec.args), 2)
    assert_equal(spec.args[0], "--fast")
    assert_equal(spec.args[1], "input")
    assert_equal(len(spec.env), 2)
    assert_equal(spec.env["A_VAR"], "1")
    assert_equal(spec.env["B_VAR"], "2")
    var needs = spec.needs.value().copy()
    assert_equal(needs.cpu_millis, UInt64(1500))
    assert_equal(needs.memory_bytes, UInt64(2147483648))
    assert_equal(needs.disk_bytes.value(), UInt64(1073741824))
    assert_equal(needs.gpus, UInt32(1))
    assert_equal(needs.gpu_class, "nvidia-a100-sxm4-80gb")
    assert_true(needs.whole_host)
    assert_false(Bool(needs.open_files))
    var constraints = spec.constraints.value().copy()
    assert_equal(constraints.os, "linux")
    assert_equal(constraints.arch, "x86_64")
    assert_equal(constraints.exec.value, ExecMode.EXEC_MODE_CONTAINER)
    assert_false(Bool(constraints.accelerator))
    assert_equal(spec.wall_limit_seconds.value(), UInt64(3600))
    assert_equal(spec.network.value, NetworkLevel.NETWORK_LEVEL_ALLOW_LIST)
    assert_equal(len(spec.ports), 1)
    assert_equal(spec.ports[0].host_port, UInt32(8080))
    assert_equal(spec.ports[0].container_port, UInt32(80))
    assert_equal(len(spec.files), 1)
    assert_equal(spec.files[0].name, "upload-url")
    assert_equal(spec.files[0].contents, "presigned-url-text")
    assert_equal(spec.priority, Int32(7))
    assert_equal(len(spec.labels), 2)
    assert_equal(spec.labels["kind"], "test")
    assert_equal(spec.labels["team"], "build")
    assert_equal(spec.history_key, "")
    assert_equal(len(spec.host_ports), 0)
    assert_equal(len(spec.layers), 0)
    assert_equal(len(spec.mounts), 0)
    assert_false(Bool(spec.native))
    assert_false(Bool(spec.retry))
    assert_false(Bool(spec.callback))
    assert_equal(spec.runtime.value, Runtime.RUNTIME_UNSPECIFIED)
    assert_false(Bool(spec.vm))


def test_the_rust_bytes_of_a_submit_decode_to_its_fields() raises:
    var lines = _golden(GOLDEN)
    assert_equal(len(lines), 1)
    assert_equal(len(lines[0].bytes), 300)
    _assert_the_submit(decode_proto[SubmitJobRequest](lines[0].bytes.copy()))


def test_what_proto_codec_writes_for_it_decodes_to_the_same_submit() raises:
    var lines = _golden(GOLDEN)
    var request = decode_proto[SubmitJobRequest](lines[0].bytes.copy())
    _assert_the_submit(decode_proto[SubmitJobRequest](encode_proto(request)))


def main() raises:
    test_the_rust_bytes_of_a_submit_decode_to_its_fields()
    test_what_proto_codec_writes_for_it_decodes_to_the_same_submit()
    print("test_submit_bytes: PASS")
