# =============================================================================
# test_materialise.mojo: where a tree is in the store.
#
# The ported part of `resolution_is_a_function_of_its_inputs`
# (crates/js-bundle/tests/materialise.rs): the `tree_path` asserts. The rest of
# that test (resolving a config) stays for step J33. The spellings of the root
# (trailing `/`, empty) follow Rust's `Path::join`.
# =============================================================================

from std.testing import assert_equal

from js_bundle import DiffId, tree_path


def _id(c: String) raises -> DiffId:
    var hex = String("")
    for _ in range(64):
        hex += c
    return DiffId.parse("sha256:" + hex)


def _hex(c: String) -> String:
    var hex = String("")
    for _ in range(64):
        hex += c
    return hex


def test_resolution_is_a_function_of_its_inputs() raises:
    var id = _id("a")
    assert_equal(tree_path("/store", id), "/store/v1/objects/trees/" + _hex("a"))
    assert_equal(tree_path("/store", id), tree_path("/store", id))
    assert_equal(tree_path("/elsewhere", id), "/elsewhere/v1/objects/trees/" + _hex("a"))
    assert_equal(tree_path("/store", _id("b")), "/store/v1/objects/trees/" + _hex("b"))


def test_the_root_joins_as_a_path_does() raises:
    var id = _id("c")
    var tail = "v1/objects/trees/" + _hex("c")
    assert_equal(tree_path("/", id), "/" + tail)
    assert_equal(tree_path("/store/", id), "/store/" + tail)
    assert_equal(tree_path("", id), tail)
    assert_equal(tree_path("relative/root", id), "relative/root/" + tail)


def main() raises:
    test_resolution_is_a_function_of_its_inputs()
    test_the_root_joins_as_a_path_does()
    print("test_materialise: PASS")
