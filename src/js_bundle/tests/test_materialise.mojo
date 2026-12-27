# =============================================================================
# test_materialise.mojo: where a tree is in the store.
#
# Ports of crates/js-bundle/tests/materialise.rs:
#   golden_bundle_resolves, resolution_is_a_function_of_its_inputs (the
#   `tree_path` asserts and the resolved trees), writable_trees_resolve_to_their_clones,
#   caller_paths_must_be_normalised, invalid_config_is_refused,
#   errors_read_as_text and colon_in_a_caller_path_is_refused.
# The tests of the environment, the job's values and the bound on it are in
# test_materialise_env.mojo. The spellings of the root (trailing `/`, empty)
# follow Rust's `Path::join`.
#
# What differs from Rust: the maps of `Inputs` and `Materialised` are lists of
# named paths and pairs; `Materialised.tree(name)` and `.entrypoint(name)` look
# one up.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    ConfigError,
    DiffId,
    EnvNameError,
    EnvPair,
    ExpandError,
    MaterialiseError,
    NamedPath,
    ReadGrantKind,
    SYSTEM_PATH,
    TreeName,
    tree_path,
)
from js_bundle._testing import MatRun, dir_of, golden, minimal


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


def _tree(name: String) raises -> TreeName:
    return TreeName.parse(name)


def _pair(name: String, value: String) -> EnvPair:
    return EnvPair(name, value)


def test_golden_bundle_resolves() raises:
    var run = MatRun()
    run.base.append(_pair("HOME", "/run/home"))
    run.job_args = List[String]("--sysroot=${tree:zig}/lib", "plain")
    var got = run.go(golden())
    var job = dir_of("/store", "a")
    var zig = dir_of("/store", "b")
    assert_equal(got.tree("job"), job)
    assert_equal(got.tree("zig"), zig)
    assert_equal(len(got.trees), 2)
    var want = List[EnvPair](
        _pair("HOME", "/run/home"),
        _pair("PATH", job + "/bin:" + zig + ":" + String(SYSTEM_PATH)),
        _pair("ZIG_LIB_DIR", zig + "/lib"),
    )
    assert_true(got.env == want, "the environment differs")
    assert_equal(len(got.args), 2)
    assert_equal(got.args[0], "--sysroot=" + zig + "/lib")
    assert_equal(got.args[1], "plain")
    assert_equal(len(got.reads), 2)
    assert_true(got.reads[0] == ReadGrantKind.SystemCerts)
    assert_true(got.reads[1] == ReadGrantKind.Timezone)
    assert_equal(got.entrypoint("kbf-job"), job + "/bin/kbf-job")
    assert_equal(got.entrypoint("zig"), zig + "/zig")
    assert_equal(len(got.entrypoints), 2)


def test_resolution_is_a_function_of_the_config_the_root_and_the_inputs() raises:
    var run = MatRun()
    assert_true(run.go(golden()) == run.go(golden()))
    var other = MatRun()
    other.root = "/elsewhere"
    var moved = other.go(golden())
    assert_equal(moved.tree("job"), dir_of("/elsewhere", "a"))
    assert_equal(moved.tree("zig"), dir_of("/elsewhere", "b"))
    assert_true(run.go(golden()) != moved)


def test_the_constants_are_the_documented_numbers() raises:
    assert_equal(String(SYSTEM_PATH), "/usr/bin:/bin:/usr/sbin:/sbin")


def test_writable_trees_resolve_to_their_clones() raises:
    var config = minimal()
    var tool = _tree("tool")
    var run = MatRun()
    assert_true(run.refusal(config) == MaterialiseError.missing_writable(tool))
    run.writable.append(NamedPath("tool", "/run/1/bundle-w/tool"))
    var got = run.go(config)
    assert_equal(got.tree("tool"), "/run/1/bundle-w/tool")
    assert_equal(len(got.env), 0)
    assert_equal(len(got.entrypoints), 0)
    assert_equal(len(got.reads), 0)

    var extra = MatRun()
    extra.writable.append(NamedPath("job", "/run/1/job"))
    assert_true(extra.refusal(golden()) == MaterialiseError.unexpected_writable(_tree("job")))

    var relative = MatRun()
    relative.writable.append(NamedPath("tool", "relative/clone"))
    assert_true(relative.refusal(config) == MaterialiseError.bad_path("relative/clone"))


