# =============================================================================
# test_start_modes.mojo: the members of a job start that change how the job
# runs: `isolation`, `fuse`, `fuse_device`, `kind`, `vm_outputs`, `xcode`, the
# classes, `log_sink` and `sizing`.
#
# The port of crates/js-agent-wire/tests/host_start.rs, fuse_start.rs,
# fuse_device_start.rs, vm_start.rs, vm_outputs.rs, xcode_start.rs,
# start_fence.rs and the start parts of start_classes.rs and log_fields.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.caps import is_xcode_build
from js_wire.class_ import EgressClass, PrincipalClass
from js_wire.error import Rule, ValidationError
from js_wire.kind import StartKind
from js_wire.limits import MAX_PATH_LEN, MAX_VM_OUTPUTS, MAX_XCODE_BUILD_LEN
from js_wire.log_sink import LogSink
from js_wire.refusal import INVALID_JOB, INVALID_LOG_SINK
from js_wire.start import BookedResources, JobStartSpec
from js_wire.vocab import Isolation

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime OLD_HEAD = '{"job_id":"job-1","allocation_id":"alloc-1","image":"ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","command":["make"],"booked":{"cpu_millis":4000,"memory_bytes":8589934592},"wall_ms":60000'


def _old() -> String:
    return String(OLD_HEAD) + "}"


def _with(extra: String) -> String:
    return String(OLD_HEAD) + "," + extra + "}"


def _make() -> List[String]:
    var out = List[String]()
    out.append("make")
    return out^


def _start() -> JobStartSpec:
    return JobStartSpec(
        "job-1",
        "alloc-1",
        BookedResources(4000, 8589934592),
        60000,
        image=String("ubuntu:24.04@") + DIGEST,
        command=_make(),
    )


def _fault(spec: JobStartSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _sink_fault(spec: JobStartSpec) -> Optional[ValidationError]:
    try:
        _ = spec.log_sink_checked()
    except e:
        return Optional[ValidationError](e)
    return None


def _decode_failed(text: String) -> Bool:
    try:
        _ = JobStartSpec.decode(text)
    except:
        return True
    return False


def _refused(spec: JobStartSpec, field: StaticString, rule: Rule, code: StaticString) raises:
    var f = _fault(spec)
    assert_true(Bool(f))
    var e = f.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(code))


def _accepted(spec: JobStartSpec) raises:
    assert_true(not Bool(_fault(spec)))


def _start_of(job_id: String) -> JobStartSpec:
    var s = _start()
    s.job_id = job_id.copy()
    return s^


def _sink() -> LogSink:
    return LogSink("https://store.example", "us-east-1", "logs", "js/build-42/", True)


def _sunk() -> JobStartSpec:
    var s = _start_of("build-42")
    s.log_sink = _sink()
    return s^


# ---- isolation -------------------------------------------------------------


def test_isolation_is_additive_on_the_wire() raises:
    """A start without `isolation` reads as contained, validates and encodes
    to its own bytes; a host start writes `"isolation":"host"` beside the old
    text and reads back to itself; a value this version cannot name fails to
    decode."""
    var old = JobStartSpec.decode(_old())
    assert_true(old.isolation == Isolation.Contained)
    _accepted(old)
    assert_equal(old.encode(), _old())
    var host = _start()
    host.isolation = Isolation.Host
    assert_equal(host.encode(), _with('"isolation":"host"'))
    var back = JobStartSpec.decode(_with('"isolation":"host"'))
    assert_true(back.isolation == Isolation.Host)
    _accepted(back)
    assert_true(_decode_failed(_with('"isolation":"privileged"')))
    var spelled = JobStartSpec.decode(_with('"isolation":"contained"'))
    assert_equal(spelled.encode(), _old())


def test_only_contained_is_left_out_of_a_start() raises:
    """Only `contained` is the value a start leaves out: a host start keeps
    its field, so an agent never runs it contained."""
    assert_true(Isolation.Contained.is_contained())
    assert_false(Isolation.Host.is_contained())


