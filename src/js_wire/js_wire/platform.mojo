# =============================================================================
# platform.mojo: the platform a start names for its image, against the
# platform the image says it is built for: `ImagePlatform` and
# `check_platform`.
#
# The port of crates/js-agent-wire/src/platform.rs.
#
# A digest pins one platform's manifest, so a start that names its image also
# names the `os` and `arch` of that manifest (`JobSpec.os`, `JobSpec.arch`).
# Whoever reads the image's config (the agent, when it pulls) holds the two
# against what the config says before it runs anything.
#
# `ImagePlatform` is `Equatable` (Rust derives `PartialEq`; its tests compare
# values).
# =============================================================================

from js_types import Arch, Os

from .command import JobSpec
from .error import Rule, ValidationError
from .refusal import PLATFORM_MISMATCH


@fieldwise_init
struct ImagePlatform(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The platform an image's config says it is built for, in the closed set
    a start names it by."""

    # The operating system.
    var os: Os
    # The CPU architecture.
    var arch: Arch

    @staticmethod
    def from_oci(os: String, architecture: String) raises ValidationError -> Self:
        """The platform of an image config's `os` and `architecture`, spelt as
        the OCI image specification spells them: `linux` or `darwin` (read as
        `Os.Macos`), and `amd64` (read as `Arch.X86_64`) or `arm64`. The names
        are compared exactly, with case. Anything else is refused with
        `PLATFORM_MISMATCH` naming `image.os` or `image.architecture`: a job
        never runs on an image whose platform no start can name."""
        var parsed_os = Os.Linux
        if os == "linux":
            parsed_os = Os.Linux
        elif os == "darwin":
            parsed_os = Os.Macos
        else:
            raise ValidationError("image.os", Rule.OutOfRange, PLATFORM_MISMATCH)
        var parsed_arch = Arch.X86_64
        if architecture == "amd64":
            parsed_arch = Arch.X86_64
        elif architecture == "arm64":
            parsed_arch = Arch.Arm64
        else:
            raise ValidationError("image.architecture", Rule.OutOfRange, PLATFORM_MISMATCH)
        return Self(parsed_os, parsed_arch)

    def __eq__(self, other: Self) -> Bool:
        return self.os == other.os and self.arch == other.arch

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_platform(job: JobSpec, image: ImagePlatform) raises ValidationError:
    """Checks that the platform `job` names is the one its image is built for.
    A start that names neither passes, and so does each one it leaves out; one
    it names must be equal. A mismatch is refused with `PLATFORM_MISMATCH`
    naming `os` or `arch` (`os` first)."""
    if job.os and job.os.value() != image.os:
        raise ValidationError("os", Rule.Inconsistent, PLATFORM_MISMATCH)
    if job.arch and job.arch.value() != image.arch:
        raise ValidationError("arch", Rule.Inconsistent, PLATFORM_MISMATCH)
