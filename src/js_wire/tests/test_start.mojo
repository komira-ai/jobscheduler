# =============================================================================
# test_start.mojo: the job start (`JobStartSpec`) and `BookedResources`: the
# wire form, the defaults, what a start refuses, and the capability names.
#
# The port of the parts of crates/js-agent-wire/tests/per_job.rs, open_files_start.rs,
# start_fence.rs and start_classes.rs that need a job start but no `Command`,
# `Heartbeat` or `Hello`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Arch, JobNetwork, Os, PortMap, TextMap
from js_wire.error import Rule, ValidationError
from js_wire.files import RunFile
from js_wire.limits import (
    MAX_ENV,
    MAX_GPUS,
    MAX_ID_LEN,
    MAX_OPEN_FILES,
    MAX_WALL_MS,
    MIN_OPEN_FILES,
)
from js_wire.native import NetworkLevel
from js_wire.refusal import (
    IMAGE_DIGEST_REQUIRED,
    INVALID_ENV,
    INVALID_FILE,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_PROGRAM,
    WALL_TIME_NOT_POSITIVE,
)
from js_wire.run import RunSpec
from js_wire.start import (
    HELD_BEAT_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    LOAD_ADMISSION_CAPABILITY,
    PER_JOB_CAPABILITY,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
    BookedResources,
    JobStartSpec,
)

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime OLD_HEAD = '{"job_id":"job-1","allocation_id":"alloc-1","image":"ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","command":["make"],"booked":{"cpu_millis":4000,"memory_bytes":8589934592},"wall_ms":60000'


def _old() -> String:
    return String(OLD_HEAD) + "}"


def _with(extra: String) -> String:
    return String(OLD_HEAD) + "," + extra + "}"


def _strs(a: String, b: String = String()) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    if b.byte_length() > 0:
        out.append(b.copy())
    return out^


def _start() -> JobStartSpec:
    var env = TextMap()
    _ = env.insert("LANG", "C")
    var files = List[RunFile]()
    files.append(RunFile("grant", "https://store.example/put?sig=x"))
    var gpus = List[UInt32]()
    gpus.append(0)
    return JobStartSpec(
        "job-1",
        "0123456789abcdef0123456789abcdef",
        BookedResources(2000, 1073741824, Optional[UInt64](4294967296), gpus^),
        60000,
        image=String("ubuntu:24.04@") + DIGEST,
        command=_strs("make", "all"),
        env=env^,
        files=files^,
    )


def _old_start() raises -> JobStartSpec:
    return JobStartSpec.decode(_old())


def _fault(spec: JobStartSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _pin_fault(spec: JobStartSpec) -> Optional[ValidationError]:
    try:
        spec.require_pinned()
    except e:
        return Optional[ValidationError](e)
    return None


def _decode_message(text: String) -> Optional[String]:
    try:
        _ = JobStartSpec.decode(text)
    except e:
        return Optional[String](String(e))
    return None


def _refused(spec: JobStartSpec, field: StaticString, rule: Rule, code: StaticString) raises:
    var f = _fault(spec)
    assert_true(Bool(f))
    var e = f.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(code))


def _accepted(spec: JobStartSpec) raises:
    assert_true(not Bool(_fault(spec)))


def test_the_capabilities_are_named() raises:
    """Each hello capability a job start is announced by has its own text: a
    renamed one would never be found by the server."""
    assert_equal(String(PER_JOB_CAPABILITY), "per-job")
    assert_equal(String(START_FENCE_CAPABILITY), "start-fence")
    assert_equal(String(HOST_JOBS_CAPABILITY), "host-jobs")
    assert_equal(String(HELD_BEAT_CAPABILITY), "held-beat")
    assert_equal(String(SILENCE_BOUND_CAPABILITY), "silence-bound")
    assert_equal(String(LOAD_ADMISSION_CAPABILITY), "load-admission")


