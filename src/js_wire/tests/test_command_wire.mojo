# =============================================================================
# test_command_wire.mojo: the wire forms of `JobSpec` and `Command`: the exact
# text of a spec, the shared fixtures, what a command reads as, what a decode
# refuses, and what the previous release wrote.
#
# The port of the wire parts of crates/js-agent-wire/tests/golden.rs
# (job_spec_wire_form, job_spec_with_bundle_wire_form, one_job_start_wire_form
# and the job_spec fixtures), network.rs, decode.rs, round_trip.rs,
# stop_reason.rs, start_classes.rs and native_job.rs that read a `Command`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Arch, JobNetwork, Os, PortMap, TextMap
from js_wire.codec import DecodeError, parse_document
from js_wire.command import Command, JobSpec
from js_wire.error import Rule, ValidationError
from js_wire.files import RunFile
from js_wire.native import InputRef, NetworkLevel, OutputKind, OutputSpec, Placement
from js_wire.refusal import IMAGE_DIGEST_REQUIRED, INVALID_JOB, INVALID_REPLY
from js_wire.run import NativeSpec, RunSpec
from js_wire.vocab import Isolation, Limits, Mount, StopReason

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _map1(key: String, value: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(key.copy(), value.copy())
    return m^


def _job() -> JobSpec:
    var args = List[String]()
    args.append("make")
    args.append("all")
    var gpus = List[UInt32]()
    gpus.append(0)
    var mounts = List[Mount]()
    mounts.append(Mount("cache", "inputs/a", True))
    return JobSpec(
        "run-1",
        "1-1",
        Limits(2000, UInt64(1) << 30, None, Optional[UInt64](512), 60000),
        image=String("ubuntu:24.04@sha256:") + HEX,
        args=args^,
        gpu_indices=gpus^,
        mounts=mounts^,
        isolation=Isolation.Host,
        labels=_map1("team", "infra"),
        heartbeat_seq=7,
    )


def _job_text() -> String:
    return (
        String('{"run_id":"run-1","lease_id":"1-1","image":"ubuntu:24.04@sha256:')
        + HEX
        + '","args":["make","all"],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"pids":512,"wall_ms":60000},'
        '"gpu_indices":[0],"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],"isolation":"host",'
        '"labels":{"team":"infra"},"heartbeat_seq":7}'
    )


def _start_text() -> String:
    return (
        String('{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","image":"ubuntu:24.04@sha256:')
        + HEX
        + '","command":["make","all"],"booked":{"cpu_millis":2000,"memory_bytes":1073741824,"gpu_indices":[0]},"wall_ms":60000}'
    )


def _start_command_text() -> String:
    var start = _start_text()
    return String('{"type":"job_start",') + String(start[byte=1 : start.byte_length()])


def _decode_failed(text: String) -> Bool:
    try:
        _ = JobSpec.decode(text)
    except:
        return True
    return False


def _command_failed(text: String) -> Bool:
    try:
        _ = Command.decode(text)
    except:
        return True
    return False


def _lenient(text: String) raises -> Command:
    return Command.lenient(parse_document(text))


def _fault(spec: JobSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _message(text: String) -> String:
    try:
        _ = JobSpec.decode(text)
    except e:
        return String(e)
    return String()


# ---- golden.rs --------------------------------------------------------------


def test_job_spec_wire_form() raises:
    """A container job spec encodes to its exact text, members in order, no
    `native`, `run`, `os`, `arch`, `files`, `bundle`, `network` or `ports`
    when unset, and the text reads back to the same spec."""
    var spec = _job()
    assert_equal(spec.encode(), _job_text())
    assert_equal(JobSpec.decode(_job_text()).encode(), _job_text())
    assert_equal(Isolation.Contained.name(), "contained")


def test_job_spec_with_bundle_wire_form() raises:
    """A spec that pins a bundle writes `bundle` as a plain string after
    `heartbeat_seq` beside an empty `image`, and reads back."""
    var spec = _job()
    spec.image = String()
    spec.bundle = Optional[String]("toolchain:1@sha256:" + String(HEX))
    var expected = (
        String('{"run_id":"run-1","lease_id":"1-1","image":"","args":["make","all"],"limits":{"cpu_millis":2000,')
        + '"memory_bytes":1073741824,"pids":512,"wall_ms":60000},"gpu_indices":[0],'
        '"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],"isolation":"host","labels":{"team":"infra"},'
        '"heartbeat_seq":7,"bundle":"toolchain:1@sha256:'
        + HEX
        + '"}'
    )
    assert_equal(spec.encode(), expected)
    assert_equal(JobSpec.decode(expected).encode(), expected)


def test_one_job_start_wire_form() raises:
    """A start in the one job definition (an image with a `run`, `os` and
    `arch`) writes `run` right after `image`, `os` and `arch` after it, as
    `macos` and `arm64`, reads back, and validates."""
    var spec = _job()
    spec.args = List[String]()
    var args: List[String] = ["--version"]
    var inputs = List[InputRef]()
    inputs.append(InputRef.stage("sha256:" + String(HEX), "in", Placement.ReadOnly))
    var outputs = List[OutputSpec]()
    outputs.append(OutputSpec("out", OutputKind.Dir))
    spec.run = Optional[RunSpec](
        RunSpec("@bundle/tool", args^, _map1("LANG", "C"), "work", inputs^, outputs^, NetworkLevel.Loopback)
    )
    spec.os = Optional[Os](Os.Macos)
    spec.arch = Optional[Arch](Arch.Arm64)
    var expected = (
        String('{"run_id":"run-1","lease_id":"1-1","image":"ubuntu:24.04@sha256:')
        + HEX
        + '","run":{"program":"@bundle/tool","args":["--version"],"env":{"LANG":"C"},"cwd":"work","inputs":[{"type":"stage","stage_id":"sha256:'
        + HEX
        + '","dest":"in","placement":"read_only"}],"outputs":[{"path":"out","kind":"dir"}],"network":"loopback"},'
        '"os":"macos","arch":"arm64","args":[],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"pids":512,"wall_ms":60000},'
        '"gpu_indices":[0],"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],"isolation":"host",'
        '"labels":{"team":"infra"},"heartbeat_seq":7}'
    )
    assert_equal(spec.encode(), expected)
    var back = JobSpec.decode(expected)
    assert_equal(back.encode(), expected)
    back.validate()


def _fixture_job_spec() -> String:
    return String('{"run_id":"run-1","lease_id":"1-1","image":"registry.example.com/base/build:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","os":"linux","arch":"arm64","args":["make","all"],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"disk_bytes":10737418240,"pids":512,"wall_ms":60000},"gpu_indices":[0],"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],"files":[{"name":"config.json","contents":"{}"}],"isolation":"host","labels":{"team":"infra"},"heartbeat_seq":7,"network":"open","ports":[{"host":8080,"container":80}]}')


def _fixture_job_spec_native() -> String:
    return String('{"run_id":"run-3","lease_id":"1-3","image":"","native":{"program":"@bundle/build","args":["--fast"],"env":{"CI":"true"},"cwd":"src","inputs":[],"outputs":[{"path":"out","kind":"dir"}],"network":"loopback","local_mounts":true,"ports":[{"host":9000,"container":9000}]},"args":[],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"disk_bytes":10737418240,"pids":512,"wall_ms":60000},"gpu_indices":[],"mounts":[],"isolation":"contained","labels":{},"heartbeat_seq":1,"bundle":"tools@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}')


def _fixture_job_spec_run() -> String:
    return String('{"run_id":"run-2","lease_id":"1-2","image":"registry.example.com/base/build:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","run":{"program":"/usr/bin/make","args":["all"],"env":{"CI":"true"},"cwd":"","inputs":[],"outputs":[{"path":"out/result.txt","kind":"file"}],"network":"off"},"args":[],"limits":{"cpu_millis":1000,"memory_bytes":1073741824,"wall_ms":1000},"gpu_indices":[],"mounts":[],"isolation":"contained","labels":{},"heartbeat_seq":0}')


def _fixture_round(text: String) raises:
    var spec = JobSpec.decode(text)
    spec.validate()
    spec.require_pinned()
    assert_equal(spec.encode(), text)


def test_the_shared_job_spec_fixtures_decode_check_and_encode_to_their_own_text() raises:
    """The three job spec fixtures of `tests/fixtures/wire/server` (an image
    run with every optional member, a run body, a native body with a bundle)
    decode, pass `validate` and `require_pinned`, and encode to their own text
    again, so the Mojo and Rust codecs agree on one wire."""
    _fixture_round(_fixture_job_spec())
    _fixture_round(_fixture_job_spec_native())
    _fixture_round(_fixture_job_spec_run())
    var full = JobSpec.decode(_fixture_job_spec())
    assert_true(full.os.value() == Os.Linux)
    assert_true(full.arch.value() == Arch.Arm64)
    assert_true(full.network == JobNetwork.Open)
    assert_equal(len(full.files), 1)
    assert_equal(len(full.ports), 1)
    assert_equal(Int(full.limits.disk_bytes.value()), 10737418240)
    var native = JobSpec.decode(_fixture_job_spec_native())
    assert_equal(native.native.value().program, "@bundle/build")
    assert_true(native.native.value().local_mounts)
    assert_equal(native.bundle.value(), "tools@sha256:" + String(HEX))
    var run = JobSpec.decode(_fixture_job_spec_run())
    assert_equal(run.run.value().program, "/usr/bin/make")


# ---- the command ------------------------------------------------------------


def test_a_job_start_command_reads_and_writes_its_tagged_form() raises:
    """A job start is the object of the start with `"type":"job_start"` first;
    it reads back to the same text, carries its job, validates (the image is
    pinned) and is neither a stop nor unknown."""
    var text = _start_command_text()
    assert_true(text.startswith('{"type":"job_start","job_id":"job-1"'))
    var command = Command.decode(text)
    assert_true(command.is_job_start() and not command.is_job_stop() and not command.is_unknown())
    assert_equal(command.start.value().job_id, "job-1")
    assert_equal(command.encode(), text)
    command.validate()
    var made = Command.job_start(command.start.value().copy())
    assert_equal(made.encode(), text)


def test_a_job_stop_command_reads_and_writes_its_tagged_form() raises:
    """A job stop is `{"type":"job_stop","job_id":..}` with a `reason` only
    when it has one; each reason has its wire name and reads back; a reason
    this version does not know is `Unknown` and the stop still reads."""
    var plain = Command.job_stop("j1")
    assert_equal(plain.encode(), '{"type":"job_stop","job_id":"j1"}')
    var back = Command.decode(plain.encode())
    assert_true(back.is_job_stop())
    assert_equal(back.job_id, "j1")
    assert_true(not Bool(back.reason))
    var reasons: List[StopReason] = [
        StopReason.Cancelled,
        StopReason.Ended,
        StopReason.Replaced,
        StopReason.OrphanExpired,
        StopReason.Operator,
    ]
    for reason in reasons:
        var text = '{"type":"job_stop","job_id":"j1","reason":"' + String(reason.name()) + '"}'
        assert_equal(Command.job_stop("j1", Optional[StopReason](reason)).encode(), text)
        var read = Command.decode(text)
        assert_true(read.reason.value() == reason)
        assert_equal(read.encode(), text)
    var future = Command.decode('{"type":"job_stop","job_id":"j1","reason":"exploded"}')
    assert_true(future.is_job_stop())
    assert_true(future.reason.value() == StopReason.Unknown)
    var null_reason = Command.decode('{"type":"job_stop","job_id":"j1","reason":null}')
    assert_true(not Bool(null_reason.reason))


def test_an_unknown_command_type_reads_as_unknown() raises:
    """A type tag this version does not know reads as `Unknown` whatever else
    the object holds (an older server's `start`, `stop` and `cancel`
    included), writes as `{"type":"unknown"}`, reads back as unknown, and
    passes validation."""
    var texts: List[String] = [
        '{"type":"launch","run_id":"r"}',
        '{"type":"start","run_id":"run-1","lease_id":"1-1","limits":7}',
        '{"type":"stop","run_id":"r1"}',
        '{"type":"cancel","run_id":"r2"}',
        '{"type":"unknown"}',
        '{"type":""}',
    ]
    for text in texts:
        var command = Command.decode(text)
        assert_true(command.is_unknown())
    var unknown = Command.unknown()
    assert_equal(unknown.encode(), '{"type":"unknown"}')
    assert_true(Command.decode(unknown.encode()).is_unknown())
    unknown.validate()


def test_a_command_that_cannot_be_read_is_refused() raises:
    """A command with no `type`, a `type` that is not text, a body that is not
    an object, a known tag whose body is missing a required member or holds a
    member of the wrong type, and text that is not JSON are refused."""
    var texts: List[String] = [
        '{"job_stop":"r"}',
        '{"type":7}',
        '{"type":null}',
        '[1]',
        '"job_stop"',
        '{"type":"job_stop"}',
        '{"type":"job_stop","job_id":5}',
        '{"type":"job_stop","job_id":"j","reason":5}',
        '{"type":"job_start"}',
        '{"type":"job_start","job_id":"j"}',
        '{"type":"job_stop","type":"job_stop","job_id":"j"}',
        '{"type":"job_stop","job_id":"j"',
    ]
    for text in texts:
        assert_true(_command_failed(text))
    var message = String()
    try:
        _ = Command.decode('{"job_stop":"r"}')
    except e:
        message = String(e)
    assert_equal(message, "missing field `type`")


def test_a_start_that_cannot_be_read_reads_as_an_unknown_command_in_a_reply() raises:
    """Read leniently, as a reply reads its commands, a start with an `os`,
    `arch`, `network`, `isolation`, `egress_class` or `principal` this version
    does not know, or a `run` it cannot read, is `Unknown`, while a good start
    and a stop stay what they are."""
    var good = _start_command_text()
    assert_true(_lenient(good).is_job_start())
    assert_true(_lenient('{"type":"job_stop","job_id":"r"}').is_job_stop())
    var edits: List[String] = [
        ',"os":"windows"}',
        ',"arch":"amd64"}',
        ',"network":"wide"}',
        ',"isolation":"vm"}',
        ',"egress_class":"open"}',
        ',"principal":"admin"}',
        ',"run":{"args":[]}}',
        ',"run":{"program":"/bin/true","network":"wide"}}',
        ',"run":"make"}',
    ]
    for edit in edits:
        var text = String(good[byte=0 : good.byte_length() - 1]) + edit
        assert_true(_command_failed(text))
        assert_true(_lenient(text).is_unknown())
    assert_true(Command.lenient(parse_document("[]")).is_unknown())


def test_a_command_is_validated() raises:
    """A job start is held to the job start rules and the pin, a stop to its
    id, an unknown command passes."""
    var unpinned = Command.decode(_start_command_text().replace("ubuntu:24.04@sha256:" + String(HEX), "ubuntu:24.04"))
    var failed = False
    try:
        unpinned.validate()
    except e:
        failed = True
        assert_equal(String(e.field), "image")
        assert_true(e.rule == Rule.NotPinned)
        assert_equal(String(e.code), String(IMAGE_DIGEST_REQUIRED))
    assert_true(failed)
    var bad = Command.decode(_start_command_text().replace('"job_id":"job-1"', '"job_id":"--x"'))
    failed = False
    try:
        bad.validate()
    except e:
        failed = True
        assert_equal(String(e.field), "job_id")
    assert_true(failed)
    var stop = Command.job_stop("../x")
    failed = False
    try:
        stop.validate()
    except e:
        failed = True
        assert_equal(String(e.code), String(INVALID_REPLY))
    assert_true(failed)


# ---- network.rs, decode.rs: reading a spec ----------------------------------


def _previous_start() -> String:
    return String(
        '{"type":"start","run_id":"run-1","lease_id":"1-1","image":"ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",'
        '"args":["make","all"],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"pids":512,"wall_ms":60000},'
        '"gpu_indices":[0],"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],'
        '"isolation":"host","labels":{"team":"infra"},"heartbeat_seq":7,"valid_for_ms":10000}'
    )


def test_previous_wire_start_without_network_still_parses() raises:
    """A start saved from the release before `network` and `ports` reads as an
    unknown command, and as a job spec decodes with network `none` and no
    ports and encodes back to the spec's text without its tag and its
    `valid_for_ms`; a spec with `none` and no port writes neither key, and one
    with `open` and a port writes both."""
    var previous = _previous_start()
    assert_true(Command.decode(previous).is_unknown())
    var spec = JobSpec.decode(previous)
    assert_true(spec.network == JobNetwork.None_)
    assert_equal(len(spec.ports), 0)
    assert_equal(spec.encode(), _job_text())
    var none = _job().encode()
    assert_false('"network"' in none)
    assert_false('"ports"' in none)
    var opened = _job()
    opened.network = JobNetwork.Open
    opened.ports.append(PortMap(8080, 80))
    var text = opened.encode()
    assert_true(text.endswith('"network":"open","ports":[{"host":8080,"container":80}]}'))
    assert_equal(JobSpec.decode(text).encode(), text)


def test_an_unknown_network_level_fails_to_decode() raises:
    """A level this version does not know is a decode error and not a level,
    for the spec and for the command; the three known levels decode."""
    var text = _job().encode()
    var wide = text.replace('"heartbeat_seq":7', '"heartbeat_seq":7,"network":"wide"')
    assert_true(_decode_failed(wide))
    assert_true("unknown variant" in _message(wide))
    var levels: List[String] = ["none", "allow-list", "open"]
    for level in levels:
        var spec = JobSpec.decode(text.replace('"heartbeat_seq":7', '"heartbeat_seq":7,"network":"' + level + '"'))
        assert_equal(String(spec.network.name()), level)
    assert_true(_decode_failed(text.replace('"heartbeat_seq":7', '"heartbeat_seq":7,"network":null')))
    assert_true(_decode_failed(text.replace('"heartbeat_seq":7', '"heartbeat_seq":7,"network":5')))
    assert_true(_command_failed(_start_command_text().replace('"wall_ms":60000', '"wall_ms":60000,"network":"wide"')))


def test_a_spec_decodes_with_only_its_required_members() raises:
    """A spec with only `run_id`, `lease_id` and `limits` decodes with every
    other member at its default; a `null` for an optional member reads as none,
    and a `null` for a defaulted one is refused."""
    var minimal = JobSpec.decode(
        '{"run_id":"r","lease_id":"1-1","limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1}}'
    )
    assert_equal(minimal.image, "")
    assert_true(not Bool(minimal.run) and not Bool(minimal.os) and not Bool(minimal.arch))
    assert_true(not Bool(minimal.native) and not Bool(minimal.bundle))
    assert_equal(len(minimal.args), 0)
    assert_equal(len(minimal.gpu_indices), 0)
    assert_equal(len(minimal.mounts), 0)
    assert_equal(len(minimal.files), 0)
    assert_true(minimal.isolation == Isolation.Contained)
    assert_true(minimal.labels.is_empty())
    assert_equal(Int(minimal.heartbeat_seq), 0)
    assert_true(minimal.network == JobNetwork.None_)
    assert_equal(len(minimal.ports), 0)
    var nulls = JobSpec.decode(
        '{"run_id":"r","lease_id":"1-1","limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1},'
        '"run":null,"os":null,"arch":null,"native":null,"bundle":null}'
    )
    assert_true(not Bool(nulls.run) and not Bool(nulls.os) and not Bool(nulls.bundle))
    var head = String('{"run_id":"r","lease_id":"1-1","limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1}')
    var refused: List[String] = [
        ',"image":null}',
        ',"args":null}',
        ',"gpu_indices":null}',
        ',"mounts":null}',
        ',"files":null}',
        ',"isolation":null}',
        ',"labels":null}',
        ',"heartbeat_seq":null}',
        ',"ports":null}',
        ',"image":5}',
        ',"args":"make"}',
        ',"gpu_indices":[-1]}',
        ',"mounts":[5]}',
        ',"files":[{"name":"a"}]}',
        ',"labels":{"a":1}}',
        ',"heartbeat_seq":"7"}',
        ',"ports":[{"host":1}]}',
        ',"os":5}',
        ',"arch":"x"}',
        ',"native":5}',
        ',"bundle":5}',
        ',"image":"a","image":"b"}',
    ]
    for tail in refused:
        assert_true(_decode_failed(head + tail))
    assert_true(_decode_failed('{"lease_id":"1-1","limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1}}'))
    assert_true(_decode_failed('{"run_id":"r","limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1}}'))
    assert_true(_decode_failed('{"run_id":"r","lease_id":"1-1"}'))
    assert_true(_decode_failed('{"run_id":"r","lease_id":"1-1","limits":{"cpu_millis":1}}'))
    assert_true(_decode_failed('[]'))
    assert_true(_decode_failed('{"run_id":'))


def test_an_unknown_isolation_is_a_decode_error_not_contained() raises:
    """An isolation this version does not know fails to decode (the same text
    with a known value decodes under the `job_start` tag as a host job);
    in a reply the start reads as unknown."""
    var start = _start_command_text()
    var host = Command.decode(start.replace('"wall_ms":60000', '"wall_ms":60000,"isolation":"host"'))
    assert_true(host.start.value().isolation == Isolation.Host)
    var vm = start.replace('"wall_ms":60000', '"wall_ms":60000,"isolation":"vm"')
    assert_true(_command_failed(vm))
    assert_true(_lenient(vm).is_unknown())
    assert_true("unknown variant `vm`" in _message(_job().encode().replace('"isolation":"host"', '"isolation":"vm"')))


def test_a_spec_with_every_member_round_trips() raises:
    """A spec that sets every member (run, os, arch, files, bundle-free
    container form with network and ports) encodes and decodes to the same
    text twice over."""
    var spec = _job()
    spec.args = List[String]()
    spec.run = Optional[RunSpec](RunSpec("/usr/bin/make"))
    spec.os = Optional[Os](Os.Linux)
    spec.arch = Optional[Arch](Arch.X86_64)
    spec.files.append(RunFile("a", "x"))
    spec.network = JobNetwork.AllowList
    spec.ports.append(PortMap(80, 8080))
    spec.limits.disk_bytes = Optional[UInt64](4096)
    var text = spec.encode()
    var once = JobSpec.decode(text)
    assert_equal(once.encode(), text)
    assert_equal(JobSpec.decode(once.encode()).encode(), text)
    once.validate()
    once.require_pinned()


def main() raises:
    test_job_spec_wire_form()
    test_job_spec_with_bundle_wire_form()
    test_one_job_start_wire_form()
    test_the_shared_job_spec_fixtures_decode_check_and_encode_to_their_own_text()
    test_a_job_start_command_reads_and_writes_its_tagged_form()
    test_a_job_stop_command_reads_and_writes_its_tagged_form()
    test_an_unknown_command_type_reads_as_unknown()
    test_a_command_that_cannot_be_read_is_refused()
    test_a_start_that_cannot_be_read_reads_as_an_unknown_command_in_a_reply()
    test_a_command_is_validated()
    test_previous_wire_start_without_network_still_parses()
    test_an_unknown_network_level_fails_to_decode()
    test_a_spec_decodes_with_only_its_required_members()
    test_an_unknown_isolation_is_a_decode_error_not_contained()
    test_a_spec_with_every_member_round_trips()
    print("test_command_wire: PASS")
