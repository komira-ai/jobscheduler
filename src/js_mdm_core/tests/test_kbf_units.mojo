# =============================================================================
# test_kbf_units.mojo: the kit renders the files an earlier installer put on a host, byte
# for byte.
#
# The expected side is the earlier installer's own files, copied unchanged into
# crates/js-mdm-core/tests/kbf_f89ed5c (its templates, its settings and the hashes of what it
# installed on a real host). The units and the Caddyfile are expanded here by plain text
# replacement of each `@KEY@`, not by the package's renderer. BUCK stages the files as
# `golden/kbf/<path>`.
#
# Two differences are deliberate, and the tests name them: the comment lines are this kit's
# own wording, and the slice's `Description=` has lost the words ` on the dev box`.
#
# Ports these tests of crates/js-mdm-core/tests/kbf_port.rs, in its order:
# rendering_with_kbfs_names_reproduces_kbfs_files,
# the_only_lines_that_differ_are_comments_and_one_description and
# the_manifest_equals_the_committed_hashes_of_kbfs_installed_files.
#
# Tests with no Rust counterpart: a_template_of_the_old_installer_has_every_placeholder_in_the_list
# (the list of placeholders the expansion knows covers every placeholder the old templates hold).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Acme, Comments, MdmConfig, Unit, lines_of, manifest, render, render_tls, strip_comments
from js_mdm_core.testing import kbf


def _site() raises -> MdmConfig:
    return MdmConfig.parse(kbf("kbf_names.conf"))


def _pair_keys() -> List[String]:
    return [
        "USER",
        "STATE",
        "ETC",
        "BIN",
        "NANOHUB_PORT",
        "SCEP_PORT",
        "DEP_PORT",
        "DEP_NAME",
        "LAN_CIDR",
        "BIND",
        "DNS_NAME",
        "MEMORY_MAX",
        "CPU_QUOTA",
        "TASKS_MAX",
        "ACME_EMAIL",
        "ACME_SERVER",
        "DNS_PROVIDER",
        "DNS_RESOLVERS",
        "PROPAGATION_WAIT",
    ]


def _pair_values() -> List[String]:
    return [
        "kbf-mdm",
        "/var/lib/kbf-mdm",
        "/etc/kbf-mdm",
        "/opt/kbf-mdm/bin",
        "9004",
        "9005",
        "9001",
        "example",
        "10.1.0.0/24",
        "10.1.0.10",
        "mdm.example.com",
        "1G",
        "100%",
        "256",
        "admin@example.com",
        "https://acme-v02.api.letsencrypt.org/directory",
        "cloudflare",
        "192.0.2.53:53,198.51.100.53:53",
        "300s",
    ]


def _count(text: String, needle: String) -> Int:
    return len(text.split(needle)) - 1


def _expand(name: String) raises -> String:
    """The old installer's template `name` with every placeholder replaced by its value for the site."""
    var text = kbf("templates/" + name)
    var keys = _pair_keys()
    var values = _pair_values()
    for i in range(len(keys)):
        text = text.replace("@" + keys[i] + "@", values[i])
    # The only `@` left is the one in the email address.
    assert_equal(_count(text, "@"), _count(text, "admin@example.com"), name + " holds a placeholder")
    return text^


def _slice_wording(text: String) -> String:
    """The one deliberate wording change outside the comments."""
    return text.replace(" on the dev box", "")


def _rendered() raises -> List[Unit]:
    var c = _site()
    var all = render(c).files()
    var tls = render_tls(c, Acme.parse(kbf("kbf_names.conf")))
    for i in range(len(tls)):
        all.append(tls[i].copy())
    return all^


def _live(text: String) -> List[String]:
    var out = List[String]()
    var all = lines_of(text)
    for i in range(len(all)):
        if not String(all[i].lstrip()).startswith("#"):
            out.append(all[i])
    return out^