def test_a_job_start_has_the_documented_wire_form() raises:
    """A start with env, files, disk and a GPU encodes to its documented
    text, member by member, reads back to the same text, and a bare one (no
    command, env, files, disk or GPU) leaves every one of them out."""
    var expected = (
        '{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","image":"ubuntu:24.04@'
        + DIGEST
        + '","command":["make","all"],"env":{"LANG":"C"},"files":[{"name":"grant","contents":"https://store.example/put?sig=x"}],'
        '"booked":{"cpu_millis":2000,"memory_bytes":1073741824,"disk_bytes":4294967296,"gpu_indices":[0]},"wall_ms":60000}'
    )
    var spec = _start()
    assert_equal(spec.encode(), expected)
    assert_equal(JobStartSpec.decode(expected).encode(), expected)
    spec.command.clear()
    spec.env = TextMap()
    spec.files.clear()
    spec.booked.disk_bytes = None
    spec.booked.gpu_indices.clear()
    assert_equal(
        spec.encode(),
        '{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","image":"ubuntu:24.04@'
        + DIGEST
        + '","booked":{"cpu_millis":2000,"memory_bytes":1073741824},"wall_ms":60000}',
    )


def test_a_start_with_every_member_reads_and_writes_the_same_text() raises:
    """A start that sets every member (os, arch, network, ports, sink, kind,
    isolation, both FUSE flags, layers, mounts, host ports, placement time,
    Xcode, sizing, classes and VM outputs) decodes and encodes to the same
    bytes, members in declaration order."""
    var text = (
        '{"job_id":"job-9","allocation_id":"alloc-9","image":"vm:1@'
        + DIGEST
        + '","command":["make"],"os":"linux","arch":"arm64","env":{"A":"1"},"files":[{"name":"f","contents":"c"}],'
        '"booked":{"cpu_millis":1000,"memory_bytes":2048,"disk_bytes":4096,"gpu_indices":[0,2],"open_files":1024},'
        '"wall_ms":5000,"network":"allow-list","ports":[{"host":8080,"container":80}],'
        '"log_sink":{"endpoint":"https://store.example","region":"us-east-1","bucket":"logs","prefix":"js/job-9/","path_style":true},'
        '"kind":"vm","isolation":"host","fuse":true,"fuse_device":true,'
        '"layers":[{"type":"host_path","path":"/l"}],'
        '"mounts":[{"source":{"type":"host_path","path":"/m"},"target":"/work","mode":"read_write"}],'
        '"host_ports":[{"host_port":9000}],"placed_at_ms":1700000000000,"xcode":"16C5032a",'
        '"sizing":{"class":"c","cpu":"class","memory":"cold"},"egress_class":"target","principal":"trusted",'
        '"vm_outputs":["/a"]}'
    )
    var spec = JobStartSpec.decode(text)
    assert_equal(spec.job_id, "job-9")
    assert_true(spec.os.value() == Os.Linux)
    assert_true(spec.arch.value() == Arch.Arm64)
    assert_true(spec.network == JobNetwork.AllowList)
    assert_true(spec.fuse and spec.fuse_device)
    assert_equal(Int(spec.placed_at_ms.value()), 1700000000000)
    assert_equal(spec.xcode.value(), "16C5032a")
    assert_equal(spec.log_sink.value().bucket, "logs")
    assert_equal(spec.sizing.value().class_.value(), "c")
    assert_equal(spec.encode(), text)


def test_a_start_of_the_previous_release_reads_with_defaults() raises:
    """A start that sets only the members of the release before every
    optional one decodes with each optional member at its default, validates,
    and encodes back to its own bytes."""
    var spec = _old_start()
    assert_true(not Bool(spec.run))
    assert_true(not Bool(spec.os) and not Bool(spec.arch))
    assert_true(spec.network.is_none())
    assert_equal(len(spec.ports), 0)
    assert_true(not Bool(spec.log_sink) and not Bool(spec.sizing))
    assert_true(spec.kind.is_action() and spec.isolation.is_contained())
    assert_false(spec.fuse or spec.fuse_device)
    assert_equal(len(spec.layers) + len(spec.mounts) + len(spec.host_ports), 0)
    assert_true(not Bool(spec.placed_at_ms) and not Bool(spec.xcode))
    assert_true(not Bool(spec.egress_class) and not Bool(spec.principal))
    assert_equal(len(spec.vm_outputs), 0)
    assert_true(not Bool(spec.booked.open_files))
    _accepted(spec)
    assert_equal(spec.encode(), _old())


