# =============================================================================
# test_job_edges.mojo: the parts of crates/js-types/src/job.rs that the ported
# tests of test_job.mojo leave unrun: the text of every refusal, the capability
# keys, the order in which the capabilities of a request are read, the
# boundaries of a major version and of a disk size, and a container that
# names nothing.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    AccelError,
    Arch,
    COMPRESSOR_KEY,
    Capabilities,
    ClassId,
    DISK_GIB_KEY,
    EXEC_KEY,
    ExecMode,
    HostId,
    ImageDigestRef,
    ImageRefError,
    JobContainer,
    JobNetwork,
    OS_VERSION_KEY,
    Os,
    Platform,
    PlatformConflict,
    PortMap,
    Request,
    Requirements,
    RequirementsError,
    Resources,
    SWAP_BYTES_KEY,
    UnknownExecMode,
    UnknownOs,
    ZSWAP_KEY,
)

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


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


def _refusal(flat: List[String]) raises -> Optional[RequirementsError]:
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


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    if not opt:
        return False
    return opt.value() == want


def test_the_capability_keys_have_the_texts_hosts_and_requests_use() raises:
    assert_equal(String(DISK_GIB_KEY), "disk-gib")
    assert_equal(String(EXEC_KEY), "exec")
    assert_equal(String(OS_VERSION_KEY), "os_version")
    assert_equal(String(SWAP_BYTES_KEY), "swap-bytes")
    assert_equal(String(ZSWAP_KEY), "zswap")
    assert_equal(String(COMPRESSOR_KEY), "compressor")


def test_every_mode_and_system_writes_its_name() raises:
    assert_equal(ExecMode.Container.name(), "container")
    assert_equal(ExecMode.SandboxExec.name(), "sandbox-exec")
    assert_equal(String(ExecMode.Container), "container")
    assert_equal(String(ExecMode.SandboxExec), "sandbox-exec")
    assert_equal(Os.Linux.name(), "linux")
    assert_equal(Os.Macos.name(), "macos")
    assert_equal(String(Os.Linux), "linux")
    assert_equal(String(Os.Macos), "macos")
    assert_true(ExecMode.Container != ExecMode.SandboxExec)
    assert_true(Os.Linux != Os.Macos)


def test_a_mode_that_is_not_spelt_exactly_is_refused_with_its_text() raises:
    var bads: List[String] = [String(""), String("Container"), String("CONTAINER"), String("sandbox_exec"), String("sandbox")]
    for i in range(len(bads)):
        var refused = False
        try:
            _ = ExecMode.parse(bads[i])
        except err:
            refused = True
            assert_true(err == UnknownExecMode(bads[i]), bads[i])
            assert_equal(
                String(err),
                String("unknown execution mode ")
                + String('"')
                + bads[i]
                + String('"; known: container, sandbox-exec'),
            )
        assert_true(refused, bads[i])
    assert_true(ExecMode.parse("container") == ExecMode.Container)
    assert_true(ExecMode.parse("sandbox-exec") == ExecMode.SandboxExec)


def test_an_unknown_system_is_refused_with_its_text() raises:
    var refused = False
    try:
        _ = Os.parse("windows")
    except err:
        refused = True
        assert_equal(
            String(err),
            'unknown operating system "windows"; known: linux, macos',
        )
        assert_true(err != UnknownOs("linux"))
    assert_true(refused)
    assert_true(Os.parse("linux") == Os.Linux)
    assert_true(Os.parse("macos") == Os.Macos)


def test_every_image_refusal_says_what_is_wrong() raises:
    assert_equal(
        String(ImageRefError.NoDigest),
        "an image reference needs a digest: name@sha256:<64 hex digits>",
    )
    assert_equal(
        String(ImageRefError.BadDigest),
        "the digest must be sha256: followed by 64 lower case hex digits",
    )
    assert_equal(
        String(ImageRefError.BadName),
        "the image name must be non-empty printable ASCII without spaces",
    )
    assert_true(ImageRefError.NoDigest != ImageRefError.BadDigest)
    assert_true(ImageRefError.BadDigest != ImageRefError.BadName)