# ---- fuse ------------------------------------------------------------------


def test_a_fuse_start_encodes_the_key_and_reads_back() raises:
    """A start with `fuse` writes `"fuse":true` beside the old text, reads
    back to the same text and validates."""
    var s = _start()
    s.fuse = True
    assert_equal(s.encode(), _with('"fuse":true'))
    var back = JobStartSpec.decode(_with('"fuse":true'))
    assert_true(back.fuse)
    _accepted(back)


def test_a_start_without_fuse_leaves_the_key_out() raises:
    """A start without `fuse` writes no `fuse` key at all (exactly the old
    text), a start of the release before reads with it false, and an explicit
    `false` reads the same."""
    assert_equal(_start().encode(), _old())
    assert_false("fuse" in _start().encode())
    assert_false(JobStartSpec.decode(_old()).fuse)
    var explicit = JobStartSpec.decode(_with('"fuse":false'))
    assert_false(explicit.fuse)
    assert_equal(explicit.encode(), _old())


def test_fuse_is_not_allowed_with_host_isolation() raises:
    """A host start with `fuse` is refused on `fuse` as inconsistent
    (`invalid-job`); a host start without it and a contained start with it
    validate."""
    var s = _start()
    s.isolation = Isolation.Host
    s.fuse = True
    _refused(s, "fuse", Rule.Inconsistent, INVALID_JOB)
    s.fuse = False
    _accepted(s)
    var contained = _start()
    contained.fuse = True
    _accepted(contained)


# ---- fuse_device -----------------------------------------------------------


def test_a_device_only_start_encodes_the_key_and_reads_back() raises:
    """A start with `fuse_device` writes `"fuse_device":true` and no `fuse`
    key, reads back with only the device set and validates."""
    var s = _start()
    s.fuse_device = True
    assert_equal(s.encode(), _with('"fuse_device":true'))
    var back = JobStartSpec.decode(_with('"fuse_device":true'))
    assert_true(back.fuse_device)
    assert_false(back.fuse)
    _accepted(back)


def test_a_start_without_fuse_device_is_the_old_start() raises:
    """A start without `fuse_device` writes no such key, and a start of the
    release before (or with an explicit `false`) reads with it false."""
    assert_false("fuse_device" in _start().encode())
    assert_false(JobStartSpec.decode(_old()).fuse_device)
    assert_equal(JobStartSpec.decode(_with('"fuse_device":false')).encode(), _old())


def test_fuse_device_is_not_allowed_on_the_host_or_with_fuse() raises:
    """A host start with `fuse_device`, and a contained start that asks for
    both modes, are refused on `fuse_device` as inconsistent; a host start
    with neither and a contained start with `fuse` alone validate."""
    var host = _start()
    host.isolation = Isolation.Host
    host.fuse_device = True
    _refused(host, "fuse_device", Rule.Inconsistent, INVALID_JOB)
    var both = _start()
    both.fuse = True
    both.fuse_device = True
    _refused(both, "fuse_device", Rule.Inconsistent, INVALID_JOB)
    host.fuse_device = False
    _accepted(host)
    both.fuse_device = False
    _accepted(both)


# ---- kind ------------------------------------------------------------------


def test_a_start_without_kind_is_an_action_and_encodes_as_before() raises:
    """A start of a server that predates `kind` reads as an action,
    validates, and an action start writes exactly the old text."""
    var old = JobStartSpec.decode(_old())
    assert_true(old.kind == StartKind.Action)
    _accepted(old)
    assert_equal(_start().encode(), _old())


def test_a_vm_start_says_kind_vm_and_reads_back() raises:
    """A VM start writes `"kind":"vm"` beside the old text, reads back to
    itself and validates."""
    var s = _start()
    s.kind = StartKind.Vm
    assert_equal(s.encode(), _with('"kind":"vm"'))
    var back = JobStartSpec.decode(_with('"kind":"vm"'))
    assert_true(back.kind == StartKind.Vm)
    _accepted(back)