def test_per_job_messages_ignore_what_they_do_not_know() raises:
    """A start and a booking that a newer peer extends with members this
    version does not know still decode, and the unknown members are not
    written back."""
    var text = String(
        '{"job_id":"job-1","allocation_id":"alloc-1","image":"ubuntu:24.04@' + DIGEST + '","command":["make"],'
        '"booked":{"cpu_millis":4000,"memory_bytes":8589934592,"accelerators":4},"wall_ms":60000,'
        '"sandbox":{"mode":"from-the-future"}}'
    )
    assert_equal(JobStartSpec.decode(text).encode(), _old())


def test_a_start_without_what_it_requires_is_refused() raises:
    """A start without a job id, an allocation id, a booking or a wall limit,
    and one that is not an object, fails to decode, naming the missing
    member."""
    var no_job = _decode_message('{"allocation_id":"a","booked":{"cpu_millis":1,"memory_bytes":1},"wall_ms":1}')
    assert_equal(no_job.value(), "missing field `job_id`")
    var no_alloc = _decode_message('{"job_id":"a","booked":{"cpu_millis":1,"memory_bytes":1},"wall_ms":1}')
    assert_equal(no_alloc.value(), "missing field `allocation_id`")
    var no_booked = _decode_message('{"job_id":"a","allocation_id":"b","wall_ms":1}')
    assert_equal(no_booked.value(), "missing field `booked`")
    var no_wall = _decode_message('{"job_id":"a","allocation_id":"b","booked":{"cpu_millis":1,"memory_bytes":1}}')
    assert_equal(no_wall.value(), "missing field `wall_ms`")
    var no_cpu = _decode_message('{"job_id":"a","allocation_id":"b","booked":{"memory_bytes":1},"wall_ms":1}')
    assert_equal(no_cpu.value(), "missing field `cpu_millis`")
    var no_memory = _decode_message('{"job_id":"a","allocation_id":"b","booked":{"cpu_millis":1},"wall_ms":1}')
    assert_equal(no_memory.value(), "missing field `memory_bytes`")
    assert_true(Bool(_decode_message("[]")))
    assert_true(Bool(_decode_message('{"job_id":"a","job_id":"b"}')))
    assert_true(Bool(_decode_message("not json")))
    assert_true(Bool(_decode_message('{"job_id":"a","allocation_id":"b","booked":[],"wall_ms":1}')))


def test_a_member_of_the_wrong_type_is_refused() raises:
    """A defaulted member given as `null` or as a value of another type
    fails to decode, as serde refuses it, while an optional member given as
    `null` reads as absent."""
    for extra in [
        '"command":null',
        '"command":"make"',
        '"env":null',
        '"files":null',
        '"files":[1]',
        '"ports":null',
        '"ports":[{"host":1}]',
        '"network":null',
        '"network":3',
        '"fuse":null',
        '"fuse":"yes"',
        '"fuse_device":1',
        '"layers":null',
        '"mounts":null',
        '"host_ports":null',
        '"vm_outputs":null',
        '"image":null',
        '"image":4',
        '"kind":null',
        '"isolation":null',
        '"placed_at_ms":-1',
        '"placed_at_ms":"1"',
        '"xcode":5',
        '"os":4',
        '"arch":4',
        '"run":5',
    ]:
        assert_true(Bool(_decode_message(_with(String(extra)))))
    for extra in [
        '"run":null',
        '"os":null',
        '"arch":null',
        '"log_sink":null',
        '"placed_at_ms":null',
        '"xcode":null',
        '"sizing":null',
        '"egress_class":null',
        '"principal":null',
    ]:
        assert_equal(JobStartSpec.decode(_with(String(extra))).encode(), _old())
    assert_true(Bool(_decode_message(_with('"wall_ms":2'))))


