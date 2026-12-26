# =============================================================================
# test_gpu_keys.mojo: the GPU passthrough capability key: named, and detected
# so an operator cannot claim it.
#
# The ported test of crates/js-caps/tests/gpu_keys.rs:
# flag_cannot_claim_gpu_passthrough.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import FLAG_SET, GPU_PASSTHROUGH, detected_keys


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def test_flag_cannot_claim_gpu_passthrough() raises:
    assert_equal(String(GPU_PASSTHROUGH), "gpu-passthrough")
    assert_equal(String(FLAG_SET), "true")
    assert_true(_detected(String(GPU_PASSTHROUGH)))


def main() raises:
    test_flag_cannot_claim_gpu_passthrough()
    print("test_gpu_keys: PASS")
