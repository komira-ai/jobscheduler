# =============================================================================
# test_config_golden.mojo: the config document's bytes. A renamed field, a
# reordered struct or a changed media type changes these texts.
#
# Ports crates/js-bundle/tests/golden.rs:
#   two_tree_config_writes_the_golden_bytes,
#   reordered_spelling_has_the_same_canonical_bytes,
#   minimal_config_writes_the_golden_bytes,
#   read_grant_kinds_are_spelled_as_the_format_says (the JSON round trip),
#   set_lists_are_written_sorted and read_grant_order_is_significant.
# (`media_types_are_pinned` and `layer_encodings_round_trip_and_refuse_generic_oci_layers`
# are in test_media.mojo.)
#
# The fixtures are the Rust crate's files (BUCK `test_data`), so the Rust and the
# Mojo writer are held to the same bytes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import BundleConfig, EnvOp, NetworkLevel, ReadGrantKind
from js_bundle._testing import b, golden, minimal, minimal_text, parse_text, reordered_text, replace_first, text_of, two_tree_text


def test_two_tree_config_writes_the_golden_bytes() raises:
    assert_true(golden().to_canonical_json() == b(two_tree_text()), "the canonical bytes moved")


def test_reordered_spelling_has_the_same_canonical_bytes() raises:
    var config = BundleConfig.parse(Span(b(reordered_text())))
    assert_true(config == golden(), "the reordered spelling reads as another config")
    assert_true(config.to_canonical_json() == b(two_tree_text()))


def test_minimal_config_writes_the_golden_bytes() raises:
    var config = minimal()
    assert_false(Bool(config.xcode))
    assert_true(config.to_canonical_json() == b(minimal_text()))
    var text = text_of(Span(config.to_canonical_json()))
    assert_true('"env":[]' in text)
    assert_true('"entrypoints":{}' in text)
    assert_true('"reads":[]' in text)
    assert_false('"xcode"' in text)


def test_the_golden_config_holds_the_values_the_fixture_says() raises:
    var config = golden()
    assert_equal(config.schema, UInt32(1))
    assert_equal(config.os, "darwin")
    assert_equal(config.architecture, "arm64")
    assert_equal(config.os_version.text(), "14.0")
    assert_equal(config.name, "toolchain")
    assert_equal(config.version, "2026.11.0")
    assert_equal(len(config.layers), 2)
    assert_equal(config.layers[1].tree.as_str(), "zig")
    assert_equal(config.layers[1].uncompressed_bytes, UInt64(701234999))
    assert_equal(config.layers[1].entries, UInt64(9120))
    assert_equal(config.layers[0].license, "Apache-2.0")
    assert_equal(len(config.env), 2)
    assert_true(config.env[0].op == EnvOp.Prepend)
    assert_false(config.env[0].locked)
    assert_true(config.env[1].locked)
    assert_equal(config.env[1].values[0].as_str(), "${tree:zig}/lib")
    assert_true(config.system_path)
    assert_equal(len(config.entrypoints), 2)
    assert_equal(config.entrypoints[0].name, "kbf-job")
    assert_equal(config.entrypoints[1].name, "zig")
    assert_equal(config.entrypoints[1].path.as_str(), "${tree:zig}/zig")
    assert_equal(len(config.writable_trees), 0)
    assert_true(config.seatbelt.network_max == NetworkLevel.On)
    assert_equal(config.xcode.value().min.text(), "27.1")
    assert_equal(config.built.deployment_target.text(), "14.0")
    assert_equal(config.built.tool, "js-bundle 0.1.0")


def test_read_grant_kinds_round_trip_through_the_document() raises:
    for kind in ReadGrantKind.all():
        var text = replace_first(two_tree_text(), '"reads":["system-certs","timezone"]', '"reads":["' + kind.as_str() + '"]')
        var config = parse_text(text)
        assert_equal(len(config.seatbelt.reads), 1)
        assert_true(config.seatbelt.reads[0] == kind)
        assert_true('"reads":["' + kind.as_str() + '"]' in text_of(Span(config.to_canonical_json())))


def test_set_lists_are_written_sorted() raises:
    var base = replace_first(two_tree_text(), '"writable_trees":[]', '"writable_trees":["job","zig"]')
    var one = parse_text(base)
    var swapped = replace_first(
        replace_first(two_tree_text(), '"writable_trees":[]', '"writable_trees":["zig","job"]'),
        '"components":["clang","swift"]',
        '"components":["swift","clang"]',
    )
    var two = parse_text(swapped)
    assert_true(one.to_canonical_json() == two.to_canonical_json())
    var text = text_of(Span(one.to_canonical_json()))
    assert_true('"writable_trees":["job","zig"]' in text, text)
    assert_true('"components":["clang","swift"]' in text, text)


def test_read_grant_order_is_significant() raises:
    var one = parse_text(replace_first(two_tree_text(), '"reads":["system-certs","timezone"]', '"reads":["timezone","locale"]'))
    var two = parse_text(replace_first(two_tree_text(), '"reads":["system-certs","timezone"]', '"reads":["locale","timezone"]'))
    assert_true(one.to_canonical_json() != two.to_canonical_json())
    assert_equal(len(one.seatbelt.reads), 2)
    assert_true(one.seatbelt.reads[0] == ReadGrantKind.Timezone)
    assert_true(one.seatbelt.reads[1] == ReadGrantKind.Locale)


def test_a_config_compares_field_by_field() raises:
    assert_true(golden() == golden())
    assert_true(golden() != minimal())
    var other = golden()
    other.name = "other"
    assert_true(other != golden())


def main() raises:
    test_two_tree_config_writes_the_golden_bytes()
    test_reordered_spelling_has_the_same_canonical_bytes()
    test_minimal_config_writes_the_golden_bytes()
    test_the_golden_config_holds_the_values_the_fixture_says()
    test_read_grant_kinds_round_trip_through_the_document()
    test_set_lists_are_written_sorted()
    test_read_grant_order_is_significant()
    test_a_config_compares_field_by_field()
    print("test_config_golden: PASS")
