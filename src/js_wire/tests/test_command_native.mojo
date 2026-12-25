# =============================================================================
# test_command_native.mojo: a `JobSpec` with a `native` body, a `bundle`, a
# `run`, declared ports and run files: what it reads, writes, refuses and
# accepts, and `check_native_job`.
#
# The port of the `JobSpec` parts of crates/js-agent-wire/tests/native_job.rs,
# bundle_program.rs, pinned_bundle.rs, one_job.rs (the start, not the
# platform), network.rs (ports), run_files.rs and env.rs, and of the
# `native::check_job` rule.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Arch, JobNetwork, Os, PortMap, TextMap
from js_wire.codec import DecodeError
from js_wire.command import Command, JobSpec, check_native_job
from js_wire.error import Rule, ValidationError
from js_wire.files import RunFile
from js_wire.limits import (
    MAX_ARGS,
    MAX_ENV,
    MAX_IMAGE_LEN,
    MAX_PORTS,
    MAX_PROGRAM_LEN,
    MAX_RUN_FILE_NAME_LEN,
    MAX_RUN_FILES,
)
from js_wire.native import (
    BUNDLE_ENTRYPOINT_MAX,
    BUNDLE_PROGRAM_PREFIX,
    InputRef,
    NetworkLevel,
    OutputKind,
    OutputSpec,
    Placement,
)
from js_wire.refusal import (
    BUNDLE_DIGEST_REQUIRED,
    IMAGE_DIGEST_REQUIRED,
    INVALID_BUNDLE,
    INVALID_ENV,
    INVALID_FILE,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_PROGRAM,
    WALL_TIME_NOT_POSITIVE,
)
from js_wire.run import NativeSpec, RunSpec
from js_wire.vocab import Isolation, Limits, Mount

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime STAGE = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _long(n: Int) -> String:
    return String("a") * n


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


def _body() -> NativeSpec:
    var args: List[String] = ["-c", "a.c"]
    var inputs = List[InputRef]()
    inputs.append(InputRef.stage(STAGE, "src", Placement.Writable))
    inputs.append(InputRef.mount("cache", "sdk/14", "sdk"))
    var outputs = List[OutputSpec]()
    outputs.append(OutputSpec("out/a.o", OutputKind.File))
    outputs.append(OutputSpec("out/logs", OutputKind.Dir))
    return NativeSpec(
        "/usr/bin/clang",
        args^,
        _map1("PATH", "/usr/bin"),
        "src",
        inputs^,
        outputs^,
        NetworkLevel.Loopback,
    )


def _with_native(var native: NativeSpec) -> JobSpec:
    """The job of native_job.rs's `spec()` with `native` as its body."""
    var j = _job()
    j.image = String()
    j.args = List[String]()
    j.gpu_indices = List[UInt32]()
    j.mounts = List[Mount]()
    j.isolation = Isolation.Contained
    j.native = Optional[NativeSpec](native^)
    return j^


def _native_job() -> JobSpec:
    return _with_native(_body())


def _program_job(program: String, bundled: Bool) -> JobSpec:
    var j = _with_native(NativeSpec(program.copy()))
    if bundled:
        j.bundle = Optional[String]("toolchain@sha256:" + String(HEX))
    return j^


def _fault(spec: JobSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _pin_fault(spec: JobSpec) -> Optional[ValidationError]:
    try:
        spec.require_pinned()
    except e:
        return Optional[ValidationError](e)
    return None


def _same(f: Optional[ValidationError], field: StaticString, rule: Rule, code: StaticString) raises:
    assert_true(Bool(f))
    var e = f.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(code))


def _refused(spec: JobSpec, field: StaticString, rule: Rule, code: StaticString = INVALID_JOB) raises:
    _same(_fault(spec), field, rule, code)


def _accepted(spec: JobSpec) raises:
    var f = _fault(spec)
    if f:
        print(String(f.value()))
    assert_true(not Bool(f))


def _decoded_refused(text: String) -> Bool:
    try:
        _ = JobSpec.decode(text)
    except:
        return True
    return False


# ---- native_job.rs ----------------------------------------------------------

def _native_text() -> String:
    return String(
        '{"run_id":"run-1","lease_id":"1-1","image":"","native":{"program":"/usr/bin/clang","args":["-c","a.c"],'
        '"env":{"PATH":"/usr/bin"},"cwd":"src","inputs":[{"type":"stage","stage_id":"'
    ) + String(STAGE) + String(
        '","dest":"src","placement":"writable"},{"type":"mount","root_name":"cache","rel":"sdk/14","dest":"sdk"}],'
        '"outputs":[{"path":"out/a.o","kind":"file"},{"path":"out/logs","kind":"dir"}],"network":"loopback"},'
        '"args":[],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"pids":512,"wall_ms":60000},'
        '"gpu_indices":[],"mounts":[],"isolation":"contained","labels":{"team":"infra"},"heartbeat_seq":7}'
    )