def test_an_unknown_kind_fails_to_decode() raises:
    """A start of a kind this version cannot name fails to decode, so an
    agent never runs it as an action."""
    assert_true(_decode_failed(_with('"kind":"pod"')))
    assert_true(_decode_failed(_with('"kind":""')))


# ---- vm_outputs ------------------------------------------------------------


def _vm(paths: List[String]) -> JobStartSpec:
    var s = _start()
    s.kind = StartKind.Vm
    s.vm_outputs = paths.copy()
    return s^


def _paths(a: String, b: String = String()) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    if b.byte_length() > 0:
        out.append(b.copy())
    return out^


def _vm_refused(paths: List[String], rule: Rule) raises:
    _refused(_vm(paths), "vm_outputs", rule, INVALID_JOB)


def test_a_start_without_vm_outputs_reads_with_none_and_is_written_without_the_key() raises:
    """A VM start of a server from before the field decodes with no output
    and encodes back to the same bytes, with no `vm_outputs` key."""
    var text = _with('"kind":"vm"')
    var read = JobStartSpec.decode(text)
    assert_equal(len(read.vm_outputs), 0)
    assert_equal(read.encode(), text)


def test_a_start_with_vm_outputs_is_written_with_the_key_and_reads_back() raises:
    """A start with outputs writes the key as the last member and reads back
    the same outputs."""
    var s = _vm(_paths("/work/.kbf-out/pack", "/work/.kbf-out/log"))
    var text = s.encode()
    assert_true(text.endswith('"vm_outputs":["/work/.kbf-out/pack","/work/.kbf-out/log"]}'))
    var back = JobStartSpec.decode(text)
    assert_equal(len(back.vm_outputs), 2)
    assert_equal(back.vm_outputs[1], "/work/.kbf-out/log")
    assert_equal(back.encode(), text)


def test_a_vm_start_declares_outputs_up_to_the_cap() raises:
    """A VM start with distinct plain absolute paths passes, up to the cap,
    and one output more is refused as too many."""
    _accepted(_vm(_paths("/a", "/work/.kbf-out/pack")))
    var most = List[String]()
    for i in range(MAX_VM_OUTPUTS):
        most.append(String("/out/") + String(i))
    _accepted(_vm(most))
    most.append("/out/over")
    _vm_refused(most, Rule.TooMany)


def test_an_action_start_that_names_an_output_is_refused() raises:
    """A start that is not a VM one is refused when it names an output,
    naming the field, and passes once the list is empty."""
    var s = _vm(_paths("/work/pack"))
    s.kind = StartKind.Action
    _refused(s, "vm_outputs", Rule.Inconsistent, INVALID_JOB)
    s.vm_outputs.clear()
    _accepted(s)


def test_a_vm_output_that_is_not_a_plain_absolute_path_is_refused() raises:
    """Each way a path is not plain is refused with its rule: relative,
    empty, `..`, `.`, an empty component, a trailing slash, NUL, `/` alone and
    one byte over the path bound; the longest path is accepted."""
    _vm_refused(_paths("work/pack"), Rule.Escapes)
    _vm_refused(_paths(""), Rule.Empty)
    _vm_refused(_paths("/work/../pack"), Rule.Escapes)
    _vm_refused(_paths("/work/./pack"), Rule.Empty)
    _vm_refused(_paths("/work//pack"), Rule.Empty)
    _vm_refused(_paths("/work/pack/"), Rule.Empty)
    _vm_refused(_paths("/work/pa\0ck"), Rule.BadChars)
    _vm_refused(_paths("/"), Rule.Empty)
    var longest = String("/") + String("a") * (MAX_PATH_LEN - 1)
    _accepted(_vm(_paths(longest)))
    _vm_refused(_paths(longest + "a"), Rule.TooLong)