def _image_refusal(text: String) -> Optional[ImageRefError]:
    try:
        _ = ImageDigestRef.parse(text)
    except e:
        return Optional[ImageRefError](e.copy())
    return Optional[ImageRefError]()


def test_the_digest_is_judged_before_the_name() raises:
    # A reference that is bad in both parts is refused for its digest.
    assert_true(
        _holds(_image_refusal("my app@sha256:abcd"), ImageRefError.BadDigest)
    )
    assert_true(_holds(_image_refusal("@"), ImageRefError.BadDigest))
    assert_true(_holds(_image_refusal("app@"), ImageRefError.BadDigest))
    # The first `@` splits, so a second one is part of the digest.
    assert_true(
        _holds(
            _image_refusal(String("a@b@sha256:") + HEX), ImageRefError.BadDigest
        )
    )
    assert_true(_holds(_image_refusal(""), ImageRefError.NoDigest))
    # A non-ASCII name is not printable ASCII.
    assert_true(
        _holds(
            _image_refusal(String("é@sha256:") + HEX), ImageRefError.BadName
        )
    )
    assert_true(
        _holds(
            _image_refusal(String("a\tb@sha256:") + HEX), ImageRefError.BadName
        )
    )


def test_an_image_without_a_tag_keeps_its_name_and_digest_apart() raises:
    var image = ImageDigestRef.parse(String("app@sha256:") + HEX)
    assert_equal(String(image.name()), "app")
    assert_equal(String(image.digest()), String("sha256:") + HEX)
    var other = ImageDigestRef.parse(String("app:1@sha256:") + HEX)
    assert_true(image != other)
    assert_true(image == ImageDigestRef.parse(String("app@sha256:") + HEX))


def test_a_container_names_no_platform_and_keeps_its_command() raises:
    var image = ImageDigestRef.parse(String("app@sha256:") + HEX)
    var spec = JobContainer.new(image^, [String("run"), String("--fast"), String("x")])
    assert_true(spec.platform is None)
    assert_equal(len(spec.command), 3)
    assert_equal(spec.command[0], "run")
    assert_equal(spec.command[2], "x")
    assert_equal(len(spec.ports), 0)
    assert_true(spec.network == JobNetwork.None_)
    var copy = spec.copy()
    assert_true(copy == spec)


def test_every_requirements_error_says_what_is_wrong() raises:
    assert_equal(
        String(RequirementsError.BadDisk("lots")),
        'disk-gib must be a whole number of GiB below 2^34, not "lots"',
    )
    assert_equal(
        String(RequirementsError.BadExec("vm")),
        'exec must be container or sandbox-exec, not "vm"',
    )
    assert_equal(
        String(RequirementsError.BadIsaLevel("fast")),
        (
            "isa_level must be x86-64-v1 to x86-64-v4 or armv8.0-a to"
            ' armv8.4-a, not "fast"'
        ),
    )
    assert_equal(
        String(RequirementsError.BadOsVersion("new")),
        'os_version must be a whole major version number such as 26, not "new"',
    )
    var why = AccelError.BadVendor("NVIDIA")
    assert_equal(
        String(RequirementsError.BadAccelerator(why.copy())),
        String("accelerator: ") + String(why),
    )
    assert_equal(
        String(RequirementsError.CountWithoutModel()),
        "accelerator.model is required when accelerator.count is above zero",
    )
    assert_equal(
        String(RequirementsError.CountNotBooked(UInt32(4), UInt64(0))),
        "accelerator.count 4 is more than the 0 gpus the request books",
    )
    assert_equal(
        String(RequirementsError.CountNotBooked(UInt32(4294967295), UInt64(2))),
        "accelerator.count 4294967295 is more than the 2 gpus the request books",
    )


