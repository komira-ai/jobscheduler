# =============================================================================
# test_job.mojo: what a job is, said once: the execution mode and operating
# system it names, the image it pins, the container it runs and the
# `Requirements` it reads from a lease request.
#
# The ported cases of the `#[cfg(test)]` module of crates/js-types/src/job.rs.
# `os_names_round_trip_and_others_are_refused` is ported against the text form
# of `Os` (`name`, `write_to` and `parse`): the serde encoding is not ported,
# the text it carries is the name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Arch,
    Capabilities,
    ClassId,
    DISK_GIB_KEY,
    EXEC_KEY,
    ExecMode,
    HostId,
    ImageDigestRef,
    ImageRefError,
    IsaLevel,
    ArmVersion,
    X86Level,
    JobContainer,
    JobNetwork,
    Model,
    OS_VERSION_KEY,
    Os,
    AcceleratorNeed,
    Platform,
    PlatformConflict,
    PortMap,
    Request,
    Requirements,
    RequirementsError,
    Resources,
    UnknownExecMode,
    UnknownOs,
)
comptime ISA_LEVEL_KEY = "isa_level"

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime HEX_UPPER = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"
comptime U64_MAX_GIB = UInt64(18446744073709551615) >> 30


def _caps(flat: List[String]) -> Capabilities:
    """The capabilities of a flat list of key, value, key, value, ..."""
    var out = Capabilities()
    var i = 0
    while i + 1 < len(flat):
        _ = out.insert(flat[i], flat[i + 1])
        i += 2
    return out^