def test_a_vm_output_named_twice_is_refused() raises:
    """The same path twice is refused as a repeat, while two paths that
    differ only in case are both accepted."""
    _vm_refused(_paths("/work/pack", "/work/pack"), Rule.Duplicate)
    _accepted(_vm(_paths("/work/pack", "/work/Pack")))


# ---- xcode -----------------------------------------------------------------


def test_an_xcode_start_encodes_the_build_and_reads_back() raises:
    """A start with a build writes `"xcode":"16C5032a"` beside the old text,
    reads back with the same build and validates."""
    var s = _start()
    s.xcode = Optional[String]("16C5032a")
    assert_equal(s.encode(), _with('"xcode":"16C5032a"'))
    var back = JobStartSpec.decode(_with('"xcode":"16C5032a"'))
    assert_equal(back.xcode.value(), "16C5032a")
    _accepted(back)


def test_a_start_without_xcode_leaves_the_key_out() raises:
    """A start without a build writes no `xcode` key and the old text reads
    with none."""
    assert_false("xcode" in _start().encode())
    assert_false(Bool(JobStartSpec.decode(_old()).xcode))


def _xcode(build: String) -> JobStartSpec:
    var s = _start()
    s.xcode = Optional[String](build.copy())
    return s^


def test_a_malformed_xcode_build_is_refused_naming_the_field() raises:
    """A build that is empty, holds a comma, starts with a dot or a dash,
    holds a space or is one byte over the cap is refused on `xcode`; builds of
    one byte, of exactly the cap, and with dots, dashes and underscores inside
    are accepted."""
    _refused(_xcode(""), "xcode", Rule.Empty, INVALID_JOB)
    _refused(_xcode("16C5032a,16E140"), "xcode", Rule.BadChars, INVALID_JOB)
    _refused(_xcode(".16C"), "xcode", Rule.BadChars, INVALID_JOB)
    _refused(_xcode("-16C"), "xcode", Rule.BadChars, INVALID_JOB)
    _refused(_xcode("16C 5032a"), "xcode", Rule.BadChars, INVALID_JOB)
    _refused(_xcode(String("a") * (MAX_XCODE_BUILD_LEN + 1)), "xcode", Rule.TooLong, INVALID_JOB)
    _accepted(_xcode("1"))
    _accepted(_xcode("16C5032a"))
    _accepted(_xcode("1.2_3-4"))
    _accepted(_xcode(String("a") * MAX_XCODE_BUILD_LEN))


def test_is_xcode_build_agrees_with_the_start_check() raises:
    """`is_xcode_build` answers as the start's check does on the same builds,
    so a server that checks a submitted build with it never builds a start the
    agent refuses."""
    var builds = List[String]()
    for build in ["", "16C5032a", "16C5032a,16E140", ".16C", "-16C", "16C 5032a", "1", "1.2_3-4"]:
        builds.append(String(build))
    builds.append(String("a") * (MAX_XCODE_BUILD_LEN + 1))
    builds.append(String("a") * MAX_XCODE_BUILD_LEN)
    for build in builds:
        var accepted = not Bool(_fault(_xcode(build)))
        assert_true(is_xcode_build(build) == accepted)


# ---- classes ---------------------------------------------------------------


def test_a_start_with_classes_encodes_their_names_and_reads_back() raises:
    """A start of the class `target` from a trusted client ends in
    `"egress_class":"target","principal":"trusted"}`, one from an untrusted
    client writes only `"principal":"untrusted"`, each reads back to the same
    text and validates."""
    var trusted = _start()
    trusted.egress_class = EgressClass.Target
    trusted.principal = PrincipalClass.Trusted
    var text = trusted.encode()
    assert_true(text.endswith('"egress_class":"target","principal":"trusted"}'))
    var untrusted = _start()
    untrusted.principal = PrincipalClass.Untrusted
    var other = untrusted.encode()
    assert_true(other.endswith(',"principal":"untrusted"}'))
    assert_false("egress_class" in other)
    for each in [text, other]:
        var back = JobStartSpec.decode(each)
        assert_equal(back.encode(), each)
        _accepted(back)