def test_a_job_start_with_no_image_is_refused() raises:
    """A start that names no image, whether the key is absent or empty, is
    refused `invalid-job` on `image`, and a malformed image is
    `invalid-image`."""
    var absent = JobStartSpec.decode(
        '{"job_id":"job-1","allocation_id":"alloc-1","booked":{"cpu_millis":1000,"memory_bytes":1024},"wall_ms":5}'
    )
    assert_equal(absent.image, "")
    _refused(absent, "image", Rule.Empty, INVALID_JOB)
    var empty = _start()
    empty.image = String()
    _refused(empty, "image", Rule.Empty, INVALID_JOB)
    var bad = _start()
    bad.image = "oci:ubuntu"
    var f = _fault(bad)
    assert_equal(String(f.value().field), "image")
    assert_equal(String(f.value().code), String(INVALID_IMAGE))


def test_a_job_start_with_zero_wall_ms_is_refused() raises:
    """A wall limit of zero is refused `wall-time-not-positive` on `wall_ms`,
    one above the cap is `invalid-job`, and the cap itself is accepted."""
    var zero = _start()
    zero.wall_ms = 0
    _refused(zero, "wall_ms", Rule.OutOfRange, WALL_TIME_NOT_POSITIVE)
    var over = _start()
    over.wall_ms = MAX_WALL_MS + 1
    _refused(over, "wall_ms", Rule.OutOfRange, INVALID_JOB)
    var cap = _start()
    cap.wall_ms = MAX_WALL_MS
    _accepted(cap)


def test_a_job_start_with_an_unpinned_image_is_refused() raises:
    """`validate` passes a tag-only image, `require_pinned` refuses it
    `image-digest-required` on `image`, and a pinned image passes both."""
    var spec = _start()
    spec.image = "ubuntu:24.04"
    _accepted(spec)
    var f = _pin_fault(spec)
    assert_true(Bool(f))
    assert_equal(String(f.value().field), "image")
    assert_true(f.value().rule == Rule.NotPinned)
    assert_equal(String(f.value().code), String(IMAGE_DIGEST_REQUIRED))
    assert_true(not Bool(_pin_fault(_start())))


def test_every_field_of_a_job_start_is_checked() raises:
    """Each rule of the ids, the command, the files and the booked resources:
    an empty and an overlong job id, a bad allocation id, a NUL in the
    command, in a file's contents, and each bound of the booking, with an
    absent disk accepted."""
    var s = _start()
    s.job_id = String()
    _refused(s, "job_id", Rule.Empty, INVALID_JOB)
    s = _start()
    s.job_id = String("a") * (MAX_ID_LEN + 1)
    _refused(s, "job_id", Rule.TooLong, INVALID_JOB)
    s = _start()
    s.allocation_id = "-a"
    _refused(s, "allocation_id", Rule.BadChars, INVALID_JOB)
    s = _start()
    s.command = _strs(String("a\0"))
    _refused(s, "command", Rule.BadChars, INVALID_JOB)
    s = _start()
    s.files[0].contents = String("a\0")
    _refused(s, "files", Rule.BadChars, INVALID_FILE)
    s = _start()
    s.booked.cpu_millis = 0
    _refused(s, "booked.cpu_millis", Rule.OutOfRange, INVALID_JOB)
    s = _start()
    s.booked.memory_bytes = 0
    _refused(s, "booked.memory_bytes", Rule.OutOfRange, INVALID_JOB)
    s = _start()
    s.booked.disk_bytes = Optional[UInt64](0)
    _refused(s, "booked.disk_bytes", Rule.OutOfRange, INVALID_JOB)
    s = _start()
    s.booked.gpu_indices = List[UInt32]()
    s.booked.gpu_indices.append(1)
    s.booked.gpu_indices.append(1)
    _refused(s, "booked.gpu_indices", Rule.Duplicate, INVALID_JOB)
    s = _start()
    s.booked.gpu_indices = List[UInt32]()
    s.booked.gpu_indices.append(UInt32(MAX_GPUS))
    _refused(s, "booked.gpu_indices", Rule.OutOfRange, INVALID_JOB)
    s = _start()
    s.booked.gpu_indices = List[UInt32]()
    for i in range(Int(MAX_GPUS) + 1):
        s.booked.gpu_indices.append(UInt32(i))
    _refused(s, "booked.gpu_indices", Rule.TooMany, INVALID_JOB)
    s = _start()
    s.booked.gpu_indices = List[UInt32]()
    for i in range(Int(MAX_GPUS)):
        s.booked.gpu_indices.append(UInt32(i))
    _accepted(s)
    s = _start()
    s.booked.disk_bytes = None
    _accepted(s)