def test_each_requirements_error_is_its_own_variant() raises:
    assert_true(RequirementsError.BadDisk("x").is_bad_disk())
    assert_true(RequirementsError.BadExec("x").is_bad_exec())
    assert_true(RequirementsError.BadIsaLevel("x").is_bad_isa_level())
    assert_true(RequirementsError.BadOsVersion("x").is_bad_os_version())
    assert_true(
        RequirementsError.BadAccelerator(AccelError.BadModel("x")).is_bad_accelerator()
    )
    assert_true(RequirementsError.CountWithoutModel().is_count_without_model())
    assert_true(
        RequirementsError.CountNotBooked(UInt32(1), UInt64(0)).is_count_not_booked()
    )
    assert_false(RequirementsError.BadDisk("x").is_bad_exec())
    assert_true(RequirementsError.BadDisk("x") != RequirementsError.BadDisk("y"))
    assert_true(RequirementsError.BadDisk("x") != RequirementsError.BadExec("x"))
    assert_true(
        RequirementsError.CountNotBooked(UInt32(1), UInt64(0))
        != RequirementsError.CountNotBooked(UInt32(1), UInt64(1))
    )
    assert_true(
        RequirementsError.CountNotBooked(UInt32(1), UInt64(0))
        != RequirementsError.CountNotBooked(UInt32(2), UInt64(0))
    )


def test_a_platform_conflict_says_which_part_differs() raises:
    assert_equal(
        String(PlatformConflict(os_or_arch="arch")),
        "the request asks for another arch than the job's image is built for",
    )
    assert_true(
        PlatformConflict(os_or_arch="os") != PlatformConflict(os_or_arch="arch")
    )


def test_the_arch_is_the_conflict_when_only_the_arch_differs() raises:
    var base = Requirements.from_request(
        _request(["os", "macos", "arch", "x86_64"])
    )
    var refused = False
    try:
        _ = base.with_image_platform(Os.Macos, Arch.Arm64)
    except conflict:
        refused = True
        assert_equal(conflict.os_or_arch, "arch")
    assert_true(refused)
    var joined = Requirements.from_request(
        _request(["os", "macos", "arch", "arm64"])
    ).with_image_platform(Os.Macos, Arch.Arm64)
    assert_true(_holds(joined.os, String("macos")))
    assert_true(_holds(joined.arch, String("arm64")))


def test_the_first_bad_field_is_the_one_named() raises:
    # Read in the order disk, mode, ISA level, major version, accelerator.
    _expect_refusal(
        [
            DISK_GIB_KEY, "x", EXEC_KEY, "x", "isa_level", "x",
            OS_VERSION_KEY, "x", "accelerator.vendor", "NVIDIA",
        ],
        RequirementsError.BadDisk("x"),
    )
    _expect_refusal(
        [
            EXEC_KEY, "x", "isa_level", "x", OS_VERSION_KEY, "x",
            "accelerator.vendor", "NVIDIA",
        ],
        RequirementsError.BadExec("x"),
    )
    _expect_refusal(
        [
            "isa_level", "x", OS_VERSION_KEY, "x",
            "accelerator.vendor", "NVIDIA",
        ],
        RequirementsError.BadIsaLevel("x"),
    )
    _expect_refusal(
        [OS_VERSION_KEY, "x", "accelerator.vendor", "NVIDIA"],
        RequirementsError.BadOsVersion("x"),
    )
    _expect_refusal(
        ["accelerator.vendor", "NVIDIA"],
        RequirementsError.BadAccelerator(AccelError.BadVendor("NVIDIA")),
    )


def test_a_major_version_is_a_u32() raises:
    var top = Requirements.try_from_request(
        _request([OS_VERSION_KEY, "4294967295"])
    )
    assert_true(_holds(top.os_version, UInt32(4294967295)))
    var zero = Requirements.try_from_request(_request([OS_VERSION_KEY, "0"]))
    assert_true(_holds(zero.os_version, UInt32(0)))
    _expect_refusal(
        [OS_VERSION_KEY, "4294967296"],
        RequirementsError.BadOsVersion("4294967296"),
    )
    _expect_refusal([OS_VERSION_KEY, " 26"], RequirementsError.BadOsVersion(" 26"))


def test_a_disk_text_is_a_plain_whole_number() raises:
    var padded = Requirements.try_from_request(_request([DISK_GIB_KEY, "007"]))
    assert_true(_holds(padded.disk_bytes, UInt64(7) << 30))
    _expect_refusal([DISK_GIB_KEY, " 1"], RequirementsError.BadDisk(" 1"))
    _expect_refusal([DISK_GIB_KEY, "1 "], RequirementsError.BadDisk("1 "))
    _expect_refusal(
        [DISK_GIB_KEY, "18446744073709551616"],
        RequirementsError.BadDisk("18446744073709551616"),
    )