def test_a_start_without_classes_leaves_both_keys_out() raises:
    """A start naming neither class writes neither key, and the old text
    reads with both absent."""
    var text = _start().encode()
    assert_false("egress_class" in text or "principal" in text)
    var old = JobStartSpec.decode(_old())
    assert_false(Bool(old.egress_class) or Bool(old.principal))


def test_a_class_this_version_does_not_know_fails_to_decode() raises:
    """A class either field does not know, an empty text and a value of
    another type fail to decode, so the agent never runs a job with a list or
    a class it did not name."""
    assert_true(_decode_failed(_with('"egress_class":"open"')))
    assert_true(_decode_failed(_with('"egress_class":""')))
    assert_true(_decode_failed(_with('"principal":"admin"')))
    assert_true(_decode_failed(_with('"principal":""')))
    assert_true(_decode_failed(_with('"principal":1')))


# ---- start fence -----------------------------------------------------------


def test_old_encodings_are_unchanged() raises:
    """A start with its required members only writes exactly the keys it had:
    the fence is the job id with the allocation id, so no fence key is
    added."""
    var s = JobStartSpec("job-1", "alloc-1", BookedResources(1000, 1073741824), 60000, image=String("ubuntu:24.04@") + DIGEST)
    assert_equal(
        s.encode(),
        '{"job_id":"job-1","allocation_id":"alloc-1","image":"ubuntu:24.04@' + DIGEST
        + '","booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":60000}',
    )


# ---- log_sink --------------------------------------------------------------


def test_a_job_start_without_log_sink_encodes_as_before() raises:
    """A start with no sink writes the exact old text with no `log_sink`
    key."""
    var text = _start_of("build-42").encode()
    assert_equal(
        text,
        '{"job_id":"build-42","allocation_id":"alloc-1","image":"ubuntu:24.04@' + DIGEST
        + '","command":["make"],"booked":{"cpu_millis":4000,"memory_bytes":8589934592},"wall_ms":60000}',
    )
    assert_false("log_sink" in text)
    assert_false(Bool(_start_of("build-42").log_sink_checked()))


def test_a_job_start_with_log_sink_round_trips() raises:
    """A start with a sink writes it after the wall limit, reads it back
    equal, passes the sink check, and reads `path_style` absent as false."""
    var s = _sunk()
    var text = s.encode()
    assert_true(
        '"log_sink":{"endpoint":"https://store.example","region":"us-east-1","bucket":"logs","prefix":"js/build-42/","path_style":true}'
        in text
    )
    var back = JobStartSpec.decode(text)
    assert_equal(back.encode(), text)
    var checked = s.log_sink_checked()
    assert_equal(checked.value().bucket, "logs")
    assert_true(not Bool(_sink_fault(s)))
    var short = JobStartSpec.decode(
        _with('"log_sink":{"endpoint":"https://store.example","region":"r","bucket":"b","prefix":"build-42/"}')
    )
    assert_false(short.log_sink.value().path_style)


def test_a_log_sink_for_another_jobs_prefix_fails_the_sink_check() raises:
    """A sink whose prefix is another job's, or one that merely ends in the
    same letters, fails the sink check with `invalid-log-sink` naming
    `log_sink.prefix`, and a prefix of the job id alone passes."""
    for other in ["js/build-43/", "js/xbuild-42/", "js/build-42/build-43/"]:
        var s = _sunk()
        s.log_sink.value().prefix = String(other)
        var f = _sink_fault(s)
        assert_true(Bool(f))
        assert_equal(String(f.value().field), "log_sink.prefix")
        assert_true(f.value().rule == Rule.Inconsistent)
        assert_equal(String(f.value().code), String(INVALID_LOG_SINK))
    var bare = _sunk()
    bare.log_sink.value().prefix = "build-42/"
    assert_true(not Bool(_sink_fault(bare)))


