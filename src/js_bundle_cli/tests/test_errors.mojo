# =============================================================================
# test_errors.mojo: the text of each failure `js-bundle` prints after
# `js-bundle: `.
#
# The words are the Rust crate's (crates/js-bundle-cli/src/error.rs, one
# `#[error(...)]` per variant). Most are checked by substring through the
# command-line tests; these hold every variant's whole text, with the names in
# Rust's `{:?}` quoting.
# =============================================================================

from std.testing import assert_equal

from js_bundle_cli import BundleError


def test_a_name_given_twice_and_a_tree_without_a_value() raises:
    """`{flag} names {key:?} twice`, and `tree {tree:?} has no {flag}`: a quote
    in a name is escaped."""
    assert_equal(String(BundleError.duplicate("--license", "main")), '--license names "main" twice')
    assert_equal(String(BundleError.duplicate("--entrypoint", 'a"b')), '--entrypoint names "a\\"b" twice')
    assert_equal(String(BundleError.missing("--source-url", "main")), 'tree "main" has no --source-url')


def test_a_name_that_is_no_tree_and_a_variable_no_rule_sets() raises:
    """`{flag} names {key:?}, which is no --tree` and `--lock-env {0:?} names no variable that --env sets`."""
    assert_equal(
        String(BundleError.no_such_tree("--license", "ghost")),
        '--license names "ghost", which is no --tree',
    )
    assert_equal(
        String(BundleError.no_such_env("HOME")),
        '--lock-env "HOME" names no variable that --env sets',
    )


def test_a_tree_a_config_and_a_layer_carry_the_text_of_the_rule_they_break() raises:
    """`tree {tree:?}: {rule}`, `config: {rule}` and `layer {index} (tree {tree:?}): {rule}`."""
    assert_equal(
        String(BundleError.tree("main", "has a byte outside 0x21..=0x7e")),
        'tree "main": has a byte outside 0x21..=0x7e',
    )
    assert_equal(String(BundleError.config("env[0].name is a loader variable")), "config: env[0].name is a loader variable")
    assert_equal(
        String(BundleError.layer(0, "main", "the layer is not the tree")),
        'layer 0 (tree "main"): the layer is not the tree',
    )


def test_an_annotation_names_its_key_and_the_whole_rule() raises:
    """The annotation text states the key, the lengths, the characters and the count in one line."""
    assert_equal(
        String(BundleError.annotation("source")),
        'annotation "source" needs a reverse-domain key of at most 256 bytes (dot-separated labels of lowercase'
        " letters, digits, '-' and '_') and a non-empty value of at most 4096 bytes, without control or bidirectional"
        " characters (or other invisible ones), and at most 64 annotations",
    )


def test_the_push_failures() raises:
    """`--to {0:?} is not REGISTRY/REPOSITORY:TAG`, the password file that is not text, the file that is not regular."""
    assert_equal(String(BundleError.target("bundle")), '--to "bundle" is not REGISTRY/REPOSITORY:TAG')
    assert_equal(String(BundleError.password("p/pw")), "p/pw: the password file is not UTF-8 text")
    assert_equal(String(BundleError.not_regular("p/index.json")), "p/index.json is not a regular file")


def test_a_path_that_could_not_be_read_or_made_is_named_with_the_systems_words() raises:
    """`{path}: {io error}`, the io error in Rust's `<strerror> (os error N)` form."""
    assert_equal(
        String(BundleError.at_path("some/dir", "File exists (os error 17)")),
        "some/dir: File exists (os error 17)",
    )


def test_a_json_text_that_is_refused_and_the_counts_that_disagree() raises:
    """`JSON: {serde_json error}`, the layout's manifest count, the layer counts and the layer type."""
    assert_equal(
        String(BundleError.json("expected value at line 1 column 1")),
        "JSON: expected value at line 1 column 1",
    )
    assert_equal(
        String(BundleError.ambiguous(2)),
        "the layout lists 2 manifests; name one with --digest",
    )
    assert_equal(
        String(BundleError.layer_count(2, 1)),
        "the manifest has 2 layers and the config describes 1",
    )
    assert_equal(String(BundleError.layer_type()), "a layer is of a media type no bundle layer has")


def main() raises:
    test_a_name_given_twice_and_a_tree_without_a_value()
    test_a_name_that_is_no_tree_and_a_variable_no_rule_sets()
    test_a_tree_a_config_and_a_layer_carry_the_text_of_the_rule_they_break()
    test_an_annotation_names_its_key_and_the_whole_rule()
    test_the_push_failures()
    test_a_path_that_could_not_be_read_or_made_is_named_with_the_systems_words()
    test_a_json_text_that_is_refused_and_the_counts_that_disagree()
    print("test_errors: PASS")