def test_a_charge_outside_its_range_is_refused_naming_the_field() raises:
    """The open files a start books: zero, one below the fewest, one above
    the most and the largest number are refused on `booked.open_files`, and
    the fewest, a middle value and the most are accepted."""
    for bad in [UInt64(0), MIN_OPEN_FILES - 1, MAX_OPEN_FILES + 1, UInt64.MAX]:
        var s = _start()
        s.booked.open_files = Optional[UInt64](bad)
        _refused(s, "booked.open_files", Rule.OutOfRange, INVALID_JOB)
    for good in [MIN_OPEN_FILES, UInt64(16384), MAX_OPEN_FILES]:
        var s = _start()
        s.booked.open_files = Optional[UInt64](good)
        _accepted(s)
    assert_equal(Int(MIN_OPEN_FILES), 256)
    assert_equal(Int(MAX_OPEN_FILES), 1 << 30)


def test_a_charged_start_encodes_its_open_files_and_reads_back() raises:
    """A start charged 16384 open files writes `"open_files":16384` in its
    `booked` and reads back to the same text, and one without a charge has no
    such key at all."""
    var s = _start()
    s.booked.open_files = Optional[UInt64](16384)
    var text = s.encode()
    assert_true('"gpu_indices":[0],"open_files":16384}' in text)
    assert_equal(JobStartSpec.decode(text).encode(), text)
    assert_true(JobStartSpec.decode(text).booked.open_files.value() == 16384)
    assert_false("open_files" in _start().encode())
    assert_true(not Bool(_old_start().booked.open_files))


def _env_refused(key: String, value: String, rule: Rule) raises:
    var s = _start()
    _ = s.env.insert(key.copy(), value.copy())
    _refused(s, "env", rule, INVALID_ENV)


def test_a_job_start_with_a_reserved_or_malformed_env_name_is_refused() raises:
    """The environment is held to a native job's rules: a reserved name, a
    malformed name, a NUL in a value and one entry too many are refused
    `invalid-env` on `env`, and an empty environment passes."""
    _env_refused("JS_SECRET", "x", Rule.Reserved)
    _env_refused("LD_PRELOAD", "/x.so", Rule.Reserved)
    _env_refused("1A", "x", Rule.BadChars)
    _env_refused("A-B", "x", Rule.BadChars)
    _env_refused("", "x", Rule.Empty)
    _env_refused("A", "x\0y", Rule.BadChars)
    var many = _start()
    for n in range(MAX_ENV):
        _ = many.env.insert(String("V") + String(n), "x")
    _refused(many, "env", Rule.TooMany, INVALID_ENV)
    var none = _start()
    none.env = TextMap()
    _accepted(none)


def _run_body() -> RunSpec:
    return RunSpec("/usr/bin/make", _strs("all"))


def test_a_job_start_carries_the_run_os_and_arch_of_the_job() raises:
    """With an empty command a valid run passes and is written as `run` with
    `os` and `arch` beside it; a run beside a command is refused
    `invalid-job` naming `command`; a bad run body is refused on its own
    field; absent, none of the three is written."""
    var spec = _start()
    spec.command.clear()
    spec.run = _run_body()
    spec.os = Os.Linux
    spec.arch = Arch.Arm64
    _accepted(spec)
    var text = spec.encode()
    assert_true('"run":{"program":"/usr/bin/make","args":["all"]' in text)
    assert_true('"os":"linux","arch":"arm64"' in text)
    assert_false('"command"' in text)
    assert_equal(JobStartSpec.decode(text).encode(), text)
    var both = spec.copy()
    both.command = _strs("x")
    _refused(both, "command", Rule.Inconsistent, INVALID_JOB)
    var bad = spec.copy()
    bad.run.value().program = String()
    var f = _fault(bad)
    assert_equal(String(f.value().field), "run.program")
    assert_equal(String(f.value().code), String(INVALID_PROGRAM))
    var plain = _start().encode()
    assert_false('"run"' in plain or '"os"' in plain or '"arch"' in plain)