def test_a_bad_log_sink_does_not_fail_the_start() raises:
    """A start whose sink fails its check, in each part, still passes
    `validate` and `require_pinned`."""
    var parts = List[LogSink]()
    parts.append(LogSink("file:///var/log", "us-east-1", "logs", "js/build-42/", True))
    parts.append(LogSink("https://store.example", "", "logs", "js/build-42/", True))
    parts.append(LogSink("https://store.example", "us-east-1", "a b", "js/build-42/", True))
    parts.append(LogSink("https://store.example", "us-east-1", "logs", "js/other/", True))
    for sink in parts:
        var s = _start_of("build-42")
        s.log_sink = sink.copy()
        assert_true(Bool(_sink_fault(s)))
        _accepted(s)
        s.require_pinned()


def test_a_malformed_log_field_reads_as_absent() raises:
    """A `log_sink` that is a string, an object missing members or `null`, and
    a `sizing` that is a number or an object missing members, read as absent
    and leave the rest of the start decoded and valid."""
    for sink in ['"nope"', '{"endpoint":"https://store.example"}', "null", "[]", "5"]:
        var s = JobStartSpec.decode(_with('"log_sink":' + String(sink)))
        assert_false(Bool(s.log_sink))
        _accepted(s)
    for sizing in ['5', '{"class":"c"}', "null", '"x"']:
        var s = JobStartSpec.decode(_with('"sizing":' + String(sizing)))
        assert_false(Bool(s.sizing))
        _accepted(s)
    var ok = JobStartSpec.decode(_with('"sizing":{"cpu":"named","memory":"over-cap"}'))
    assert_true(Bool(ok.sizing))
    assert_equal(ok.encode(), _with('"sizing":{"cpu":"named","memory":"over-cap"}'))


def main() raises:
    test_isolation_is_additive_on_the_wire()
    test_only_contained_is_left_out_of_a_start()
    test_a_fuse_start_encodes_the_key_and_reads_back()
    test_a_start_without_fuse_leaves_the_key_out()
    test_fuse_is_not_allowed_with_host_isolation()
    test_a_device_only_start_encodes_the_key_and_reads_back()
    test_a_start_without_fuse_device_is_the_old_start()
    test_fuse_device_is_not_allowed_on_the_host_or_with_fuse()
    test_a_start_without_kind_is_an_action_and_encodes_as_before()
    test_a_vm_start_says_kind_vm_and_reads_back()
    test_an_unknown_kind_fails_to_decode()
    test_a_start_without_vm_outputs_reads_with_none_and_is_written_without_the_key()
    test_a_start_with_vm_outputs_is_written_with_the_key_and_reads_back()
    test_a_vm_start_declares_outputs_up_to_the_cap()
    test_an_action_start_that_names_an_output_is_refused()
    test_a_vm_output_that_is_not_a_plain_absolute_path_is_refused()
    test_a_vm_output_named_twice_is_refused()
    test_an_xcode_start_encodes_the_build_and_reads_back()
    test_a_start_without_xcode_leaves_the_key_out()
    test_a_malformed_xcode_build_is_refused_naming_the_field()
    test_is_xcode_build_agrees_with_the_start_check()
    test_a_start_with_classes_encodes_their_names_and_reads_back()
    test_a_start_without_classes_leaves_both_keys_out()
    test_a_class_this_version_does_not_know_fails_to_decode()
    test_old_encodings_are_unchanged()
    test_a_job_start_without_log_sink_encodes_as_before()
    test_a_job_start_with_log_sink_round_trips()
    test_a_log_sink_for_another_jobs_prefix_fails_the_sink_check()
    test_a_bad_log_sink_does_not_fail_the_start()
    test_a_malformed_log_field_reads_as_absent()
    print("test_start_modes: PASS")
