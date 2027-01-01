# =============================================================================
# test_render_names.mojo: comment stripping, the unit names, the settings that reach the
# units, and the comparison with the files of a host.
#
# Ports these tests of crates/js-mdm-core/tests/render.rs, in its order:
# strip_comments_drops_only_whole_comment_lines,
# names_follow_the_prefix_and_the_slice_and_units_refer_to_each_other_by_them and
# settings_reach_the_units. The file is `config.example`, which BUCK stages as
# `golden/config.example`, and the goldens of tests/golden/example.
#
# Replaces crates/js-mdm-core/tests/installed_host.rs
# (the_installed_files_match_the_render): that test is `#[ignore]`d and reads the files of a
# real host, so it cannot be a test of this package (a skipped test is a silent skip). Its
# comparison is the function `compare_with_installed`, which these tests run on the example
# site and on a changed line; the run against a host stays the operator's procedure, as
# README.md says.
#
# Tests with no Rust counterpart: the_unit_names_are_the_prefix_and_the_slice,
# comments_are_whole_lines_that_start_with_a_hash_after_any_white_space and the
# compare_with_installed tests.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import MdmConfig, Unit, UnitNames, compare_with_installed, render, render_tls, strip_comments
from js_mdm_core.testing import acme, example, golden, with_


def _named(word: String) -> String:
    """The unit a word of a unit file names: the part after `Unit=` or `Slice=`, else the word."""
    if word.startswith("Unit="):
        return String(word[byte=5:])
    if word.startswith("Slice="):
        return String(word[byte=6:])
    return word


def _unit(units: List[Unit], name: String) raises -> String:
    for i in range(len(units)):
        if units[i].name == name:
            return units[i].text
    raise Error("no unit " + name)


def _has(list: List[String], word: String) -> Bool:
    for i in range(len(list)):
        if list[i] == word:
            return True
    return False


def test_strip_comments_drops_only_whole_comment_lines() raises:
    var text = "# top\nA=1 # not a comment\n\n\t# indented\n  # also\nB=2\n"
    assert_equal(strip_comments(text), "A=1 # not a comment\n\nB=2\n")
    assert_equal(strip_comments(""), "")


def test_comments_are_whole_lines_that_start_with_a_hash_after_any_white_space() raises:
    assert_equal(strip_comments("a\nb"), "a\nb\n")
    assert_equal(strip_comments("#\n"), "")
    assert_equal(strip_comments("\u00a0# nbsp\nx\n"), "x\n")
    assert_equal(strip_comments("\u3000#\nx\n"), "x\n")
    assert_equal(strip_comments("x # y\n"), "x # y\n")
    assert_equal(strip_comments("a\r\n# c\r\nb\r\n"), "a\nb\n")


def test_names_follow_the_prefix_and_the_slice_and_units_refer_to_each_other_by_them() raises:
    var text = with_("MDM_UNIT_PREFIX", "site-a").replace("MDM_SLICE=js-mdm.slice", "MDM_SLICE=site-a-cap.slice")
    var c = MdmConfig.parse(text)
    var n = UnitNames.new(c)
    assert_equal(n.slice, "site-a-cap.slice")
    assert_equal(n.scep, "site-a-scep.service")
    assert_equal(n.proxy, "site-a-proxy.service")
    assert_equal(n.reload_path, "site-a-proxy-reload.path")
    var r = render(c)
    var all = r.files()
    var tls = render_tls(c, acme())
    for i in range(len(tls)):
        all.append(tls[i].copy())
    var names = List[String]()
    for i in range(len(all)):
        names.append(all[i].name)
    for i in range(len(all)):
        var live = strip_comments(all[i].text)
        assert_false(live.find("js-mdm-").or_else(-1) >= 0, all[i].name)
        assert_false(live.find("js-mdm.slice").or_else(-1) >= 0, all[i].name)
        var words = live.split()
        for j in range(len(words)):
            var named = _named(String(words[j]))
            if named.startswith("site-a-") or named.endswith(".slice"):
                assert_true(_has(names, named), all[i].name + ": " + named)
    assert_true(_unit(r.units, "site-a-cap.slice").find("Description=site-a services (capped)").or_else(-1) >= 0)
    for i in range(1, len(r.units)):
        assert_true(r.units[i].text.find("Slice=site-a-cap.slice\n").or_else(-1) >= 0, r.units[i].name)