def test_an_unknown_os_and_an_unknown_arch_are_refused() raises:
    """An operating system or an architecture a start names that js_types
    does not know is a decode error carrying js_types' own text, an empty
    text and another case are refused too, and `aarch64` reads as
    `arm64`."""
    assert_equal(
        _decode_message(_with('"os":"freebsd"')).value(),
        'unknown operating system "freebsd"; known: linux, macos',
    )
    assert_equal(
        _decode_message(_with('"arch":"riscv"')).value(),
        'unknown architecture "riscv"',
    )
    assert_true(Bool(_decode_message(_with('"os":""'))))
    assert_true(Bool(_decode_message(_with('"os":"Linux"'))))
    assert_true(Bool(_decode_message(_with('"arch":"ARM64"'))))
    var arm = JobStartSpec.decode(_with('"os":"macos","arch":"aarch64"'))
    assert_true(arm.os.value() == Os.Macos)
    assert_true(arm.arch.value() == Arch.Arm64)
    assert_true('"os":"macos","arch":"arm64"' in arm.encode())
    var x86 = JobStartSpec.decode(_with('"arch":"x86_64"'))
    assert_true(x86.arch.value() == Arch.X86_64)


def test_a_job_start_carries_network_and_ports_additively() raises:
    """A start that asks for nothing writes neither `network` nor `ports`; one
    that asks for `open` with a port writes and reads both; a level this
    version does not know is a decode error; the ports are held to a run
    start's bounds naming the field."""
    var plain = _start().encode()
    assert_false('"network"' in plain or '"ports"' in plain)
    var back = JobStartSpec.decode(plain)
    assert_true(back.network.is_none())
    assert_equal(len(back.ports), 0)
    var open = _start()
    open.network = JobNetwork.Open
    open.ports.append(PortMap(8080, 80))
    _accepted(open)
    var text = open.encode()
    assert_true('"network":"open","ports":[{"host":8080,"container":80}]' in text)
    assert_equal(JobStartSpec.decode(text).encode(), text)
    assert_true(Bool(_decode_message(_with('"network":"wide"'))))
    var zero = _start()
    zero.ports.append(PortMap(0, 80))
    _refused(zero, "ports[0].host", Rule.OutOfRange, INVALID_JOB)
    var many = _start()
    for n in range(1, 18):
        many.ports.append(PortMap(UInt16(8000 + n), 80))
    var f = _fault(many)
    assert_equal(String(f.value().field), "ports")
    assert_true(f.value().rule == Rule.TooMany)


def test_a_start_that_decodes_a_native_network_level_in_its_run() raises:
    """A run body of a start reads its own network level (`off` here) and
    writes it back, apart from the start's `network`."""
    var spec = _start()
    spec.command.clear()
    spec.run = RunSpec("/usr/bin/make", _strs("all"), network=NetworkLevel.Off)
    var back = JobStartSpec.decode(spec.encode())
    assert_equal(back.run.value().program, "/usr/bin/make")
    assert_true(back.run.value().network == NetworkLevel.Off)


def main() raises:
    test_the_capabilities_are_named()
    test_a_job_start_has_the_documented_wire_form()
    test_a_start_with_every_member_reads_and_writes_the_same_text()
    test_a_start_of_the_previous_release_reads_with_defaults()
    test_per_job_messages_ignore_what_they_do_not_know()
    test_a_start_without_what_it_requires_is_refused()
    test_a_member_of_the_wrong_type_is_refused()
    test_a_job_start_with_no_image_is_refused()
    test_a_job_start_with_zero_wall_ms_is_refused()
    test_a_job_start_with_an_unpinned_image_is_refused()
    test_every_field_of_a_job_start_is_checked()
    test_a_charge_outside_its_range_is_refused_naming_the_field()
    test_a_charged_start_encodes_its_open_files_and_reads_back()
    test_a_job_start_with_a_reserved_or_malformed_env_name_is_refused()
    test_a_job_start_carries_the_run_os_and_arch_of_the_job()
    test_an_unknown_os_and_an_unknown_arch_are_refused()
    test_a_job_start_carries_network_and_ports_additively()
    test_a_start_that_decodes_a_native_network_level_in_its_run()
    print("test_start: PASS")
