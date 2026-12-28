# =============================================================================
# test_verify.mojo: `verify`, the comparison of installed files with the render
# of js_mdm_core on a host as `install` and `tls` leave it: all-clear, comments,
# `--ignore`, an empty `--ignore` and a file that is not as `install` makes it.
# The health checks and `compare` are test_verify_checks.mojo.
#
# Ports these tests of crates/js-mdm/tests/verify.rs, in its order:
# a_host_as_installed_passes_every_check_and_every_file_is_the_same,
# files_are_same_differs_or_missing_and_comments_do_not_count,
# ignore_leaves_out_whole_lines_of_both_sides_and_prints_them,
# an_ignore_that_is_empty_or_holds_a_line_break_is_refused and
# a_link_a_wrong_mode_or_a_wrong_owner_is_wrong_whatever_the_text.
#
# The `--ignore` note quotes the line as Rust's `{:?}` does, which
# js_mdm_core's `debug_quote` writes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids
from js_mdm import MdmErrorKind, StringOutput, verify_run
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    SVC,
    Verified,
    argv,
    bytes_of,
    fake_env,
    installed_host,
    lines_starting,
    sha_hex,
    verify_of,
)
from js_mdm_core import debug_quote, render, strip_comments
from js_mdm_core.testing import config

comptime UNITS = "/etc/systemd/system"
comptime ETC = "/etc/js-mdm"


def _installed() raises -> FakeEnv:
    """The environment of a host exactly as `install` and `tls` leave it."""
    return fake_env(installed_host(), FakeNet.empty())


def _go(mut env: FakeEnv, acme_on: Bool, ignore: List[String]) raises -> Verified:
    """Runs `verify` of the example settings on `env`'s host; whether every
    check passed and what it printed."""
    var out = StringOutput()
    var v = verify_of(acme_on, ignore)
    var ok = verify_run(env, v, out)
    return Verified(ok, out.text())


def test_a_host_as_installed_passes_every_check_and_every_file_is_the_same() raises:
    """Every check is `ok`, every file `same`, the summary says so and the
    answer is true."""
    var env = _installed()
    var ran = _go(env, True, List[String]())
    assert_true(ran.ok, ran.shown)
    assert_true(ran.shown.endswith("verify: all checks passed\n"), ran.shown)
    assert_true("FAIL" not in ran.shown, ran.shown)
    assert_equal(lines_starting(ran.shown, "ok    "), 6 + 4 + 1 + 1 + 2 + 4)
    assert_equal(lines_starting(ran.shown, "same       "), 6 + 1 + 4)
    assert_true("same       /etc/systemd/system/js-mdm.slice\n" in ran.shown, ran.shown)
    assert_true("same       /etc/js-mdm/Caddyfile\n" in ran.shown, ran.shown)
    assert_true("NOTE" not in ran.shown, ran.shown)


def test_files_are_same_differs_or_missing_and_comments_do_not_count() raises:
    """A unit whose comment lines were reworded or added is `same`; one whose
    directive changed is `differs` with both sha256 values; a unit that is gone
    is `missing`. The answer is false while any file is not the same."""
    var env = _installed()
    var rendered = render(config())
    var scep_text = String("")
    var nano_text = String("")
    for i in range(len(rendered.units)):
        if rendered.units[i].name == "js-mdm-scep.service":
            scep_text = rendered.units[i].text
        if rendered.units[i].name == "js-mdm-nanohub.service":
            nano_text = rendered.units[i].text
    var reworded = String(
        "# a different header\n# more words\n",
        scep_text.replace("#", "# x"),
        "   # indented note\n",
    )
    env.host.put_file(UNITS + "/js-mdm-scep.service", 0o644, Ids(0, 0), bytes_of(reworded))
    var first = _go(env, True, List[String]())
    assert_true(first.ok, first.shown)
    assert_true("same       /etc/systemd/system/js-mdm-scep.service\n" in first.shown, first.shown)

    var edited = nano_text.replace("Restart=on-failure", "Restart=always")
    assert_true(edited != nano_text, "the template has no Restart=on-failure to edit")
    env.host.put_file(UNITS + "/js-mdm-nanohub.service", 0o644, Ids(0, 0), bytes_of(edited))
    env.host.remove(UNITS + "/js-mdm-cert.timer")
    var second = _go(env, True, List[String]())
    assert_true(not second.ok, second.shown)
    var want = String(
        "differs    /etc/systemd/system/js-mdm-nanohub.service: installed sha256 ",
        sha_hex(strip_comments(edited)),
        ", rendered sha256 ",
        sha_hex(strip_comments(nano_text)),
        "\n",
    )
    assert_true(want in second.shown, second.shown)
    assert_true("missing    /etc/systemd/system/js-mdm-cert.timer\n" in second.shown, second.shown)
    assert_true(second.shown.endswith("verify: 2 check(s) failed\n"), second.shown)