def test_a_request_reads_no_network_ports_or_mounts() raises:
    var strict = Requirements.try_from_request(
        _request([DISK_GIB_KEY, "1", EXEC_KEY, "container"])
    )
    var lenient = Requirements.from_request(_request([DISK_GIB_KEY, "x"]))
    assert_true(strict.network == JobNetwork.None_)
    assert_true(lenient.network == JobNetwork.None_)
    assert_equal(len(strict.host_ports), 0)
    assert_equal(len(lenient.host_ports), 0)
    assert_false(strict.layered_rootfs)
    assert_false(lenient.layered_rootfs)
    assert_false(strict.vm_mounts)
    assert_false(lenient.vm_mounts)
    assert_equal(len(strict.mount_providers), 0)
    assert_equal(len(lenient.mount_providers), 0)


def test_the_lenient_read_of_a_bad_accelerator_keeps_the_platform() raises:
    var lenient = Requirements.from_request(
        _request(
            [
                "os", "linux", "arch", "aarch64", DISK_GIB_KEY, "40",
                "accelerator.count", "many",
            ]
        )
    )
    assert_true(_holds(lenient.os, String("linux")))
    assert_true(_holds(lenient.arch, String("arm64")))
    assert_true(lenient.disk_bytes is None)
    assert_true(lenient.accelerator is not None)
    assert_equal(lenient.accelerator.value().count, UInt32(1))


def test_a_request_with_no_gpu_and_a_count_of_zero_needs_no_accelerator() raises:
    var asked = _request(["accelerator.count", "0"])
    asked.resources = Resources.new(1000, 1, 0, Optional[String]())
    var read = Requirements.try_from_request(asked)
    assert_true(read.accelerator is not None)
    assert_equal(read.accelerator.value().count, UInt32(0))
    assert_true(read.accelerator.value().model is None)
    assert_true(Requirements.from_request(asked).accelerator is not None)


def test_modes_and_systems_are_ordered_by_declaration() raises:
    assert_true(ExecMode.Container < ExecMode.SandboxExec)
    assert_true(ExecMode.Container <= ExecMode.SandboxExec)
    assert_true(ExecMode.SandboxExec > ExecMode.Container)
    assert_true(ExecMode.SandboxExec >= ExecMode.Container)
    assert_false(ExecMode.SandboxExec < ExecMode.Container)
    assert_true(ExecMode.Container <= ExecMode.Container)
    assert_true(Os.Linux < Os.Macos)
    assert_true(Os.Linux <= Os.Macos)
    assert_true(Os.Macos > Os.Linux)
    assert_true(Os.Macos >= Os.Linux)
    assert_false(Os.Macos < Os.Linux)
    assert_true(Os.Macos >= Os.Macos)
    assert_true(UnknownExecMode("a") != UnknownExecMode("b"))
    assert_true(UnknownExecMode("a") == UnknownExecMode("a"))


def test_a_plus_sign_is_read_as_rust_reads_it() raises:
    var plus = Requirements.try_from_request(_request([OS_VERSION_KEY, "+26"]))
    assert_true(_holds(plus.os_version, UInt32(26)))
    var disk = Requirements.try_from_request(_request([DISK_GIB_KEY, "+2"]))
    assert_true(_holds(disk.disk_bytes, UInt64(2) << 30))
    _expect_refusal([OS_VERSION_KEY, "+"], RequirementsError.BadOsVersion("+"))
    _expect_refusal([DISK_GIB_KEY, "++1"], RequirementsError.BadDisk("++1"))