def test_native_spec_wire_form() raises:
    """A native job spec with every field set encodes to its exact text (an
    empty `image` is still written, `args` is not `argv`), reads back to the
    same text and validates."""
    var spec = _native_job()
    assert_equal(spec.encode(), _native_text())
    var back = JobSpec.decode(_native_text())
    assert_equal(back.encode(), _native_text())
    assert_equal(back.native.value().program, "/usr/bin/clang")
    spec.validate()
    spec.require_pinned()


def test_a_body_asking_for_unix_sockets_and_local_mounts_has_its_own_words() raises:
    """A native body that asks for `loopback_unix` and `local_mounts` writes
    the level as that word and the option as `local_mounts: true`, reads back
    as itself and passes the job's checks."""
    var body = _body()
    body.network = NetworkLevel.LoopbackUnix
    body.local_mounts = True
    body.validate()
    var job = _with_native(body^)
    _accepted(job)
    var text = job.encode()
    assert_true('"network":"loopback_unix"' in text)
    assert_true('"local_mounts":true' in text)
    var back = JobSpec.decode(text)
    assert_true(back.native.value().local_mounts)
    assert_true(back.native.value().network == NetworkLevel.LoopbackUnix)
    assert_equal(back.encode(), text)


def test_container_start_has_no_native_key() raises:
    """A container spec encodes without a `native` key, so the existing wire
    form is unchanged."""
    assert_false('"native"' in _job().encode())


def test_minimal_native_start_takes_defaults() raises:
    """A native body with only `program` decodes with no arguments, no
    environment, the exec root as working directory, no inputs or outputs and
    no network; a start without `image` decodes, validates and pins."""
    var decoded = JobSpec.decode(
        '{"run_id":"r","lease_id":"1-1","native":{"program":"/bin/echo"},'
        '"limits":{"cpu_millis":1,"memory_bytes":1,"wall_ms":1}}'
    )
    var native = decoded.native.value().copy()
    assert_equal(native.program, "/bin/echo")
    assert_true(len(native.args) == 0 and native.env.is_empty() and native.cwd.byte_length() == 0)
    assert_true(len(native.inputs) == 0 and len(native.outputs) == 0)
    assert_true(native.network == NetworkLevel.Off)
    assert_equal(decoded.image, "")
    assert_true(decoded.isolation == Isolation.Contained)
    decoded.validate()
    decoded.require_pinned()


def test_unknown_fields_in_a_native_spec_are_ignored() raises:
    """Fields a newer sender adds, at every level of the body, are ignored and
    a round trip drops them."""
    var text = _native_text()
    text = text.replace('{"run_id"', '{"extra":1,"run_id"')
    text = text.replace('"native":{"program"', '"native":{"extra":{"a":1},"program"')
    text = text.replace('"type":"stage"', '"extra":true,"type":"stage"')
    var decoded = JobSpec.decode(text)
    assert_equal(decoded.encode(), _native_text())


def test_exactly_one_of_image_and_native() raises:
    """Neither an image nor a native body is an empty image, both is an
    inconsistent one, both under `invalid-image`."""
    var neither = _native_job()
    neither.native = None
    _refused(neither, "image", Rule.Empty, INVALID_IMAGE)
    var both = _native_job()
    both.image = _job().image.copy()
    _refused(both, "image", Rule.Inconsistent, INVALID_IMAGE)
    _accepted(_job())
    _native_job().require_pinned()


def test_a_native_job_leaves_container_fields_unused() raises:
    """A native job asks for no GPU, no container mount, no host isolation, no
    container arguments, no network level and no ports."""
    var host = _native_job()
    host.isolation = Isolation.Host
    _refused(host, "isolation", Rule.Inconsistent)
    var args = _native_job()
    args.args.append("x")
    _refused(args, "args", Rule.Inconsistent)
    var gpu = _native_job()
    gpu.gpu_indices.append(0)
    _refused(gpu, "gpu_indices", Rule.Inconsistent)
    var mounts = _native_job()
    mounts.mounts.append(Mount("cache", "inputs/a", True))
    _refused(mounts, "mounts", Rule.Inconsistent)
    var network = _native_job()
    network.network = JobNetwork.AllowList
    _refused(network, "network", Rule.Inconsistent)
    var ports = _native_job()
    ports.ports.append(PortMap(8080, 80))
    _refused(ports, "ports", Rule.Inconsistent)


