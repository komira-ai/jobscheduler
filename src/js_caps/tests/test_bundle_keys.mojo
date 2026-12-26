# =============================================================================
# test_bundle_keys.mojo: the bundle capability keys: named, and detected so an
# operator cannot claim them.
#
# The ported test of crates/js-caps/tests/bundle_keys.rs:
# a_flag_cannot_claim_a_bundle.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import BUNDLE, BUNDLE_ROOT, detected_keys


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def test_a_flag_cannot_claim_a_bundle() raises:
    assert_equal(String(BUNDLE), "bundle")
    assert_equal(String(BUNDLE_ROOT), "bundle-root")
    assert_true(_detected(String(BUNDLE)))
    assert_true(_detected(String(BUNDLE_ROOT)))


def main() raises:
    test_a_flag_cannot_claim_a_bundle()
    print("test_bundle_keys: PASS")