def test_ignore_leaves_out_whole_lines_of_both_sides_and_prints_them() raises:
    """A line that differs on the installed side and on the render's is left out
    of both by one `--ignore` each, and the lines left out are printed under the
    file. A part of a line (`User=`) masks nothing, so a real change to that
    line still shows."""
    var env = _installed()
    var rendered = render(config())
    var slice = rendered.units[0].copy()
    var lines = slice.text.split("\n")
    var line = String("")
    for i in range(len(lines)):
        if lines[i].startswith("Description="):
            line = String(lines[i])
            break
    assert_true(line.byte_length() > 0, "the slice has no Description=")
    var old_line = line + " (local note)"
    var old = slice.text.replace(line, old_line)
    var path = UNITS + "/" + slice.name
    env.host.put_file(path, 0o644, Ids(0, 0), bytes_of(old))
    var plain = _go(env, True, List[String]())
    assert_true(not plain.ok, plain.shown)
    assert_true(
        "differs    /etc/systemd/system/js-mdm.slice: installed sha256 " in plain.shown,
        plain.shown,
    )
    # One side's wording alone is not enough: the other side's line is still there.
    var one = _go(env, True, argv(old_line))
    assert_true(not one.ok, one.shown)
    var both = _go(env, True, argv(old_line, line))
    assert_true(both.ok, both.shown)
    assert_true(
        ("ignoring   every line equal to " + debug_quote(old_line) + ", on both sides\n")
        in both.shown,
        both.shown,
    )
    assert_true(("ignored    " + path + ": installed: " + old_line + "\n") in both.shown, both.shown)
    assert_true(("ignored    " + path + ": rendered: " + line + "\n") in both.shown, both.shown)

    # A piece of a line masks nothing: `User=` does not hide a changed User= line.
    var scep_text = String("")
    for i in range(len(rendered.units)):
        if rendered.units[i].name == "js-mdm-scep.service":
            scep_text = rendered.units[i].text
    var scep_lines = scep_text.split("\n")
    var user_line = String("")
    for i in range(len(scep_lines)):
        if scep_lines[i].startswith("User="):
            user_line = String(scep_lines[i])
            break
    assert_true(user_line.byte_length() > 0, "the unit has no User=")
    var changed = scep_text.replace(user_line, "User=root")
    env.host.put_file(UNITS + "/js-mdm-scep.service", 0o644, Ids(0, 0), bytes_of(changed))
    var piece = _go(env, True, argv("User="))
    assert_true(not piece.ok, piece.shown)
    assert_true("differs    /etc/systemd/system/js-mdm-scep.service" in piece.shown, piece.shown)


def test_an_ignore_that_is_empty_or_holds_a_line_break_is_refused() raises:
    """An empty `--ignore`, or one with a line break, is refused (exit 2) before
    anything is checked, and nothing is printed."""
    var bad = List[String]()
    bad.append("")
    bad.append("a\nb")
    bad.append("a\rb")
    for i in range(len(bad)):
        var env = _installed()
        var out = StringOutput()
        var v = verify_of(True, argv(bad[i]))
        var refused = False
        try:
            _ = verify_run(env, v, out)
        except e:
            refused = True
            assert_true(e.kind == MdmErrorKind.BAD_IGNORE, e.text())
            assert_equal(e.exit_code(), 2)
            assert_true("must be one non-empty line" in e.text(), e.text())
        assert_true(refused, "an ignore of " + debug_quote(bad[i]) + " was accepted")
        assert_equal(out.text(), "")


def _damage(mut host: FakeHost, which: Int, caddyfile: String) raises:
    """Damages one installed file, as the Rust test's five cases do."""
    var caddy = ETC + "/Caddyfile"
    var scep = UNITS + "/js-mdm-scep.service"
    if which == 0:
        host.put_symlink(scep, "/somewhere/with/the/same/text")
    elif which == 1:
        host.put_file(caddy, 0o666, Ids(0, SVC), bytes_of(caddyfile))
    elif which == 2:
        host.put_file(caddy, 0o640, Ids(0, 0), bytes_of(caddyfile))
    elif which == 3:
        host.put_file(scep, 0o644, Ids(SVC, SVC), bytes_of("x"))
    else:
        host.put_dir(scep, 0o755, Ids(0, 0))


def test_a_link_a_wrong_mode_or_a_wrong_owner_is_wrong_whatever_the_text() raises:
    """A unit that is a link to a file with the right text, a Caddyfile anyone
    can write, one of another owner, a unit owned by the service user and a
    directory are each `wrong` and fail the run, whatever the text says."""
    var rendered = render(config())
    var caddy = ETC + "/Caddyfile"
    var scep = UNITS + "/js-mdm-scep.service"
    var paths = argv(scep, caddy, caddy, scep, scep)
    var whys = argv(
        "is Other 0777 owner 0:0, not File 0644 owner root:root",
        "is File 0666 owner 0:900, not File 0640 owner root:js-mdm",
        "is File 0640 owner 0:0, not File 0640 owner root:js-mdm",
        "is File 0644 owner 900:900, not File 0644 owner root:root",
        "is Dir 0755 owner 0:0, not File 0644 owner root:root",
    )
    for which in range(5):
        var env = _installed()
        _damage(env.host, which, rendered.caddyfile)
        var ran = _go(env, True, List[String]())
        assert_true(not ran.ok, ran.shown)
        assert_true(("wrong      " + paths[which] + ": " + whys[which] + "\n") in ran.shown, ran.shown)
        assert_true(ran.shown.endswith("verify: 1 check(s) failed\n"), ran.shown)


def main() raises:
    test_a_host_as_installed_passes_every_check_and_every_file_is_the_same()
    test_files_are_same_differs_or_missing_and_comments_do_not_count()
    test_ignore_leaves_out_whole_lines_of_both_sides_and_prints_them()
    test_an_ignore_that_is_empty_or_holds_a_line_break_is_refused()
    test_a_link_a_wrong_mode_or_a_wrong_owner_is_wrong_whatever_the_text()
