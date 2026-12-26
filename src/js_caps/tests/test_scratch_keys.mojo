# =============================================================================
# test_scratch_keys.mojo: the disk-quota capability keys: named, and detected
# so an operator cannot claim them.
#
# The ported tests of crates/js-caps/tests/scratch_keys.rs:
# flag_cannot_claim_scratch_quota, detected_keys_are_distinct.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import (
    SCRATCH_DEFAULT_GIB,
    SCRATCH_QUOTA,
    SCRATCH_QUOTA_PROJECT,
    detected_keys,
)


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def test_flag_cannot_claim_scratch_quota() raises:
    assert_equal(String(SCRATCH_QUOTA), "scratch-quota")
    assert_equal(String(SCRATCH_DEFAULT_GIB), "scratch-default-gib")
    assert_equal(String(SCRATCH_QUOTA_PROJECT), "project")
    assert_true(_detected(String(SCRATCH_QUOTA)))
    assert_true(_detected(String(SCRATCH_DEFAULT_GIB)))


def test_detected_keys_are_distinct() raises:
    var keys = detected_keys()
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            assert_true(keys[i] != keys[j])


def main() raises:
    test_flag_cannot_claim_scratch_quota()
    test_detected_keys_are_distinct()
    print("test_scratch_keys: PASS")
