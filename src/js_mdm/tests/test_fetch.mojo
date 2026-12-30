# =============================================================================
# test_fetch.mojo: `fetch` on the fake host and a fake network.
#
# Ports crates/js-mdm/tests/fetch.rs: a_dry_run_prints_the_downloads_and_changes_nothing,
# apply_downloads_checks_and_writes_then_a_rerun_keeps_them, only_limits_the_tools,
# root_a_relative_dir_and_a_git_tree_are_refused,
# a_kept_archive_that_is_not_the_pin_is_refused,
# a_download_that_is_not_the_pin_is_kept_as_rejected,
# a_failed_download_fails_the_run_and_writes_nothing and
# a_dir_that_links_into_a_git_tree_is_refused_and_a_link_elsewhere_is_followed.
#
# `Env` owns its host and network, so a test reads `env.host` and `env.net.asked`
# after the run.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids, Mode
from js_mdm import Fetch, MdmError, MdmErrorKind, StringOutput, fetch_run
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    Kit,
    Ran,
    assert_bytes,
    bytes_of,
    fake_env,
    kit,
    must_node,
    occurrences,
)
from js_mdm_core import Tool

comptime DIR = "/home/op/archives"
comptime DRY_NOTE = "dry run: nothing changed; re-run with --apply to carry it out\n"


def _go(mut env: FakeEnv, k: Kit, only: List[Tool], mode: Mode) -> Ran:
    """Runs `fetch` of `DIR` for `only` (every tool when empty) on `env`."""
    var out = StringOutput()
    var f = Fetch(String(DIR), only.copy())
    try:
        fetch_run(env, f, k.pins, mode, out)
    except e:
        return Ran(Optional[MdmError](e^), out.text())
    return Ran(Optional[MdmError](), out.text())


def _all() -> List[Tool]:
    return List[Tool]()


def test_a_dry_run_prints_the_downloads_and_changes_nothing() raises:
    """A dry run prints each download as a `DRY-RUN:` line and touches neither
    the network nor the disk."""
    var k = kit()
    var env = fake_env(FakeHost(1000), k.net())
    var ran = _go(env, k, _all(), Mode.DRY_RUN)
    ran.expect_ok()
    assert_equal(
        occurrences(ran.shown, "DRY-RUN: download https://downloads.example.org/"), 6
    )
    assert_true(ran.shown.endswith(DRY_NOTE), ran.shown)
    assert_equal(len(env.net.asked), 0)
    assert_equal(len(env.host.paths()), 0)


def test_apply_downloads_checks_and_writes_then_a_rerun_keeps_them() raises:
    """An apply writes each archive 0644 and the operator's own, and a rerun
    keeps what is there and asks the network for nothing."""
    var k = kit()
    var env = fake_env(FakeHost(1000), k.net())
    var ran = _go(env, k, _all(), Mode.APPLY)
    ran.expect_ok()
    assert_equal(len(env.net.asked), 6)
    for i in range(len(k.archives)):
        var file = k.archives[i].name
        var node = must_node(env.host, DIR + "/" + file)
        assert_equal(node.mode, 0o644)
        assert_equal(node.uid, 1000)
        assert_equal(node.gid, 1000)
        assert_bytes(node.bytes, k.archives[i].bytes, file)
        assert_true(("ok: " + DIR + "/" + file + "\n") in ran.shown, ran.shown)

    var again = _go(env, k, _all(), Mode.APPLY)
    again.expect_ok()
    assert_equal(len(env.net.asked), 6)
    assert_equal(occurrences(again.shown, "kept: "), 6)
    assert_true(again.shown.endswith("nothing to do\n"), again.shown)

    # A dry run over what is kept has nothing to do either, and no dry-run note.
    var dry = _go(env, k, _all(), Mode.DRY_RUN)
    dry.expect_ok()
    assert_true(dry.shown.endswith("nothing to do\n"), dry.shown)
    assert_true("dry run:" not in dry.shown, dry.shown)


def test_only_limits_the_tools() raises:
    """`--only` plans the named tools and no other."""
    var k = kit()
    var env = fake_env(FakeHost(1000), k.net())
    var only = List[Tool]()
    only.append(Tool.Caddy)
    only.append(Tool.Lego)
    var ran = _go(env, k, only, Mode.DRY_RUN)
    ran.expect_ok()
    assert_equal(occurrences(ran.shown, "fetch: "), 2)
    assert_true("fetch: caddy 1.0.0 from" in ran.shown, ran.shown)
    assert_true("fetch: nanohub" not in ran.shown, ran.shown)


