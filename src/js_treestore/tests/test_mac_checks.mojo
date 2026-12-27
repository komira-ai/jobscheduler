# =============================================================================
# test_mac_checks.mojo: the store volume checks and the securelevel check, over
# injected readings, so that they run on every platform.
#
# The ported tests of crates/js-treestore/tests/treestore/mac_checks.rs, in its
# order:
#   an_apfs_volume_that_honours_ownership_holding_both_roots_is_accepted,
#   a_volume_that_ignores_ownership_is_refused,
#   a_noexec_volume_is_refused,
#   a_volume_that_is_not_apfs_is_refused_and_named,
#   a_scratch_root_on_another_volume_is_refused,
#   volumes_with_the_same_first_half_of_the_id_but_another_second_half_differ,
#   a_volume_that_cannot_be_read_is_an_error_naming_which,
#   the_default_macos_securelevel_and_zero_are_accepted,
#   a_securelevel_above_zero_is_refused,
#   an_unreadable_securelevel_is_refused.
#
# Differences from the Rust tests: the readings are values that implement
# `VolumeReader` and `LevelReader`, where Rust passes closures; the refusals are
# checked by their kind and their full message.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_treestore.mac import (
    MNT_IGNORE_OWNERSHIP,
    MNT_NOEXEC,
    LevelReader,
    ReadError,
    SecurelevelError,
    VolumeError,
    VolumeFacts,
    VolumeReader,
    check_securelevel,
    check_volumes,
)

comptime MNT_LOCAL: UInt32 = 0x1000


def _apfs(flags: UInt32, fsid: Int32) -> VolumeFacts:
    return VolumeFacts("apfs", flags, fsid, 7)


struct Volumes(VolumeReader):
    """Answers `/store` and `/scratch` with given facts, or fails."""

    var store: Optional[VolumeFacts]
    var scratch: Optional[VolumeFacts]

    def __init__(out self, store: Optional[VolumeFacts], scratch: Optional[VolumeFacts]):
        self.store = store.copy()
        self.scratch = scratch.copy()

    def facts(mut self, path: String) raises ReadError -> VolumeFacts:
        var answer = self.store.copy() if path == "/store" else self.scratch.copy()
        if not answer:
            raise ReadError("no statfs")
        return answer.value().copy()


struct Level(LevelReader):
    """Answers a securelevel, or fails."""

    var level: Optional[Int64]

    def __init__(out self, level: Optional[Int64]):
        self.level = level

    def read(mut self) raises ReadError -> Int64:
        if not self.level:
            raise ReadError("no sysctl")
        return self.level.value()


def _check(store: VolumeFacts, scratch: VolumeFacts) -> Optional[VolumeError]:
    var volumes = Volumes(Optional[VolumeFacts](store.copy()), Optional[VolumeFacts](scratch.copy()))
    try:
        check_volumes("/store", "/scratch", volumes)
        return None
    except e:
        return Optional[VolumeError](e^)


def _refused(found: Optional[VolumeError]) raises -> VolumeError:
    if not found:
        raise Error("expected a refusal, the check passed")
    return found.value().copy()


def test_an_apfs_volume_that_honours_ownership_holding_both_roots_is_accepted() raises:
    """Two roots on one APFS volume, mounted with ownership, pass. Catches a
    check that refuses a good volume."""
    assert_true(not _check(_apfs(MNT_LOCAL, 1), _apfs(MNT_LOCAL, 1)))


def test_a_volume_that_ignores_ownership_is_refused() raises:
    """A store volume mounted ignoring ownership is refused, naming the store.
    Catches a store on a volume where root-owned sealing means nothing."""
    var error = _refused(_check(_apfs(MNT_LOCAL | MNT_IGNORE_OWNERSHIP, 1), _apfs(MNT_LOCAL, 1)))
    assert_true(error.kind == VolumeError.IGNORES_OWNERSHIP)
    assert_equal(String(error), "store volume is mounted ignoring ownership")


def test_a_noexec_volume_is_refused() raises:
    """A store volume mounted noexec is refused, naming the store. Catches a
    store on a volume where its programs cannot run."""
    var error = _refused(_check(_apfs(MNT_LOCAL | MNT_NOEXEC, 1), _apfs(MNT_LOCAL, 1)))
    assert_true(error.kind == VolumeError.NO_EXEC)
    assert_equal(String(error), "store volume is mounted noexec")