def test_check_native_job_reports_the_first_clash_in_its_order() raises:
    """With every clash present, `check_native_job` names `isolation` first,
    then `args`, `gpu_indices`, `mounts`, `network` and `ports` as each is
    removed; a bundle program without a bundle is named before any of them; a
    clean job passes."""
    var job = _job()
    job.network = JobNetwork.Open
    job.ports.append(PortMap(8080, 80))
    var native = NativeSpec("/usr/bin/clang")
    var order: List[String] = ["isolation", "args", "gpu_indices", "mounts", "network", "ports"]
    for field in order:
        var failed = False
        try:
            check_native_job(job, native)
        except e:
            failed = True
            assert_equal(String(e.field), field)
            assert_true(e.rule == Rule.Inconsistent)
            assert_equal(String(e.code), String(INVALID_JOB))
        assert_true(failed)
        if field == "isolation":
            job.isolation = Isolation.Contained
        elif field == "args":
            job.args = List[String]()
        elif field == "gpu_indices":
            job.gpu_indices = List[UInt32]()
        elif field == "mounts":
            job.mounts = List[Mount]()
        elif field == "network":
            job.network = JobNetwork.None_
        else:
            job.ports = List[PortMap]()
    check_native_job(job, native)
    var bundled = _job()
    var failed = False
    try:
        check_native_job(bundled, NativeSpec("@bundle/clang"))
    except e:
        failed = True
        assert_equal(String(e.field), "native.program")
        assert_true(e.rule == Rule.Inconsistent)
        assert_equal(String(e.code), String(INVALID_PROGRAM))
    assert_true(failed)
    job.bundle = Optional[String]("toolchain@sha256:" + String(HEX))
    check_native_job(job, NativeSpec("@bundle/clang"))


def test_a_native_job_keeps_the_job_checks() raises:
    """Limits and the rest of the job are checked for a native start as for a
    container one."""
    var wall = _native_job()
    wall.limits.wall_ms = 0
    _refused(wall, "limits.wall_ms", Rule.OutOfRange, WALL_TIME_NOT_POSITIVE)
    var id = _native_job()
    id.run_id = "bad id"
    _refused(id, "run_id", Rule.BadChars)


def test_program_rules() raises:
    """The program must be an absolute path with clean parts and a bounded
    length, under `invalid-program`, named `native.program`."""
    var empty = _program_job("", False)
    _refused(empty, "native.program", Rule.Empty, INVALID_PROGRAM)
    _refused(_program_job("/" + _long(MAX_PROGRAM_LEN), False), "native.program", Rule.TooLong, INVALID_PROGRAM)
    _refused(_program_job("clang", False), "native.program", Rule.Escapes, INVALID_PROGRAM)
    _refused(_program_job("/usr/../bin/clang", False), "native.program", Rule.Escapes, INVALID_PROGRAM)
    _refused(_program_job("/usr//bin", False), "native.program", Rule.Empty, INVALID_PROGRAM)
    _accepted(_program_job("/" + _long(MAX_PROGRAM_LEN - 1), False))


def test_native_args_env_and_paths_are_bounded_under_native_names() raises:
    """The native body's arguments, environment, working directory, inputs and
    outputs are held to their bounds under `native.*` names."""
    var args = _body()
    for _ in range(MAX_ARGS + 1):
        args.args.append("a")
    _refused(_with_native(args^), "native.args", Rule.TooMany)
    var env = _body()
    env.env = _map1("LD_PRELOAD", "x")
    _refused(_with_native(env^), "native.env", Rule.Reserved, INVALID_ENV)
    var many = _body()
    many.env = TextMap()
    for i in range(MAX_ENV + 1):
        _ = many.env.insert("K" + String(i), "")
    _refused(_with_native(many^), "native.env", Rule.TooMany, INVALID_ENV)
    var cwd = _body()
    cwd.cwd = "a/../b"
    _refused(_with_native(cwd^), "native.cwd", Rule.Escapes)
    var dup = _body()
    dup.inputs = List[InputRef]()
    dup.inputs.append(InputRef.stage(STAGE, "a"))
    dup.inputs.append(InputRef.stage(STAGE, "A"))
    _refused(_with_native(dup^), "native.inputs", Rule.Duplicate)
    var over = _body()
    over.outputs.append(OutputSpec("out/a.o", OutputKind.Dir))
    _refused(_with_native(over^), "native.outputs", Rule.Duplicate)
    var mount = _body()
    mount.inputs = List[InputRef]()
    mount.inputs.append(InputRef.mount("cache", "../x", "d"))
    _refused(_with_native(mount^), "mounts.rel", Rule.Escapes, "invalid-mount")


def test_a_start_with_no_image_key_is_refused_not_skipped() raises:
    """A job start whose `image` key is missing decodes (the field defaults to
    empty) and is refused as `invalid-job` naming `image` instead of reading
    as an unknown command."""
    var command = Command.decode(
        '{"type":"job_start","job_id":"r","allocation_id":"1-1","booked":{"cpu_millis":1,"memory_bytes":1},"wall_ms":1}'
    )
    assert_true(command.is_job_start())
    var failed = False
    try:
        command.start.value().validate()
    except e:
        failed = True
        assert_equal(String(e.field), "image")
        assert_true(e.rule == Rule.Empty)
        assert_equal(String(e.code), String(INVALID_JOB))
    assert_true(failed)