def test_a_requirement_error_is_equal_to_the_same_variant_and_payload() raises:
    var why = AccelError.BadModel("x")
    assert_true(
        RequirementsError.BadAccelerator(why.copy())
        == RequirementsError.BadAccelerator(why.copy())
    )
    assert_true(
        RequirementsError.BadAccelerator(why.copy())
        != RequirementsError.BadAccelerator(AccelError.BadModel("y"))
    )
    assert_true(
        RequirementsError.CountWithoutModel() == RequirementsError.CountWithoutModel()
    )
    assert_true(
        RequirementsError.CountNotBooked(UInt32(1), UInt64(2))
        == RequirementsError.CountNotBooked(UInt32(1), UInt64(2))
    )
    assert_true(
        RequirementsError.BadDisk("x") == RequirementsError.BadDisk("x")
    )


def _container(command: List[String]) raises -> JobContainer:
    var image = ImageDigestRef.parse(String("app@sha256:") + HEX)
    return JobContainer.new(image^, command.copy())


def test_containers_differ_by_each_field() raises:
    var base = _container(["run"])
    assert_true(base == _container(["run"]))
    assert_true(base != _container(["run", "x"]))
    assert_true(base != _container(["walk"]))
    var named = base.copy()
    named.platform = Optional[Platform](Platform(os=Os.Linux, arch=Arch.X86_64))
    assert_true(named != base)
    var same = named.copy()
    assert_true(same == named)
    same.platform = Optional[Platform](Platform(os=Os.Macos, arch=Arch.X86_64))
    assert_true(same != named)
    same.platform = Optional[Platform](Platform(os=Os.Linux, arch=Arch.Arm64))
    assert_true(same != named)
    var other = _container(["run"])
    other.ports = [PortMap(host=UInt16(1), container=UInt16(2))]
    assert_true(other != base)
    other.network = JobNetwork.Open
    assert_true(other != base)
    var other_image = JobContainer.new(
        ImageDigestRef.parse(String("other@sha256:") + HEX), [String("run")]
    )
    assert_true(other_image != base)


def test_requirements_differ_by_each_field() raises:
    var base = Requirements.from_request(_request(List[String]()))
    assert_true(base == base.copy())
    var bytes = base.copy()
    bytes.disk_bytes = Optional[UInt64](UInt64(1))
    assert_true(bytes != base)
    var ports = base.copy()
    ports.host_ports = [UInt16(80)]
    assert_true(ports != base)
    var layered = base.copy()
    layered.layered_rootfs = True
    assert_true(layered != base)
    var vm = base.copy()
    vm.vm_mounts = True
    assert_true(vm != base)
    var providers = base.copy()
    providers.mount_providers = [String("a")]
    assert_true(providers != base)
    var network = base.copy()
    network.network = JobNetwork.Open
    assert_true(network != base)
    var resources = base.copy()
    resources.resources = Resources.new(1, 1, 0, Optional[String]())
    assert_true(resources != base)


def main() raises:
    test_the_capability_keys_have_the_texts_hosts_and_requests_use()
    test_every_mode_and_system_writes_its_name()
    test_a_mode_that_is_not_spelt_exactly_is_refused_with_its_text()
    test_an_unknown_system_is_refused_with_its_text()
    test_every_image_refusal_says_what_is_wrong()
    test_the_digest_is_judged_before_the_name()
    test_an_image_without_a_tag_keeps_its_name_and_digest_apart()
    test_a_container_names_no_platform_and_keeps_its_command()
    test_every_requirements_error_says_what_is_wrong()
    test_each_requirements_error_is_its_own_variant()
    test_a_platform_conflict_says_which_part_differs()
    test_the_arch_is_the_conflict_when_only_the_arch_differs()
    test_the_first_bad_field_is_the_one_named()
    test_a_major_version_is_a_u32()
    test_a_disk_text_is_a_plain_whole_number()
    test_a_request_reads_no_network_ports_or_mounts()
    test_the_lenient_read_of_a_bad_accelerator_keeps_the_platform()
    test_a_request_with_no_gpu_and_a_count_of_zero_needs_no_accelerator()
    test_modes_and_systems_are_ordered_by_declaration()
    test_a_plus_sign_is_read_as_rust_reads_it()
    test_a_requirement_error_is_equal_to_the_same_variant_and_payload()
    test_containers_differ_by_each_field()
    test_requirements_differ_by_each_field()
    print("test_job_edges: PASS")