def test_a_volume_that_is_not_apfs_is_refused_and_named() raises:
    """A store volume of another type is refused and its type is named. Catches
    a store on a file system without clones."""
    var hfs = VolumeFacts("hfs", MNT_LOCAL, 1, 7)
    var error = _refused(_check(hfs, _apfs(MNT_LOCAL, 1)))
    assert_true(error.kind == VolumeError.NOT_APFS)
    assert_equal(error.what, "store")
    assert_equal(error.fs_type, "hfs")
    assert_equal(String(error), "store volume is hfs, not apfs")


def test_a_scratch_root_on_another_volume_is_refused() raises:
    """A scratch root with another volume id is refused. Catches clones that
    cannot be made because the roots are on two volumes."""
    var error = _refused(_check(_apfs(MNT_LOCAL, 1), _apfs(MNT_LOCAL, 2)))
    assert_true(error.kind == VolumeError.DIFFERENT_VOLUMES)
    assert_equal(String(error), "the store and the scratch root are on different volumes")


def test_volumes_with_the_same_first_half_of_the_id_but_another_second_half_differ() raises:
    """Ids that agree in their first half and not in their second are two
    volumes. Catches an id compared by its first half only."""
    var other = VolumeFacts("apfs", MNT_LOCAL, 1, 8)
    var error = _refused(_check(_apfs(MNT_LOCAL, 1), other))
    assert_true(error.kind == VolumeError.DIFFERENT_VOLUMES)


def test_a_volume_that_cannot_be_read_is_an_error_naming_which() raises:
    """A store that cannot be read, and a scratch root that cannot, are each a
    `READ` refusal naming the volume and the reason. Catches a reading error
    taken for a pass."""
    var volumes = Volumes(Optional[VolumeFacts](), Optional[VolumeFacts]())
    var failed = Optional[VolumeError]()
    try:
        check_volumes("/store", "/scratch", volumes)
    except e:
        failed = Optional[VolumeError](e^)
    var store = _refused(failed)
    assert_true(store.kind == VolumeError.READ)
    assert_equal(String(store), "cannot read the store volume: no statfs")
    var volumes2 = Volumes(Optional[VolumeFacts](_apfs(MNT_LOCAL, 1)), Optional[VolumeFacts]())
    failed = Optional[VolumeError]()
    try:
        check_volumes("/store", "/scratch", volumes2)
    except e:
        failed = Optional[VolumeError](e^)
    var scratch = _refused(failed)
    assert_equal(String(scratch), "cannot read the scratch volume: no statfs")


def _level_failure(level: Optional[Int64]) -> Optional[SecurelevelError]:
    var reader = Level(level)
    try:
        check_securelevel(reader)
        return None
    except e:
        return Optional[SecurelevelError](e^)


def test_the_default_macos_securelevel_and_zero_are_accepted() raises:
    """Levels -1 and 0 pass. Catches a check that refuses the default."""
    assert_true(not _level_failure(Optional[Int64](-1)))
    assert_true(not _level_failure(Optional[Int64](0)))


def test_a_securelevel_above_zero_is_refused() raises:
    """Levels 1 and 2 are refused with the level read. Catches a kernel on which
    `uchg` cannot be cleared being accepted."""
    for level in range(1, 3):
        var found = _level_failure(Optional[Int64](Int64(level)))
        assert_true(Bool(found))
        assert_true(found.value().kind == SecurelevelError.TOO_HIGH)
        assert_equal(found.value().level, Int64(level))
        assert_equal(
            String(found.value()),
            "kern.securelevel is " + String(level) + ", above 0: immutable flags cannot be cleared",
        )


def test_an_unreadable_securelevel_is_refused() raises:
    """A level that cannot be read is a `READ` refusal with the reason. Catches a
    reading error taken for level 0."""
    var found = _level_failure(Optional[Int64]())
    assert_true(Bool(found))
    assert_true(found.value().kind == SecurelevelError.READ)
    assert_equal(String(found.value()), "cannot read kern.securelevel: no sysctl")


def main() raises:
    test_an_apfs_volume_that_honours_ownership_holding_both_roots_is_accepted()
    test_a_volume_that_ignores_ownership_is_refused()
    test_a_noexec_volume_is_refused()
    test_a_volume_that_is_not_apfs_is_refused_and_named()
    test_a_scratch_root_on_another_volume_is_refused()
    test_volumes_with_the_same_first_half_of_the_id_but_another_second_half_differ()
    test_a_volume_that_cannot_be_read_is_an_error_naming_which()
    test_the_default_macos_securelevel_and_zero_are_accepted()
    test_a_securelevel_above_zero_is_refused()
    test_an_unreadable_securelevel_is_refused()
    print("test_mac_checks: PASS")
