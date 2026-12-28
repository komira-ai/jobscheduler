# =============================================================================
# test_platform.mojo: the platform a start names for its image against the
# platform the image's config says it is built for (`ImagePlatform`,
# `check_platform`).
#
# The port of os_and_arch_must_match_the_image_platform of
# crates/js-agent-wire/tests/one_job.rs.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import Arch, Os, TextMap
from js_wire.command import JobSpec
from js_wire.error import Rule, ValidationError
from js_wire.platform import ImagePlatform, check_platform
from js_wire.refusal import PLATFORM_MISMATCH
from js_wire.vocab import Limits


def _spec(os: Optional[Os], arch: Optional[Arch]) -> JobSpec:
    var j = JobSpec("run-1", "1-1", Limits(1000, 1024, None, None, 1000), image="a")
    j.os = os
    j.arch = arch
    return j^


def _platform_fault(job: JobSpec, image: ImagePlatform) -> Optional[ValidationError]:
    try:
        check_platform(job, image)
    except e:
        return Optional[ValidationError](e)
    return None


def _oci_fault(os: String, architecture: String) -> Optional[ValidationError]:
    try:
        _ = ImagePlatform.from_oci(os, architecture)
    except e:
        return Optional[ValidationError](e)
    return None


def _mismatch(f: Optional[ValidationError], field: StaticString) raises:
    assert_true(Bool(f))
    assert_equal(String(f.value().field), String(field))
    assert_true(f.value().rule == Rule.Inconsistent)
    assert_equal(String(f.value().code), String(PLATFORM_MISMATCH))


def test_an_image_config_names_its_platform_in_the_oci_closed_set() raises:
    """`linux`/`amd64` is Linux on x86_64 and `darwin`/`arm64` is macOS on
    arm64; two platforms equal themselves and differ from the others."""
    var linux = ImagePlatform.from_oci("linux", "amd64")
    assert_true(linux == ImagePlatform(Os.Linux, Arch.X86_64))
    var mac = ImagePlatform.from_oci("darwin", "arm64")
    assert_true(mac == ImagePlatform(Os.Macos, Arch.Arm64))
    assert_true(linux != mac)


def test_an_image_platform_outside_the_closed_set_is_refused() raises:
    """An image platform outside the closed set, compared exactly with case,
    is refused `platform-mismatch` naming the image's field."""
    var os_cases: List[String] = ["windows", "Linux", "macos", ""]
    for os in os_cases:
        var f = _oci_fault(os, "arm64")
        assert_true(Bool(f))
        assert_equal(String(f.value().field), "image.os")
        assert_true(f.value().rule == Rule.OutOfRange)
        assert_equal(String(f.value().code), String(PLATFORM_MISMATCH))
    var arch_cases: List[String] = ["x86_64", "aarch64", "AMD64", "riscv64"]
    for architecture in arch_cases:
        var g = _oci_fault("linux", architecture)
        assert_true(Bool(g))
        assert_equal(String(g.value().field), "image.architecture")
        assert_true(g.value().rule == Rule.OutOfRange)
        assert_equal(String(g.value().code), String(PLATFORM_MISMATCH))


def test_os_and_arch_must_match_the_image_platform() raises:
    """A start that names the image's platform passes; each single-field
    mismatch is refused `platform-mismatch` naming the field, `os` first when
    both differ; a field the start leaves out is not held, and one it names is
    held."""
    var linux = ImagePlatform(Os.Linux, Arch.X86_64)
    var mac = ImagePlatform(Os.Macos, Arch.Arm64)
    assert_true(not Bool(_platform_fault(_spec(Os.Linux, Arch.X86_64), linux)))
    assert_true(not Bool(_platform_fault(_spec(Os.Macos, Arch.Arm64), mac)))
    _mismatch(_platform_fault(_spec(Os.Macos, Arch.X86_64), linux), "os")
    _mismatch(_platform_fault(_spec(Os.Linux, Arch.Arm64), linux), "arch")
    _mismatch(_platform_fault(_spec(Os.Linux, Arch.Arm64), mac), "os")
    _mismatch(_platform_fault(_spec(Os.Macos, Arch.X86_64), mac), "arch")
    _mismatch(_platform_fault(_spec(Os.Macos, Arch.Arm64), linux), "os")
    assert_true(not Bool(_platform_fault(_spec(None, None), linux)))
    assert_true(not Bool(_platform_fault(_spec(None, None), mac)))
    var linux_arm = ImagePlatform(Os.Linux, Arch.Arm64)
    assert_true(not Bool(_platform_fault(_spec(Os.Linux, None), linux_arm)))
    assert_true(not Bool(_platform_fault(_spec(None, Arch.Arm64), mac)))
    _mismatch(_platform_fault(_spec(Os.Linux, None), mac), "os")
    _mismatch(_platform_fault(_spec(None, Arch.Arm64), linux), "arch")


def main() raises:
    test_an_image_config_names_its_platform_in_the_oci_closed_set()
    test_an_image_platform_outside_the_closed_set_is_refused()
    test_os_and_arch_must_match_the_image_platform()
    print("test_platform: PASS")
