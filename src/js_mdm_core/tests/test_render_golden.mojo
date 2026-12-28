# =============================================================================
# test_render_golden.mojo: the files the kit installs, byte for byte.
#
# THE TEST OF STEP J33 FOR THE MDM KIT: `render` and `render_tls` of the example site
# (`config.example`) give the bytes of crates/js-mdm-core/tests/golden/example/*, the
# files the Rust crate is held to, and `manifest` gives the committed hash lists. The test
# reads the Rust crate's files; it never writes one.
#
# Ports these tests of crates/js-mdm-core/tests/render.rs, in its order:
# the_install_units_and_the_caddyfile_are_the_golden_bytes,
# the_tls_units_are_the_golden_bytes and
# the_render_is_stable_and_its_manifest_is_the_committed_one.
#
# Tests with no Rust counterpart: the_committed_manifest_is_the_sha256_of_the_golden_files
# (the hashes of the golden files, computed here with komira's crypto, are the lines of
# `manifest.keep.sha256`, so the manifest the package writes is held to `sha256sum`) and
# the_rendered_text_has_no_placeholder_left.
# =============================================================================

from crypto import hex_lower, sha256
from std.testing import assert_equal, assert_true

from js_mdm_core import CADDYFILE_NAME, Comments, Unit, manifest, render, render_tls
from js_mdm_core.testing import acme, config, golden


def _files() raises -> List[Unit]:
    var c = config()
    var all = render(c).files()
    var tls = render_tls(c, acme())
    for i in range(len(tls)):
        all.append(tls[i].copy())
    return all^


def test_the_install_units_and_the_caddyfile_are_the_golden_bytes() raises:
    var r = render(config())
    var names: List[String] = [
        "js-mdm.slice",
        "js-mdm-scep.service",
        "js-mdm-nanohub.service",
        "js-mdm-depserver.service",
        "js-mdm-depsyncer.service",
        "js-mdm-proxy.service",
    ]
    assert_equal(len(r.units), len(names))
    for i in range(len(names)):
        assert_equal(r.units[i].name, names[i])
    for i in range(len(r.units)):
        assert_equal(r.units[i].text, golden("example/" + r.units[i].name), r.units[i].name)
    assert_equal(r.caddyfile, golden("example/Caddyfile"))


def test_the_tls_units_are_the_golden_bytes() raises:
    var units = render_tls(config(), acme())
    var names: List[String] = [
        "js-mdm-cert.service",
        "js-mdm-cert.timer",
        "js-mdm-proxy-reload.path",
        "js-mdm-proxy-reload.service",
    ]
    assert_equal(len(units), len(names))
    for i in range(len(names)):
        assert_equal(units[i].name, names[i])
    for i in range(len(units)):
        assert_equal(units[i].text, golden("example/" + units[i].name), units[i].name)


def test_the_render_is_stable_and_its_manifest_is_the_committed_one() raises:
    var c = config()
    var r = render(c)
    assert_true(r == render(c))
    var all = _files()
    assert_equal(len(all), 11)
    assert_equal(all[6].name, CADDYFILE_NAME)
    assert_equal(manifest(all, Comments.Keep), golden("example/manifest.keep.sha256"))
    assert_equal(manifest(all, Comments.Strip), golden("example/manifest.strip.sha256"))


def test_the_committed_manifest_is_the_sha256_of_the_golden_files() raises:
    var committed = golden("example/manifest.keep.sha256")
    var all = _files()
    var want = String()
    for i in range(len(all)):
        var bytes = golden("example/" + all[i].name)
        want += hex_lower(sha256(bytes.as_bytes())) + "  " + all[i].name + "\n"
    assert_equal(committed, want)
    assert_equal(manifest(all, Comments.Keep), want)


def test_the_rendered_text_has_no_placeholder_left() raises:
    # The only `@` of the example site's files is the one of the ACME contact address.
    var all = _files()
    for i in range(len(all)):
        var text = all[i].text
        assert_equal(len(text.split("@")), len(text.split("admin@example.com")), all[i].name)
        assert_true(text.endswith("\n"), all[i].name)


def main() raises:
    test_the_install_units_and_the_caddyfile_are_the_golden_bytes()
    test_the_tls_units_are_the_golden_bytes()
    test_the_render_is_stable_and_its_manifest_is_the_committed_one()
    test_the_committed_manifest_is_the_sha256_of_the_golden_files()
    test_the_rendered_text_has_no_placeholder_left()
    print("test_render_golden: PASS")