def _request(flat: List[String]) raises -> Request:
    """A request for one `nvidia-a10` naming these capabilities."""
    return Request(
        class_=ClassId.new("whole-node"),
        resources=Resources.new(4000, 8, 1, Optional[String]("nvidia-a10")),
        capabilities=_caps(flat),
        max_wall_ns=UInt64(60_000_000_000),
        labels=Capabilities(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )


def _a10() raises -> AcceleratorNeed:
    """The need the test request's booked GPU states: one `nvidia-a10`."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse("nvidia-a10"))
    need.count = 1
    return need^


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    """Whether `opt` holds a value equal to `want`."""
    if not opt:
        return False
    return opt.value() == want


def _read(flat: List[String]) raises -> Requirements:
    """`Requirements.try_from_request` of the request, which must accept it."""
    return Requirements.try_from_request(_request(flat))


def _refusal(flat: List[String]) raises -> Optional[RequirementsError]:
    """The refusal `try_from_request` raises for the request; None when it
    accepts it."""
    var asked = _request(flat)
    try:
        _ = Requirements.try_from_request(asked)
    except e:
        return Optional[RequirementsError](e.copy())
    return Optional[RequirementsError]()


def _expect_refusal(flat: List[String], want: RequirementsError) raises:
    var got = _refusal(flat)
    assert_true(got is not None, "the request was accepted")
    assert_equal(got.value(), want)


def _base() raises -> Requirements:
    """The requirements of a request that names nothing."""
    return Requirements(
        resources=_request(List[String]()).resources.copy(),
        disk_bytes=Optional[UInt64](),
        os=Optional[String](),
        arch=Optional[String](),
        isa_level=Optional[IsaLevel](),
        os_version=Optional[UInt32](),
        exec=Optional[ExecMode](),
        accelerator=Optional[AcceleratorNeed](_a10()),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _with_platform(
    flat: List[String], os: Os, arch: Arch
) raises -> Requirements:
    return Requirements.from_request(_request(flat)).with_image_platform(os, arch)


def _conflict(
    flat: List[String], os: Os, arch: Arch
) raises -> Optional[PlatformConflict]:
    """The conflict `with_image_platform` raises; None when the platform joins."""
    var base = Requirements.from_request(_request(flat))
    try:
        _ = base.with_image_platform(os, arch)
    except e:
        return Optional[PlatformConflict](e.copy())
    return Optional[PlatformConflict]()


def _is_conflict(flat: List[String], os: Os, arch: Arch, which: String) raises:
    var got = _conflict(flat, os, arch)
    assert_true(got is not None, "the platform joined")
    assert_equal(got.value().os_or_arch, which)


def test_modes_round_trip_and_unknown_is_refused() raises:
    var modes: List[ExecMode] = [ExecMode.Container, ExecMode.SandboxExec]
    for i in range(len(modes)):
        var mode = modes[i]
        assert_true(ExecMode.parse(String(mode)) == mode)
    var refused = False
    try:
        _ = ExecMode.parse("Container")
    except err:
        refused = True
        assert_true(err == UnknownExecMode("Container"))
        assert_true("known: container, sandbox-exec" in String(err))
    assert_true(refused)


def test_requirements_read_os_and_arch_from_the_request() raises:
    var wanted = Requirements.from_request(
        _request(["os", "linux", "arch", "x86_64", "driver", "550"])
    )
    assert_true(_holds(wanted.os, String("linux")))
    assert_true(_holds(wanted.arch, String("x86_64")))
    assert_equal(wanted.resources.gpus(), UInt64(1))
    assert_true(_holds(wanted.resources.gpu_class(), String("nvidia-a10")))
    assert_true(wanted.disk_bytes is None)
    assert_true(wanted.exec is None)


def test_a_request_without_platform_capabilities_asks_for_any_platform() raises:
    var none = Requirements.from_request(_request(["driver", "550"]))
    assert_true(none.os is None)
    assert_true(none.arch is None)
    var os_only = Requirements.from_request(_request(["os", "macos"]))
    assert_true(_holds(os_only.os, String("macos")))
    assert_true(os_only.arch is None)
    var arch_only = Requirements.from_request(_request(["arch", "aarch64"]))
    assert_true(arch_only.os is None)
    assert_true(_holds(arch_only.arch, String("arm64")))
    assert_true(arch_only.isa_level is None)


def test_the_requested_arch_is_normalised() raises:
    var cases: List[String] = [String("aarch64"), String("arm64"), String("arm64"), String("arm64"), String("x86_64"), String("x86_64"), String("sparc"), String("sparc")]
    var i = 0
    while i < len(cases):
        var caps: List[String] = [String("arch"), String(cases[i])]
        var lenient = Requirements.from_request(_request(caps))
        var strict = _read(caps)
        assert_true(_holds(lenient.arch, cases[i + 1]), cases[i])
        assert_true(_holds(strict.arch, cases[i + 1]), cases[i])
        i += 2
    var refused = _request(["arch", "aarch64", EXEC_KEY, "native"])
    var lenient = Requirements.from_request(refused)
    assert_true(_holds(lenient.arch, String("arm64")))


def test_previous_request_bodies_parse_unchanged() raises:
    var none = _base()
    assert_true(_read(List[String]()) == none)
    var arches: List[String] = [String("x86_64"), String("arm64")]
    for i in range(len(arches)):
        var want = none.copy()
        want.os = Optional[String]("linux")
        want.arch = Optional[String](arches[i])
        assert_true(_read(["os", "linux", "arch", arches[i]]) == want)
    var want = none.copy()
    want.disk_bytes = Optional[UInt64](UInt64(40) << 30)
    want.exec = Optional[ExecMode](ExecMode.Container)
    assert_true(_read([DISK_GIB_KEY, "40", EXEC_KEY, "container"]) == want)


def _check_one_bad_field(
    disk: String, exec: String, isa: String, refusal: RequirementsError
) raises:
    var caps: List[String] = [String("os"), String("linux"), String("arch"), String("aarch64"), String(DISK_GIB_KEY), String(disk), String(EXEC_KEY), String(exec)]
    caps.append(ISA_LEVEL_KEY)
    caps.append(isa)
    var asked = _request(caps)
    _expect_refusal(caps, refusal)
    var lenient = Requirements.from_request(asked)
    var want = Requirements(
        resources=asked.resources.copy(),
        disk_bytes=Optional[UInt64](),
        os=Optional[String]("linux"),
        arch=Optional[String]("arm64"),
        isa_level=Optional[IsaLevel](),
        os_version=Optional[UInt32](),
        exec=Optional[ExecMode](),
        accelerator=Optional[AcceleratorNeed](_a10()),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )
    assert_true(lenient == want, String(refusal))


def test_one_bad_field_clears_disk_mode_and_level_together() raises:
    _check_one_bad_field(
        "lots", "container", "x86-64-v3", RequirementsError.BadDisk("lots")
    )
    _check_one_bad_field(
        "40", "native", "x86-64-v3", RequirementsError.BadExec("native")
    )
    _check_one_bad_field(
        "40",
        "container",
        "x86-64-v9",
        RequirementsError.BadIsaLevel("x86-64-v9"),
    )


def test_the_os_version_comes_from_the_request() raises:
    var asked = _read([OS_VERSION_KEY, "26"])
    assert_true(_holds(asked.os_version, UInt32(26)))
    var none = _read(["os", "macos"])
    assert_true(none.os_version is None)
    var bads: List[String] = [String(""), String("26.1"), String("x"), String("-1")]
    for i in range(len(bads)):
        var bad = bads[i]
        _expect_refusal([OS_VERSION_KEY, bad], RequirementsError.BadOsVersion(bad))
        var lenient = Requirements.from_request(_request([OS_VERSION_KEY, bad]))
        assert_true(lenient.os_version is None, bad)
    assert_equal(
        String(RequirementsError.BadOsVersion("26.1")),
        'os_version must be a whole major version number such as 26, not "26.1"',
    )


def test_the_isa_level_comes_from_the_request() raises:
    var x86 = Requirements.from_request(_request([ISA_LEVEL_KEY, "x86-64-v3"]))
    assert_true(_holds(x86.isa_level, IsaLevel.X86_64(X86Level.V3)))
    var arm = _read([ISA_LEVEL_KEY, "armv8.2-a"])
    assert_true(_holds(arm.isa_level, IsaLevel.Arm64(ArmVersion.V8_2)))
    var none = _read(["os", "linux"])
    assert_true(none.isa_level is None)
    var bads: List[String] = [String("x86-64-v9"), String(""), String("armv8.2"), String("X86-64-V3")]
    for i in range(len(bads)):
        var bad = bads[i]
        _expect_refusal([ISA_LEVEL_KEY, bad], RequirementsError.BadIsaLevel(bad))
        var lenient = Requirements.from_request(_request([ISA_LEVEL_KEY, bad]))
        assert_true(lenient.isa_level is None, bad)
    assert_equal(
        String(RequirementsError.BadIsaLevel("x86-64-v9")),
        (
            "isa_level must be x86-64-v1 to x86-64-v4 or armv8.0-a to"
            ' armv8.4-a, not "x86-64-v9"'
        ),
    )


def test_disk_and_mode_come_from_the_request() raises:
    var both = Requirements.from_request(
        _request([DISK_GIB_KEY, "50", EXEC_KEY, "sandbox-exec"])
    )
    assert_true(_holds(both.disk_bytes, UInt64(50) << 30))
    assert_true(_holds(both.exec, ExecMode.SandboxExec))
    var disk = Requirements.from_request(_request([DISK_GIB_KEY, "1"]))
    assert_true(_holds(disk.disk_bytes, UInt64(1) << 30))
    assert_true(disk.exec is None)
    var mode = Requirements.from_request(_request([EXEC_KEY, "container"]))
    assert_true(mode.disk_bytes is None)
    assert_true(_holds(mode.exec, ExecMode.Container))
    var zero = Requirements.from_request(_request([DISK_GIB_KEY, "0"]))
    assert_true(_holds(zero.disk_bytes, UInt64(0)))
    var top = _read([DISK_GIB_KEY, String(U64_MAX_GIB)])
    assert_true(_holds(top.disk_bytes, U64_MAX_GIB << 30))


def test_a_bad_disk_or_mode_is_refused() raises:
    var over = String(U64_MAX_GIB + 1)
    var texts: List[String] = [String(""), String("-1"), String("1.5"), String("ten"), String(over)]
    for i in range(len(texts)):
        _expect_refusal(
            [DISK_GIB_KEY, texts[i]], RequirementsError.BadDisk(texts[i])
        )
    var modes: List[String] = [String(""), String("Container"), String("native")]
    for i in range(len(modes)):
        _expect_refusal([EXEC_KEY, modes[i]], RequirementsError.BadExec(modes[i]))
    var said = String(RequirementsError.BadExec("x"))
    assert_true("container or sandbox-exec" in said, said)
    said = String(RequirementsError.BadDisk("x"))
    assert_true("disk-gib" in said, said)
    var lenient = Requirements.from_request(
        _request([DISK_GIB_KEY, "ten", EXEC_KEY, "native", "os", "macos"])
    )
    assert_true(lenient.disk_bytes is None)
    assert_true(lenient.exec is None)
    assert_true(_holds(lenient.os, String("macos")))


def test_an_image_with_a_digest_parses() raises:
    var image = ImageDigestRef.parse(
        String("registry.example/team/app:1.2@sha256:") + HEX
    )
    assert_equal(String(image.name()), "registry.example/team/app:1.2")
    assert_equal(String(image.digest()), String("sha256:") + HEX)
    var spec = JobContainer.new(image.copy(), [String("run"), String("--fast")])
    spec.platform = Optional[Platform](Platform(os=Os.Macos, arch=Arch.Arm64))
    assert_true(spec.image == image)
    assert_equal(len(spec.command), 2)
    assert_true(spec.platform.value().os == Os.Macos)
    assert_true(spec.platform.value().arch == Arch.Arm64)


def test_os_names_round_trip_and_others_are_refused() raises:
    var oses: List[Os] = [Os.Linux, Os.Macos]
    var names: List[String] = [String("linux"), String("macos")]
    for i in range(len(oses)):
        assert_equal(oses[i].name(), names[i])
        assert_true(Os.parse(String(oses[i])) == oses[i])
        assert_equal(String(oses[i]), names[i])
    var bads: List[String] = [String("darwin"), String("Linux"), String("MACOS"), String("")]
    for i in range(len(bads)):
        var refused = False
        try:
            _ = Os.parse(bads[i])
        except err:
            refused = True
            assert_true(err == UnknownOs(bads[i]), bads[i])
        assert_true(refused, bads[i])
    assert_equal(
        String(UnknownOs("darwin")),
        'unknown operating system "darwin"; known: linux, macos',
    )


def test_the_image_platform_joins_the_requirements_and_a_conflict_is_refused() raises:
    var filled = _with_platform(List[String](), Os.Macos, Arch.Arm64)
    assert_true(_holds(filled.os, String("macos")))
    assert_true(_holds(filled.arch, String("arm64")))
    assert_true(filled.resources == _request(List[String]()).resources)
    var same = _with_platform(
        ["os", "linux", "arch", "x86_64"], Os.Linux, Arch.X86_64
    )
    assert_true(_holds(same.os, String("linux")))
    var alias = _with_platform(["arch", "aarch64"], Os.Macos, Arch.Arm64)
    assert_true(_holds(alias.arch, String("arm64")))
    _is_conflict(["os", "linux"], Os.Macos, Arch.Arm64, "os")
    _is_conflict(["os", "Macos"], Os.Macos, Arch.Arm64, "os")
    _is_conflict(["arch", "x86_64"], Os.Macos, Arch.Arm64, "arch")
    _is_conflict(["os", "linux", "arch", "x86_64"], Os.Macos, Arch.Arm64, "os")
    _is_conflict(["arch", "ARM64"], Os.Macos, Arch.Arm64, "arch")
    var constrained = _read(
        [DISK_GIB_KEY, "40", ISA_LEVEL_KEY, "armv8.2-a", EXEC_KEY, "sandbox-exec"]
    )
    assert_true(_holds(constrained.disk_bytes, UInt64(40) << 30))
    assert_true(_holds(constrained.isa_level, IsaLevel.parse("armv8.2-a")))
    assert_true(_holds(constrained.exec, ExecMode.SandboxExec))
    var merged = constrained.copy().with_image_platform(Os.Macos, Arch.Arm64)
    var want = constrained.copy()
    want.os = Optional[String]("macos")
    want.arch = Optional[String]("arm64")
    # Disk, ISA level and mode are kept.
    assert_true(merged == want)
    assert_equal(
        String(PlatformConflict(os_or_arch="os")),
        "the request asks for another os than the job's image is built for",
    )


def test_none_is_the_default_and_has_loopback_only() raises:
    var image = ImageDigestRef.parse(String("app@sha256:") + HEX)
    var spec = JobContainer.new(image^, [String("run")])
    assert_true(spec.network == JobNetwork.None_)
    assert_true(JobNetwork.default() == JobNetwork.None_)
    assert_true(len(spec.ports) == 0)
    var opened = spec.copy()
    opened.network = JobNetwork.Open
    opened.ports = [PortMap(host=UInt16(8080), container=UInt16(80))]
    assert_true(opened != spec)


def _image_refusal(text: String) -> Optional[ImageRefError]:
    """The refusal `ImageDigestRef.parse` raises; None when it pins."""
    try:
        _ = ImageDigestRef.parse(text)
    except e:
        return Optional[ImageRefError](e.copy())
    return Optional[ImageRefError]()


def _expect_image(text: String, want: ImageRefError) raises:
    var got = _image_refusal(text)
    assert_true(_holds(got, want), text)


def test_an_image_that_does_not_pin_its_content_is_refused() raises:
    _expect_image("app:latest", ImageRefError.NoDigest)
    _expect_image(String("app@sha512:") + HEX, ImageRefError.BadDigest)
    _expect_image("app@sha256:abcd", ImageRefError.BadDigest)
    _expect_image(String("app@sha256:") + HEX_UPPER, ImageRefError.BadDigest)
    _expect_image(String("@sha256:") + HEX, ImageRefError.BadName)
    _expect_image(String("my app@sha256:") + HEX, ImageRefError.BadName)
    assert_true("digest" in String(ImageRefError.NoDigest))


def main() raises:
    test_modes_round_trip_and_unknown_is_refused()
    test_requirements_read_os_and_arch_from_the_request()
    test_a_request_without_platform_capabilities_asks_for_any_platform()
    test_the_requested_arch_is_normalised()
    test_previous_request_bodies_parse_unchanged()
    test_one_bad_field_clears_disk_mode_and_level_together()
    test_the_os_version_comes_from_the_request()
    test_the_isa_level_comes_from_the_request()
    test_disk_and_mode_come_from_the_request()
    test_a_bad_disk_or_mode_is_refused()
    test_an_image_with_a_digest_parses()
    test_os_names_round_trip_and_others_are_refused()
    test_the_image_platform_joins_the_requirements_and_a_conflict_is_refused()
    test_none_is_the_default_and_has_loopback_only()
    test_an_image_that_does_not_pin_its_content_is_refused()
    print("test_job: PASS")