# ---- bundle_program.rs ------------------------------------------------------


def test_a_bundle_entrypoint_program_is_accepted_beside_a_bundle() raises:
    """Entrypoint names of letters, digits and `. _ + -`, the first a letter
    or digit, up to the cap, are accepted beside a bundle, and pin."""
    var names: List[String] = [
        "@bundle/clang",
        "@bundle/c++",
        "@bundle/clang-18",
        "@bundle/ld.lld",
        "@bundle/Tool_1",
        "@bundle/0",
        String(BUNDLE_PROGRAM_PREFIX) + _long(BUNDLE_ENTRYPOINT_MAX),
    ]
    for program in names:
        var spec = _program_job(program, True)
        _accepted(spec)
        spec.require_pinned()


def test_a_malformed_bundle_entrypoint_is_refused() raises:
    """An empty entrypoint, a path, a climb, a leading dot, dash or plus, a
    space, a NUL and a name over the cap are refused `invalid-program` naming
    `native.program`."""
    _refused(_program_job("@bundle/", True), "native.program", Rule.Empty, INVALID_PROGRAM)
    var bad: List[String] = [
        "@bundle/a/b",
        "@bundle/..",
        "@bundle/../x",
        "@bundle/.hidden",
        "@bundle/-x",
        "@bundle/+x",
        "@bundle/a b",
        "@bundle/a" + chr(0) + "b",
    ]
    for program in bad:
        _refused(_program_job(program, True), "native.program", Rule.BadChars, INVALID_PROGRAM)
    var over = String(BUNDLE_PROGRAM_PREFIX) + _long(BUNDLE_ENTRYPOINT_MAX + 1)
    _refused(_program_job(over, True), "native.program", Rule.TooLong, INVALID_PROGRAM)


def test_a_bundle_program_needs_its_bundle_and_a_host_program_does_not() raises:
    """A program inside a bundle in a job that has no bundle is refused
    `invalid-program`; a host path beside a bundle stays valid, and `@bundle`
    without the slash is an ordinary relative path, refused as one."""
    _refused(_program_job("@bundle/clang", False), "native.program", Rule.Inconsistent, INVALID_PROGRAM)
    _accepted(_program_job("/usr/bin/clang", True))
    _refused(_program_job("@bundle", True), "native.program", Rule.Escapes, INVALID_PROGRAM)


# ---- pinned_bundle.rs -------------------------------------------------------


def _image_verdict(image: String) raises -> Int:
    """0 accepted, 1 unpinned, 2 malformed."""
    var spec = _job()
    spec.image = image.copy()
    var f = _fault(spec)
    if not f:
        f = _pin_fault(spec)
    if not f:
        return 0
    if String(f.value().code) == String(IMAGE_DIGEST_REQUIRED):
        return 1
    assert_equal(String(f.value().code), String(INVALID_IMAGE))
    return 2


def _bundle_verdict(bundle: String) raises -> Int:
    var spec = _native_job()
    spec.bundle = Optional[String](bundle.copy())
    var f = _fault(spec)
    if f:
        assert_equal(String(f.value().code), String(INVALID_BUNDLE))
        assert_equal(String(f.value().field), "bundle")
        return 2
    f = _pin_fault(spec)
    if not f:
        return 0
    _same(f, "bundle", Rule.NotPinned, BUNDLE_DIGEST_REQUIRED)
    return 1


def _hex(n: Int) -> String:
    var all = String(HEX)
    return String(all[byte=0:n])


def test_images_and_bundles_accept_and_refuse_the_same_pins() raises:
    """One table of references run through the image check and the bundle
    check: every row gives the stated verdict for both."""
    var sha = "sha256:" + String(HEX)
    var texts: List[String] = [
        "a@" + sha,
        "ghcr.io/o/i:v1@" + sha,
        "localhost:5000/x/y:1.2-rc_1@" + sha,
        "ubuntu:24.04",
        "alpine",
        "a@sha256:" + _hex(40),
        "a@sha256:" + _hex(63),
        "a@" + sha + "0",
        "a@sha512:" + String(HEX) + String(HEX),
        "a@sha256:" + _hex(31),
        "a@sha256:" + String(HEX).upper(),
        "a@sha256",
        "a@sha256:",
        "a@:abc",
        "A@" + sha,
        "oci:foo@" + sha,
        "a" + chr(0) + "b@" + sha,
        "two words",
        _long(MAX_IMAGE_LEN) + "@" + sha,
    ]
    var verdicts: List[Int] = [0, 0, 0, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2]
    for i in range(len(texts)):
        assert_equal(_image_verdict(texts[i]), verdicts[i])
        assert_equal(_bundle_verdict(texts[i]), verdicts[i])