def test_root_a_relative_dir_and_a_git_tree_are_refused() raises:
    """Root (downloads are never root's), a relative directory and a directory
    in a git work tree are each refused with exit 2, and nothing is asked of the
    network."""
    var k = kit()
    var as_root = fake_env(FakeHost(0), k.net())
    var err = _go(as_root, k, _all(), Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.FETCH_AS_ROOT, err.text())
    assert_equal(err.exit_code(), 2)

    var relative = fake_env(FakeHost(1000), k.net())
    var out = StringOutput()
    var refused = False
    try:
        fetch_run(relative, Fetch("archives", _all()), k.pins, Mode.APPLY, out)
    except e:
        refused = True
        assert_true(e.kind == MdmErrorKind.PATH, e.text())
        assert_equal(e.exit_code(), 2)
    assert_true(refused, "a relative directory was accepted")

    var host = FakeHost(1000)
    host.put_dir("/home/.git", 0o755, Ids(1000, 1000))
    var in_git = fake_env(host^, k.net())
    var git_err = _go(in_git, k, _all(), Mode.APPLY).failed()
    assert_equal(
        git_err.text(),
        "--dir /home/op/archives is inside a git work tree (/home/.git exists): keep archives and keys outside every repository",
    )
    assert_equal(len(in_git.net.asked), 0)


def test_a_kept_archive_that_is_not_the_pin_is_refused() raises:
    """A kept archive that is not its pin is refused before anything is
    downloaded."""
    var k = kit()
    var host = FakeHost(1000)
    host.put_file(DIR + "/caddy-v1.0.0.tar.gz", 0o644, Ids(1000, 1000), bytes_of("tampered"))
    var env = fake_env(host^, k.net())
    var err = _go(env, k, _all(), Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.KEPT_DIFFERS, err.text())
    assert_true("delete it and re-run" in err.text(), err.text())
    assert_equal(err.exit_code(), 2)
    assert_equal(len(env.net.asked), 0)


def test_a_download_that_is_not_the_pin_is_kept_as_rejected() raises:
    """A download that is not the pin is kept beside the name for inspection,
    the archive is not written, the directory keeps its mode and the run fails
    with exit 1."""
    var k = kit()
    var url = "https://downloads.example.org/caddy/v1.0.0/caddy-v1.0.0.tar.gz"
    var host = FakeHost(1000)
    host.put_dir(DIR, 0o700, Ids(1000, 1000))
    var env = fake_env(host^, k.net_with(url, bytes_of("evil")))
    var only = List[Tool]()
    only.append(Tool.Caddy)
    var err = _go(env, k, only, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.REJECTED, err.text())
    assert_equal(err.exit_code(), 1)
    assert_true(
        ("kept as " + DIR + "/caddy-v1.0.0.tar.gz.rejected for inspection") in err.text(),
        err.text(),
    )
    assert_true(not env.host.node(DIR + "/caddy-v1.0.0.tar.gz"), "the archive was written")
    var rejected = must_node(env.host, DIR + "/caddy-v1.0.0.tar.gz.rejected")
    assert_bytes(rejected.bytes, bytes_of("evil"), "the rejected download")
    assert_equal(must_node(env.host, DIR).mode, 0o700)


def test_a_failed_download_fails_the_run_and_writes_nothing() raises:
    """A download that fails fails the run (exit 1) and leaves no directory
    behind."""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var only = List[Tool]()
    only.append(Tool.Lego)
    var err = _go(env, k, only, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.DOWNLOAD, err.text())
    assert_equal(err.exit_code(), 1)
    assert_true(err.text().endswith("failed: answered 404"), err.text())
    assert_equal(len(env.host.paths()), 0)


def test_a_dir_that_links_into_a_git_tree_is_refused_and_a_link_elsewhere_is_followed() raises:
    """`--dir` is resolved first: a link into a repository is refused (naming
    the directory given), while a link elsewhere is followed and the archives
    land at its target."""
    var k = kit()
    var host = FakeHost(1000)
    host.put_dir("/repo/.git", 0o755, Ids(1000, 1000))
    host.put_symlink(DIR, "/repo/sub/archives")
    var env = fake_env(host^, k.net())
    var err = _go(env, k, _all(), Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.IN_GIT_TREE, err.text())
    assert_true(
        err.text().startswith(
            "--dir /home/op/archives is inside a git work tree (/repo/.git exists)"
        ),
        err.text(),
    )
    assert_equal(len(env.net.asked), 0)

    var other = FakeHost(1000)
    other.put_symlink(DIR, "/data/archives")
    var elsewhere = fake_env(other^, k.net())
    var only = List[Tool]()
    only.append(Tool.Caddy)
    _go(elsewhere, k, only, Mode.APPLY).expect_ok()
    _ = must_node(elsewhere.host, "/data/archives/caddy-v1.0.0.tar.gz")


def main() raises:
    test_a_dry_run_prints_the_downloads_and_changes_nothing()
    test_apply_downloads_checks_and_writes_then_a_rerun_keeps_them()
    test_only_limits_the_tools()
    test_root_a_relative_dir_and_a_git_tree_are_refused()
    test_a_kept_archive_that_is_not_the_pin_is_refused()
    test_a_download_that_is_not_the_pin_is_kept_as_rejected()
    test_a_failed_download_fails_the_run_and_writes_nothing()
    test_a_dir_that_links_into_a_git_tree_is_refused_and_a_link_elsewhere_is_followed()