def test_rendering_with_kbfs_names_reproduces_kbfs_files() raises:
    var names: List[String] = [
        "kbf-mdm.slice",
        "kbf-mdm-scep.service",
        "kbf-mdm-nanohub.service",
        "kbf-mdm-depserver.service",
        "kbf-mdm-depsyncer.service",
        "kbf-mdm-proxy.service",
        "Caddyfile",
        "kbf-mdm-cert.service",
        "kbf-mdm-cert.timer",
        "kbf-mdm-proxy-reload.path",
        "kbf-mdm-proxy-reload.service",
    ]
    var ours = _rendered()
    assert_equal(len(ours), len(names))
    for i in range(len(names)):
        assert_equal(ours[i].name, names[i])
        var want = _slice_wording(strip_comments(_expand(names[i])))
        assert_equal(strip_comments(ours[i].text), want, names[i])


def test_the_only_lines_that_differ_are_comments_and_one_description() raises:
    var ours = _rendered()
    for k in range(len(ours)):
        var unit = ours[k].copy()
        var mine = _live(unit.text)
        var theirs = _live(_expand(unit.name))
        assert_equal(len(mine), len(theirs), unit.name + ": line counts differ")
        for i in range(len(mine)):
            if mine[i] != theirs[i]:
                assert_equal(unit.name, "kbf-mdm.slice")
                assert_equal(mine[i], "Description=kbf-mdm services (capped)")
                assert_equal(theirs[i], "Description=kbf-mdm services on the dev box (capped)")
        assert_false(unit.text.find("kbf-deploy").or_else(-1) >= 0, unit.name + " names the old tool")


def test_the_manifest_equals_the_committed_hashes_of_kbfs_installed_files() raises:
    var committed = kbf("expected_installed.strip.sha256")
    var ours = manifest(_rendered(), Comments.Strip)
    var committed_lines = lines_of(committed)
    var our_lines = lines_of(ours)
    assert_equal(len(committed_lines), len(our_lines))
    var expanded = List[Unit]()
    for i in range(len(committed_lines)):
        var line = committed_lines[i]
        var at = line.find("  ").or_else(-1)
        assert_true(at > 0, line)
        var name = String(line[byte = at + 2 :])
        expanded.append(Unit(name, _expand(name)))
    var recomputed = manifest(expanded, Comments.Strip)
    assert_equal(recomputed, committed)
    for i in range(len(our_lines)):
        if i == 0:
            var renamed = List[Unit]()
            renamed.append(Unit("kbf-mdm.slice", _slice_wording(expanded[0].text)))
            var line = manifest(renamed, Comments.Strip)
            assert_equal(our_lines[i] + "\n", line)
            assert_false(our_lines[i] == committed_lines[i], "the slice differs by its Description")
        else:
            assert_equal(our_lines[i], committed_lines[i])


def test_a_template_of_the_old_installer_has_every_placeholder_in_the_list() raises:
    var names: List[String] = [
        "kbf-mdm.slice",
        "kbf-mdm-scep.service",
        "kbf-mdm-nanohub.service",
        "kbf-mdm-depserver.service",
        "kbf-mdm-depsyncer.service",
        "kbf-mdm-proxy.service",
        "Caddyfile",
        "kbf-mdm-cert.service",
        "kbf-mdm-cert.timer",
        "kbf-mdm-proxy-reload.path",
        "kbf-mdm-proxy-reload.service",
    ]
    var keys = _pair_keys()
    var used = List[Bool]()
    for _ in range(len(keys)):
        used.append(False)
    for i in range(len(names)):
        var text = kbf("templates/" + names[i])
        for k in range(len(keys)):
            if text.find("@" + keys[k] + "@").or_else(-1) >= 0:
                used[k] = True
    for k in range(len(keys)):
        assert_true(used[k], keys[k] + " is in no template")


def main() raises:
    test_rendering_with_kbfs_names_reproduces_kbfs_files()
    test_the_only_lines_that_differ_are_comments_and_one_description()
    test_the_manifest_equals_the_committed_hashes_of_kbfs_installed_files()
    test_a_template_of_the_old_installer_has_every_placeholder_in_the_list()
    print("test_kbf_units: PASS")