def test_an_unpinned_bundle_is_refused_by_its_own_code() raises:
    """A bundle with a tag only is refused `bundle-digest-required` naming
    `bundle`, and a malformed one, a too long one and an empty one
    `invalid-bundle`."""
    var spec = _job()
    spec.bundle = Optional[String]("toolchain:latest")
    _same(_pin_fault(spec), "bundle", Rule.NotPinned, BUNDLE_DIGEST_REQUIRED)
    var bad = _job()
    bad.bundle = Optional[String]("Bad Name@sha256:00")
    _refused(bad, "bundle", Rule.BadChars, INVALID_BUNDLE)
    bad.bundle = Optional[String](_long(MAX_IMAGE_LEN + 1))
    _refused(bad, "bundle", Rule.TooLong, INVALID_BUNDLE)
    bad.bundle = Optional[String]("")
    _refused(bad, "bundle", Rule.Empty, INVALID_BUNDLE)


def test_a_bundle_without_native_is_refused_as_needing_native() raises:
    """A bundle without a native body is refused `invalid-bundle` with the
    rule that says a bundle needs a native job, whether the image is set or
    empty."""
    var with_image = _job()
    with_image.bundle = Optional[String]("toolchain@sha256:" + String(HEX))
    _refused(with_image, "bundle", Rule.NeedsNative, INVALID_BUNDLE)
    var without = _job()
    without.image = String()
    without.bundle = Optional[String]("toolchain@sha256:" + String(HEX))
    _refused(without, "bundle", Rule.NeedsNative, INVALID_BUNDLE)


def test_a_native_job_with_a_bundle_is_accepted() raises:
    """A native job with a pinned bundle is accepted by `validate` and by
    `require_pinned`."""
    var spec = _program_job("/bin/echo", True)
    _accepted(spec)
    spec.require_pinned()


def test_a_bundle_beside_an_image_is_refused_as_inconsistent() raises:
    """A native job that has an image as well as a bundle is refused
    `invalid-bundle`, `Inconsistent`, naming `bundle`."""
    var spec = _program_job("/bin/echo", True)
    spec.image = _job().image.copy()
    _refused(spec, "bundle", Rule.Inconsistent, INVALID_BUNDLE)


def test_a_native_job_with_a_tag_only_bundle_is_not_pinned() raises:
    """A native job with a tag-only bundle is refused
    `bundle-digest-required`: the pin is checked before the native job's early
    return."""
    var spec = _program_job("/bin/echo", False)
    spec.require_pinned()
    spec.bundle = Optional[String]("toolchain:latest")
    _same(_pin_fault(spec), "bundle", Rule.NotPinned, BUNDLE_DIGEST_REQUIRED)


def test_a_bundle_round_trips_and_an_unknown_field_is_ignored() raises:
    """A spec that carries a bundle writes it as a plain string, a job without
    one writes no `bundle`, and a field a later version adds is ignored, not
    kept."""
    assert_false('"bundle"' in _job().encode())
    var spec = _job()
    spec.bundle = Optional[String]("toolchain:1@sha256:" + String(HEX))
    var text = spec.encode()
    assert_true('"bundle":"toolchain:1@sha256:' + String(HEX) + '"' in text)
    var later = text.replace('{"run_id"', '{"added_later":{"k":1},"run_id"')
    var decoded = JobSpec.decode(later)
    assert_equal(decoded.encode(), text)
    assert_equal(decoded.bundle.value(), "toolchain:1@sha256:" + String(HEX))


def test_a_bundle_job_has_an_empty_image_on_the_wire() raises:
    """A native job with a bundle is written with `"image":""`, so an agent
    from before the field refuses it as an empty image and never runs it as a
    plain image job."""
    var spec = _program_job("/bin/echo", True)
    assert_true('"image":"","native":{"program":"/bin/echo"' in spec.encode())


# ---- one_job.rs (the start) -------------------------------------------------


def _run() -> RunSpec:
    var args: List[String] = ["--version"]
    return RunSpec("@bundle/tool", args^, _map1("LANG", "C"))


def _start(os: Os, arch: Arch) -> JobSpec:
    var j = _job()
    j.args = List[String]()
    j.run = Optional[RunSpec](_run())
    j.os = Optional[Os](os)
    j.arch = Optional[Arch](arch)
    return j^


