# =============================================================================
# test_platform.mojo: what a platform of machine providers could ever run, in the
# platform's terms.
#
# New tests for `caps_of` of crates/js-lease-server/src/platform.rs and for the
# union the `default` platform answers as its capabilities (the Rust crate tests
# them through `DefaultPlatform` in tests/server/platform_default.rs, which waits
# for the admission step J29, so this port holds the capability half alone).
#
# Catches: an operating system or architecture outside the vocabulary that is
# kept (a host no job could name), or one that stops the others being read, an
# accelerator model that changes its spelling on the way, a whole-host flag that
# is lost, a union that keeps only the first provider's sets or loses the flag of
# a later one, and the capabilities of a pool with no provider that are not empty.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import ProviderCaps
from js_platform import MemberSet, PlatformCaps
from js_scaler_shell.platform import caps_of, union_caps
from js_types import Arch, Model, Os


def _models(*names: String) raises -> List[Model]:
    var out = List[Model]()
    for name in names:
        out.append(Model.parse(name))
    return out^


def _texts(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _accelerators(*names: String) -> MemberSet[String]:
    var out = MemberSet[String]()
    for name in names:
        _ = out.insert(name.copy())
    return out^


def test_an_unknown_os_or_arch_is_left_out() raises:
    """(new) An operating system or architecture that is not one of the
    vocabulary's is left out of the platform's capabilities and the others are
    kept; `aarch64` is read as `arm64`."""
    var caps = ProviderCaps.new(
        _texts("linux", "plan9", "macos"),
        _texts("x86_64", "riscv", "aarch64"),
        List[Model](),
        False,
        False,
    )
    var made = caps_of(caps)
    var os = MemberSet[Os]()
    _ = os.insert(Os.Linux)
    _ = os.insert(Os.Macos)
    var arch = MemberSet[Arch]()
    _ = arch.insert(Arch.X86_64)
    _ = arch.insert(Arch.Arm64)
    assert_true(made.os == os)
    assert_true(made.arch == arch)
    assert_true(made.accelerators.is_empty())
    assert_false(made.whole_host)

    var nothing = caps_of(ProviderCaps())
    assert_true(nothing == PlatformCaps())


def test_accelerators_are_their_text_and_whole_host_carries_over() raises:
    """(new) The accelerator models are carried as their text, once each, and the
    whole-host flag of the provider is the platform's; the provider's host-ports
    flag, which the platform has no term for, changes nothing."""
    var caps = ProviderCaps.new(
        _texts("linux"),
        _texts("x86_64"),
        _models("nvidia-a100", "nvidia-a10", "nvidia-a100"),
        True,
        True,
    )
    var made = caps_of(caps)
    assert_true(made.accelerators == _accelerators("nvidia-a10", "nvidia-a100"))
    assert_true(made.whole_host)

    var without = caps_of(
        ProviderCaps.new(_texts("linux"), _texts("x86_64"), List[Model](), False, True)
    )
    assert_false(without.whole_host)
    assert_true(without.accelerators.is_empty())


def test_the_union_over_providers() raises:
    """(new) The platform's capabilities are the union over its providers: the
    sets of every provider, and a whole host when any provider offers one; no
    provider is none."""
    var first = ProviderCaps.new(
        _texts("linux"), _texts("x86_64"), _models("nvidia-a10"), False, False
    )
    var second = ProviderCaps.new(
        _texts("linux", "macos"),
        _texts("arm64"),
        _models("nvidia-a100"),
        True,
        False,
    )
    var providers = List[ProviderCaps]()
    providers.append(first.copy())
    providers.append(second.copy())
    var all = union_caps(providers)
    var os = MemberSet[Os]()
    _ = os.insert(Os.Linux)
    _ = os.insert(Os.Macos)
    var arch = MemberSet[Arch]()
    _ = arch.insert(Arch.X86_64)
    _ = arch.insert(Arch.Arm64)
    assert_true(all.os == os)
    assert_true(all.arch == arch)
    assert_true(all.accelerators == _accelerators("nvidia-a10", "nvidia-a100"))
    assert_true(all.whole_host)

    var one = List[ProviderCaps]()
    one.append(first.copy())
    var alone = union_caps(one)
    assert_true(alone == caps_of(first))
    assert_false(alone.whole_host)

    assert_true(union_caps(List[ProviderCaps]()) == PlatformCaps())


def main() raises:
    test_an_unknown_os_or_arch_is_left_out()
    print("test_an_unknown_os_or_arch_is_left_out: PASS")
    test_accelerators_are_their_text_and_whole_host_carries_over()
    print("test_accelerators_are_their_text_and_whole_host_carries_over: PASS")
    test_the_union_over_providers()
    print("test_the_union_over_providers: PASS")