def test_caller_paths_must_be_normalised() raises:
    var bad = List[String](
        "relative", "/a/../b", "/a/./b", "/a//b", "/a/", "/", "/a\nb", "/a\u00e9b/\x01"
    )
    for path in bad:
        var as_root = MatRun()
        as_root.root = path
        assert_true(as_root.refusal(golden()) == MaterialiseError.bad_path(path), path)
        var as_developer_dir = MatRun()
        as_developer_dir.developer_dir = Optional[String](path)
        assert_true(as_developer_dir.refusal(golden()) == MaterialiseError.bad_path(path), path)


def test_a_path_with_a_delete_byte_is_refused() raises:
    # Rust also refuses a path whose bytes are not UTF-8 (`/a\xffb`); a Mojo `String` holds text, so
    # the nearest case a caller can give is a control character: DEL.
    var run = MatRun()
    run.root = "/a\x7fb"
    assert_true(run.refusal(golden()) == MaterialiseError.bad_path("/a\x7fb"))


def test_invalid_config_is_refused() raises:
    var config = golden()
    config.os = "ios"
    var got = MatRun().refusal(config)
    assert_true(got.kind == MaterialiseError.CONFIG)
    assert_true(got.config.value().kind == ConfigError.INVALID)


def test_errors_read_as_text() raises:
    var err = MaterialiseError.expand("arg 1", ExpandError.no_developer_dir())
    assert_equal(String(err), "arg 1: no Xcode is selected for ${developer_dir}")
    assert_equal(String(MaterialiseError.locked("X")), 'job env "X" is locked by the bundle')
    assert_equal(String(MaterialiseError.bad_path("a b")), 'not an absolute normalised path: "a b"')
    assert_equal(String(MaterialiseError.missing_writable(_tree("tool"))), 'no writable clone for tree "tool"')
    assert_equal(
        String(MaterialiseError.unexpected_writable(_tree("job"))), 'tree "job" is not a writable tree of the bundle'
    )
    assert_equal(
        String(MaterialiseError.job_env_name("HOME", EnvNameError.forbidden())), 'job env "HOME": the name is reserved'
    )
    assert_equal(
        String(MaterialiseError.env_too_large(300, 256)), "the environment is 300 bytes, over the limit of 256"
    )
    assert_equal(
        String(MaterialiseError.config(ConfigError.too_large(2, 1))), "config is 2 bytes, over the limit of 1"
    )
    assert_true(MaterialiseError.locked("A") != MaterialiseError.locked("B"))
    assert_true(MaterialiseError.locked("A") != MaterialiseError.bad_path("A"))


def test_a_colon_in_a_caller_path_is_refused() raises:
    # the paths are joined into `PATH`-like values with `:`, so a `:` would add a directory
    var bad = "/x:/evil"
    var as_root = MatRun()
    as_root.root = bad
    assert_true(as_root.refusal(golden()) == MaterialiseError.bad_path(bad))
    var as_developer_dir = MatRun()
    as_developer_dir.developer_dir = Optional[String](bad)
    assert_true(as_developer_dir.refusal(golden()) == MaterialiseError.bad_path(bad))
    var as_clone = MatRun()
    as_clone.writable.append(NamedPath("tool", bad))
    assert_true(as_clone.refusal(minimal()) == MaterialiseError.bad_path(bad))


def main() raises:
    test_resolution_is_a_function_of_its_inputs()
    test_the_root_joins_as_a_path_does()
    test_golden_bundle_resolves()
    test_resolution_is_a_function_of_the_config_the_root_and_the_inputs()
    test_the_constants_are_the_documented_numbers()
    test_writable_trees_resolve_to_their_clones()
    test_caller_paths_must_be_normalised()
    test_a_path_with_a_delete_byte_is_refused()
    test_invalid_config_is_refused()
    test_errors_read_as_text()
    test_a_colon_in_a_caller_path_is_refused()
    print("test_materialise: PASS")