def test_a_start_with_an_image_parses_on_both_platforms() raises:
    """One image-and-run start, decoded with `os: linux` and with `os: macos`,
    validates and pins in both and round-trips; `@bundle/tool` and an absolute
    program are accepted on both, and a run naming no platform is checked the
    same way."""
    var oses: List[String] = ["linux", "macos"]
    for os in oses:
        var text = (
            '{"run_id":"run-1","lease_id":"1-1","image":"toolchain:1@sha256:'
            + String(HEX)
            + '","run":{"program":"@bundle/tool","args":["--version"]},"os":"'
            + os
            + '","arch":"arm64","limits":{"cpu_millis":1000,"memory_bytes":1024,"wall_ms":60000}}'
        )
        var spec = JobSpec.decode(text)
        assert_equal(spec.os.value().name(), os)
        assert_equal(spec.run.value().program, "@bundle/tool")
        assert_true(not Bool(spec.native))
        _accepted(spec)
        spec.require_pinned()
        assert_equal(JobSpec.decode(spec.encode()).encode(), spec.encode())
        var absolute = spec.copy()
        absolute.run.value().program = "/usr/bin/make"
        _accepted(absolute)
    var unnamed = _start(Os.Macos, Arch.Arm64)
    unnamed.os = None
    unnamed.arch = None
    _accepted(unnamed)
    unnamed.require_pinned()


def test_a_run_without_an_image_is_refused() raises:
    """A run beside an empty image is refused `invalid-image` naming `image`,
    and the same with the `image` key left out."""
    var spec = _start(Os.Macos, Arch.Arm64)
    spec.image = String()
    _refused(spec, "image", Rule.Empty, INVALID_IMAGE)
    var text = _start(Os.Linux, Arch.X86_64).encode().replace('"image":"ubuntu:24.04@sha256:' + String(HEX) + '",', "")
    assert_false('"image"' in text)
    _refused(JobSpec.decode(text), "image", Rule.Empty, INVALID_IMAGE)


def test_run_beside_native_is_refused() raises:
    """A run beside a native body is refused `invalid-job` naming `run`,
    whether the image is there or empty as a native start has it."""
    var spec = _start(Os.Macos, Arch.Arm64)
    spec.native = Optional[NativeSpec](NativeSpec.from_run(_run()))
    _refused(spec, "run", Rule.Inconsistent)
    spec.image = String()
    _refused(spec, "run", Rule.Inconsistent)


def test_a_run_is_the_only_command_line_and_names_its_bundle_by_the_image() raises:
    """The job's own `args` beside a run are refused naming `args`, a legacy
    `bundle` beside it is refused as a bundle with no native body, and the
    image must be pinned."""
    var args = _start(Os.Linux, Arch.X86_64)
    args.args.append("make")
    _refused(args, "args", Rule.Inconsistent)
    var bundle = _start(Os.Macos, Arch.Arm64)
    bundle.bundle = Optional[String]("toolchain:1@sha256:" + String(HEX))
    _refused(bundle, "bundle", Rule.NeedsNative, INVALID_BUNDLE)
    var tag = _start(Os.Linux, Arch.X86_64)
    tag.image = "ubuntu:24.04"
    _accepted(tag)
    _same(_pin_fault(tag), "image", Rule.NotPinned, IMAGE_DIGEST_REQUIRED)


def test_a_run_body_is_held_to_the_native_bounds_under_its_own_names() raises:
    """The run body is held to the native body's bounds, each fault reported
    under its `run.*` field."""
    var relative = _start(Os.Linux, Arch.X86_64)
    relative.run.value().program = "bin/tool"
    _refused(relative, "run.program", Rule.Escapes, INVALID_PROGRAM)
    var long_program = _start(Os.Linux, Arch.X86_64)
    long_program.run.value().program = "/" + _long(MAX_PROGRAM_LEN)
    _refused(long_program, "run.program", Rule.TooLong, INVALID_PROGRAM)
    var nul = _start(Os.Linux, Arch.X86_64)
    nul.run.value().args = List[String]()
    nul.run.value().args.append("a" + chr(0) + "b")
    _refused(nul, "run.args", Rule.BadChars)
    var env = _start(Os.Linux, Arch.X86_64)
    env.run.value().env = _map1("DYLD_INSERT_LIBRARIES", "x")
    _refused(env, "run.env", Rule.Reserved, INVALID_ENV)
    var cwd = _start(Os.Linux, Arch.X86_64)
    cwd.run.value().cwd = "a/../.."
    _refused(cwd, "run.cwd", Rule.Escapes)
    var inputs = _start(Os.Linux, Arch.X86_64)
    inputs.run.value().inputs = List[InputRef]()
    inputs.run.value().inputs.append(InputRef.stage(STAGE, "in"))
    inputs.run.value().inputs.append(InputRef.stage(STAGE, "IN"))
    _refused(inputs, "run.inputs", Rule.Duplicate)
    var caps = _start(Os.Linux, Arch.X86_64)
    caps.run.value().program = "/" + _long(MAX_PROGRAM_LEN - 1)
    _accepted(caps)