def test_the_unit_names_are_the_prefix_and_the_slice() raises:
    var n = UnitNames.new(MdmConfig.parse(example()))
    assert_equal(n.slice, "js-mdm.slice")
    assert_equal(n.scep, "js-mdm-scep.service")
    assert_equal(n.nanohub, "js-mdm-nanohub.service")
    assert_equal(n.depserver, "js-mdm-depserver.service")
    assert_equal(n.depsyncer, "js-mdm-depsyncer.service")
    assert_equal(n.proxy, "js-mdm-proxy.service")
    assert_equal(n.cert_service, "js-mdm-cert.service")
    assert_equal(n.cert_timer, "js-mdm-cert.timer")
    assert_equal(n.reload_path, "js-mdm-proxy-reload.path")
    assert_equal(n.reload_service, "js-mdm-proxy-reload.service")


def test_settings_reach_the_units() raises:
    var text = (
        with_("MDM_NANOHUB_PORT", "9104")
        .replace("MDM_MEMORY_MAX=1G", "MDM_MEMORY_MAX=2G")
        .replace("MDM_BIND=10.0.0.10", "MDM_BIND=10.0.0.11")
        .replace("MDM_USER=js-mdm", "MDM_USER=svc")
    )
    var r = render(MdmConfig.parse(text))
    assert_true(_unit(r.units, "js-mdm-nanohub.service").find("-listen 127.0.0.1:9104 ").or_else(-1) >= 0)
    assert_true(_unit(r.units, "js-mdm.slice").find("MemoryMax=2G\n").or_else(-1) >= 0)
    assert_true(_unit(r.units, "js-mdm-scep.service").find("User=svc\nGroup=svc\n").or_else(-1) >= 0)
    assert_true(r.caddyfile.find("\tdefault_bind 10.0.0.11\n").or_else(-1) >= 0)
    assert_true(r.caddyfile.find("reverse_proxy 127.0.0.1:9104\n").or_else(-1) >= 0)


def test_the_files_of_a_host_that_match_the_render_differ_in_no_line() raises:
    var installed = golden("example/manifest.strip.sha256")
    assert_equal(len(compare_with_installed(example(), installed)), 0)


def test_a_changed_line_of_a_host_is_the_one_line_that_differs() raises:
    var installed = golden("example/manifest.strip.sha256").replace("977cdaf999da", "977cdaf999db")
    var differ = compare_with_installed(example(), installed)
    assert_equal(len(differ), 1)
    assert_equal(
        differ[0],
        "977cdaf999da48c9745ac19edde2d094150fafb4c6ab3309e9d87f997aaf401d  Caddyfile",
    )
    var swapped = golden("example/manifest.strip.sha256").replace("js-mdm-cert.timer", "js-mdm-cert.timerx")
    var named = compare_with_installed(example(), swapped)
    assert_equal(len(named), 1)
    assert_equal(named[0], "645b9c63525a458be943b9915268d830bd600d85bcb46e9ef3fff05258c7d9e4  js-mdm-cert.timer")


def test_a_host_with_fewer_or_more_files_than_the_render_says_so() raises:
    var installed = golden("example/manifest.strip.sha256")
    var lines = installed.split("\n")
    var short = String()
    for i in range(len(lines) - 2):
        short += String(lines[i]) + "\n"
    var fewer = compare_with_installed(example(), short)
    assert_equal(len(fewer), 1)
    assert_equal(fewer[0], "line count: 11 rendered, 10 installed")
    var more = compare_with_installed(example(), installed + installed.split("\n")[0] + "\n")
    assert_equal(len(more), 1)
    assert_equal(more[0], "line count: 11 rendered, 12 installed")


def test_the_settings_of_a_host_that_are_not_valid_are_refused_before_anything_is_compared() raises:
    var said = String()
    try:
        _ = compare_with_installed("MDM_ORGS=x\n", "")
    except e:
        said = String(e)
    assert_equal(said, "line 1: unknown key MDM_ORGS")


def main() raises:
    test_strip_comments_drops_only_whole_comment_lines()
    test_comments_are_whole_lines_that_start_with_a_hash_after_any_white_space()
    test_names_follow_the_prefix_and_the_slice_and_units_refer_to_each_other_by_them()
    test_the_unit_names_are_the_prefix_and_the_slice()
    test_settings_reach_the_units()
    test_the_files_of_a_host_that_match_the_render_differ_in_no_line()
    test_a_changed_line_of_a_host_is_the_one_line_that_differs()
    test_a_host_with_fewer_or_more_files_than_the_render_says_so()
    test_the_settings_of_a_host_that_are_not_valid_are_refused_before_anything_is_compared()
    print("test_render_names: PASS")
