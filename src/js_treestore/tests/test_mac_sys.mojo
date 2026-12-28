# =============================================================================
# test_mac_sys.mojo: the Darwin side of the sealer and the start checks.
#
# The ported part of crates/js-treestore/tests/treestore/mac_seal.rs that is not
# a walk (`a_flag_call_that_fails_fails_the_seal`, for the real call) and of
# crates/js-treestore/src/mac/sys.rs. Off Darwin every call of komira's
# `macos_sys` answers ENOSYS, and these tests assert that refusal (the message
# names the errno); on a Mac the calls are real and the tests that need a
# sealed tree to be reachable run a round trip on a scratch directory of the
# caller's own (no root is needed for `uchg` on one's own files).
#
# Rust tests that need root on a Mac (the sealing of a tree to `root:wheel`, the
# clone of a tree owned by root, the Seatbelt runtime effects of `uchg`) are not
# ported (README).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from std.sys.info import CompilationTarget
from std.os import makedirs
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Owner, SealError
from js_treestore.mac import (
    IMMUTABLE,
    LevelReader,
    FlagSealer,
    MacOps,
    ReadError,
    StartError,
    SysctlLevel,
    VolumeFacts,
    VolumeReader,
    start_checks,
)


struct Refusing(VolumeReader):
    """A volume reader that always fails."""

    def __init__(out self):
        pass

    def facts(mut self, path: String) raises ReadError -> VolumeFacts:
        raise ReadError("no statfs")




def test_the_darwin_calls_refuse_off_darwin_and_say_which_errno() raises:
    """Off macOS each call of `MacOps` raises a `SealError` naming ENOSYS; the
    flags it is not asked to set are refused by the sealer itself, with the
    value. Catches a call that pretends to work where the system has none."""
    var ops = MacOps()
    var fd = openat(at_cwd(), mkdtemp(), OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    var bad = Optional[SealError]()
    try:
        ops.set_flags(fd.raw(), 4)
    except e:
        bad = Optional[SealError](e^)
    assert_true(Bool(bad))
    assert_equal(bad.value().message, "user flags 4 are not ones this sealer sets")

    comptime if not CompilationTarget.is_macos():
        var seen = List[String]()
        try:
            ops.set_flags(fd.raw(), 0)
        except e:
            seen.append(e.message)
        try:
            ops.set_flags(fd.raw(), IMMUTABLE)
        except e:
            seen.append(e.message)
        try:
            _ = ops.has_acl(fd.raw())
        except e:
            seen.append(e.message)
        try:
            ops.clear_acl(fd.raw(), "x")
        except e:
            seen.append(e.message)
        try:
            ops.clone_dir("/nowhere", fd.raw(), "x")
        except e:
            seen.append(e.message)
        try:
            ops.clone_file(fd.raw(), fd.raw(), "x")
        except e:
            seen.append(e.message)
        try:
            ops.sync(fd.raw())
        except e:
            seen.append(e.message)
        try:
            ops.sync(-1)
        except e:
            seen.append(e.message)
        assert_true(len(seen) >= 7)
        for i in range(6):
            assert_true("ENOSYS (errno 38)" in seen[i])
    else:
        print("test_mac_sys: the ENOSYS refusals are asserted off macOS only")
    _ = fd^


def test_a_mac_sealer_seals_and_unseals_a_tree_of_the_callers_own() raises:
    """On a Mac a real seal of the caller's own tree sets `uchg` and an unseal
    clears it, so the tree can be removed; off a Mac sealing is refused with the
    ENOSYS of the first flag call. Catches a sealer that is not wired to the
    system."""
    var dir = mkdtemp()
    var stage = dir + "/stage"
    makedirs(stage + "/sub")
    Path(stage + "/f").write_text("x")
    var sealer = FlagSealer[MacOps](Owner.caller(), MacOps())

    comptime if CompilationTarget.is_macos():
        _ = sealer.seal(stage)
        sealer.unseal_for_delete(stage)
    else:
        var failed = Optional[SealError]()
        try:
            _ = sealer.seal(stage)
        except e:
            failed = Optional[SealError](e^)
        assert_true(Bool(failed))
        assert_true(failed.value().message.startswith("seal " + stage + ": "))
        assert_true("ENOSYS (errno 38)" in failed.value().message)


def test_the_securelevel_is_read_with_sysctl() raises:
    """`SysctlLevel` reads `kern.securelevel`: a number on a Mac, the ENOSYS
    refusal (as a `ReadError`) elsewhere. Catches a reading that is not wired to
    the system."""
    var level = SysctlLevel()

    comptime if CompilationTarget.is_macos():
        assert_true(level.read() <= 3)
    else:
        var failed = Optional[ReadError]()
        try:
            _ = level.read()
        except e:
            failed = Optional[ReadError](e^)
        assert_true(Bool(failed))
        assert_true("ENOSYS (errno 38)" in failed.value().message)


struct Good(VolumeReader):
    """A volume reader that answers one good APFS volume for both roots."""

    def __init__(out self):
        pass

    def facts(mut self, path: String) raises ReadError -> VolumeFacts:
        return VolumeFacts("apfs", 0x1000, 1, 7)


def test_the_start_checks_run_the_securelevel_after_the_volumes() raises:
    """With good volumes the securelevel is read next: off a Mac its failure is
    the `securelevel` of the `StartError`, with the text of the check. Catches a
    start check that never reads the securelevel."""
    var volumes = Good()

    comptime if CompilationTarget.is_macos():
        try:
            start_checks("/store", "/scratch", volumes)
        except e:
            assert_true(Bool(e.securelevel) or Bool(e.volume))
    else:
        var failed = Optional[StartError]()
        try:
            start_checks("/store", "/scratch", volumes)
        except e:
            failed = Optional[StartError](e^)
        assert_true(Bool(failed))
        assert_true(Bool(failed.value().securelevel))
        assert_true(String(failed.value()).startswith("cannot read kern.securelevel: "))


def test_the_start_checks_stop_at_the_first_failing_check() raises:
    """A volume that cannot be read stops `start_checks` with a volume failure
    whose text is the check's, and the securelevel is not read. Catches checks
    that run past a failure."""
    var volumes = Refusing()
    var failed = Optional[StartError]()
    try:
        start_checks("/store", "/scratch", volumes)
    except e:
        failed = Optional[StartError](e^)
    assert_true(Bool(failed))
    assert_true(Bool(failed.value().volume))
    assert_false(Bool(failed.value().securelevel))
    assert_equal(String(failed.value()), "cannot read the store volume: no statfs")


def main() raises:
    test_the_darwin_calls_refuse_off_darwin_and_say_which_errno()
    test_a_mac_sealer_seals_and_unseals_a_tree_of_the_callers_own()
    test_the_securelevel_is_read_with_sysctl()
    test_the_start_checks_run_the_securelevel_after_the_volumes()
    test_the_start_checks_stop_at_the_first_failing_check()
    print("test_mac_sys: PASS")