def test_an_unknown_platform_is_refused_and_a_legacy_spec_has_none() raises:
    """An `os` or `arch` this version cannot name fails to decode (`os` is
    case-sensitive; `amd64` is not an arch), an `aarch64` start decodes as
    `arm64` and re-encodes as `arm64`, and a legacy spec carries neither."""
    var text = _start(Os.Linux, Arch.X86_64).encode()
    assert_true(_decoded_refused(text.replace('"os":"linux"', '"os":"windows"')))
    assert_true(_decoded_refused(text.replace('"os":"linux"', '"os":"Linux"')))
    assert_true(_decoded_refused(text.replace('"arch":"x86_64"', '"arch":"amd64"')))
    assert_false(_decoded_refused(text))
    var aliased = JobSpec.decode(text.replace('"arch":"x86_64"', '"arch":"aarch64"'))
    assert_true(aliased.arch.value() == Arch.Arm64)
    assert_true('"arch":"arm64"' in aliased.encode())
    var legacy = _job().encode()
    assert_false('"os"' in legacy or '"arch"' in legacy or '"run"' in legacy)
    var decoded = JobSpec.decode(legacy)
    assert_true(not Bool(decoded.os) and not Bool(decoded.arch) and not Bool(decoded.run))


def test_a_run_body_decodes_its_defaults_and_refuses_what_it_cannot_read() raises:
    """A run with only `program` takes every default, a field this version
    does not know is ignored inside a start, and a run with no program, a
    malformed value or an unknown network, input type, placement or output
    kind fails to decode."""
    var base = _start(Os.Linux, Arch.X86_64).encode()
    var run = '"run":{"program":"@bundle/tool","args":["--version"],"env":{"LANG":"C"},"cwd":"","inputs":[],"outputs":[],"network":"off"}'
    assert_true(run in base)
    var with_unknown = base.replace(run, '"run":{"program":"@bundle/tool","args":["--version"],"env":{"LANG":"C"},"field_from_the_future":1}')
    assert_equal(JobSpec.decode(with_unknown).encode(), base)
    var bodies: List[String] = [
        '{"args":[]}',
        '{"program":"/bin/true","args":"make"}',
        '{"program":"/bin/true","network":"wide"}',
        '{"program":"/bin/true","inputs":[{"type":"url","dest":"a"}]}',
        '{"program":"/bin/true","inputs":[{"type":"stage","stage_id":"' + String(STAGE) + '","dest":"a","placement":"shared"}]}',
        '{"program":"/bin/true","outputs":[{"path":"a","kind":"link"}]}',
        '"make"',
    ]
    for body in bodies:
        assert_true(_decoded_refused(base.replace(run, '"run":' + body)))


# ---- network.rs (ports) -----------------------------------------------------


def _ports_job(var ports: List[PortMap]) -> JobSpec:
    var j = _job()
    j.ports = ports^
    return j^


def _port1(host: UInt16, container: UInt16) -> List[PortMap]:
    var ports = List[PortMap]()
    ports.append(PortMap(host, container))
    return ports^


def test_ports_are_validated_naming_the_field() raises:
    """A zero host or container port names its place (`ports[0].host`,
    `ports[1].container`), a host port given twice names the later one, and
    more than 16 is `ports`; 16, a port below 1024 and one container port
    behind two host ports are valid."""
    _refused(_ports_job(_port1(0, 80)), "ports[0].host", Rule.OutOfRange)
    var second = _port1(8080, 80)
    second.append(PortMap(8081, 0))
    _refused(_ports_job(second^), "ports[1].container", Rule.OutOfRange)
    var third = _port1(8080, 80)
    third.append(PortMap(8081, 81))
    third.append(PortMap(8080, 82))
    _refused(_ports_job(third^), "ports[2].host", Rule.Duplicate)
    var many = List[PortMap]()
    for n in range(1, 18):
        many.append(PortMap(UInt16(8000 + n), 80))
    _refused(_ports_job(many^), "ports", Rule.TooMany)
    var ok = _job()
    ok.ports = List[PortMap]()
    for n in range(1, 17):
        ok.ports.append(PortMap(UInt16(8000 + n), 80))
    assert_equal(len(ok.ports), MAX_PORTS)
    _accepted(ok)
    ok.ports = List[PortMap]()
    ok.ports.append(PortMap(80, 8080))
    ok.ports.append(PortMap(443, 8080))
    ok.ports.append(PortMap(1, 65535))
    _accepted(ok)
    ok.network = JobNetwork.Open
    _accepted(ok)


# ---- run_files.rs -----------------------------------------------------------


def _file(name: String, contents: String) -> RunFile:
    return RunFile(name.copy(), contents.copy())


def test_files_are_bounded_through_a_job() raises:
    """The number of files and a file name are held to the run-file rules
    under `invalid-file`; the cap passes."""
    var many = _job()
    for i in range(MAX_RUN_FILES):
        many.files.append(_file("f" + String(i), "x"))
    _accepted(many)
    many.files.append(_file("extra", "x"))
    _refused(many, "files", Rule.TooMany, INVALID_FILE)
    var bad = _job()
    bad.files.append(_file("a/b", "x"))
    _refused(bad, "files", Rule.BadChars, INVALID_FILE)
    var long_name = _job()
    long_name.files.append(_file(_long(MAX_RUN_FILE_NAME_LEN + 1), "x"))
    _refused(long_name, "files", Rule.TooLong, INVALID_FILE)


def test_the_files_field_is_additive_on_the_wire() raises:
    """A spec without files writes no `files` key, a spec with files
    round-trips, and a start written by an old server (no key) decodes with
    none."""
    var plain = _job().encode()
    assert_false('"files"' in plain)
    assert_equal(len(JobSpec.decode(plain).files), 0)
    var spec = _job()
    spec.files.append(_file("a", "x"))
    var text = spec.encode()
    assert_true('"files":[{"name":"a","contents":"x"}]' in text)
    assert_equal(JobSpec.decode(text).encode(), text)


def test_a_command_with_a_bad_file_is_refused() raises:
    """A job start carrying a bad file inside a command is refused by the
    command's own validation, with the file code."""
    var command = Command.decode(
        '{"type":"job_start","job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","image":"ubuntu:24.04@sha256:'
        + String(HEX)
        + '","command":["make"],"files":[{"name":"../x","contents":"x"}],"booked":{"cpu_millis":2000,"memory_bytes":1073741824},"wall_ms":60000}'
    )
    var failed = False
    try:
        command.validate()
    except e:
        failed = True
        assert_equal(String(e.code), String(INVALID_FILE))
    assert_true(failed)


# ---- decode.rs, env.rs ------------------------------------------------------


def test_isolation_absent_is_contained_and_unknown_is_refused() raises:
    """A start with no `isolation` member decodes as contained; one with a
    value this version does not know fails to decode with an error that names
    it."""
    var text = _job().encode()
    var absent = JobSpec.decode(text.replace('"isolation":"host",', ""))
    assert_true(absent.isolation == Isolation.Contained)
    var failed = False
    try:
        _ = JobSpec.decode(text.replace('"isolation":"host"', '"isolation":"vm"'))
    except e:
        failed = True
        assert_true("unknown variant `vm`" in String(e))
    assert_true(failed)
    assert_equal(JobSpec.decode(text).isolation.name(), "host")


def test_a_job_spec_with_valid_for_ms_decodes_and_encodes_without_it() raises:
    """A member from the release before (`valid_for_ms`) is ignored on decode
    and never written."""
    var text = _job().encode()
    var old = text.replace('"heartbeat_seq":7', '"heartbeat_seq":7,"valid_for_ms":10000')
    assert_equal(JobSpec.decode(old).encode(), text)


def main() raises:
    test_native_spec_wire_form()
    test_a_body_asking_for_unix_sockets_and_local_mounts_has_its_own_words()
    test_container_start_has_no_native_key()
    test_minimal_native_start_takes_defaults()
    test_unknown_fields_in_a_native_spec_are_ignored()
    test_exactly_one_of_image_and_native()
    test_a_native_job_leaves_container_fields_unused()
    test_check_native_job_reports_the_first_clash_in_its_order()
    test_a_native_job_keeps_the_job_checks()
    test_program_rules()
    test_native_args_env_and_paths_are_bounded_under_native_names()
    test_a_start_with_no_image_key_is_refused_not_skipped()
    test_a_bundle_entrypoint_program_is_accepted_beside_a_bundle()
    test_a_malformed_bundle_entrypoint_is_refused()
    test_a_bundle_program_needs_its_bundle_and_a_host_program_does_not()
    test_images_and_bundles_accept_and_refuse_the_same_pins()
    test_an_unpinned_bundle_is_refused_by_its_own_code()
    test_a_bundle_without_native_is_refused_as_needing_native()
    test_a_native_job_with_a_bundle_is_accepted()
    test_a_bundle_beside_an_image_is_refused_as_inconsistent()
    test_a_native_job_with_a_tag_only_bundle_is_not_pinned()
    test_a_bundle_round_trips_and_an_unknown_field_is_ignored()
    test_a_bundle_job_has_an_empty_image_on_the_wire()
    test_a_start_with_an_image_parses_on_both_platforms()
    test_a_run_without_an_image_is_refused()
    test_run_beside_native_is_refused()
    test_a_run_is_the_only_command_line_and_names_its_bundle_by_the_image()
    test_a_run_body_is_held_to_the_native_bounds_under_its_own_names()
    test_an_unknown_platform_is_refused_and_a_legacy_spec_has_none()
    test_a_run_body_decodes_its_defaults_and_refuses_what_it_cannot_read()
    test_ports_are_validated_naming_the_field()
    test_files_are_bounded_through_a_job()
    test_the_files_field_is_additive_on_the_wire()
    test_a_command_with_a_bad_file_is_refused()
    test_isolation_absent_is_contained_and_unknown_is_refused()
    test_a_job_spec_with_valid_for_ms_decodes_and_encodes_without_it()
    print("test_command_native: PASS")
