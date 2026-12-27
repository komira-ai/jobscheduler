# =============================================================================
# test_fake.mojo: the fake host: a file tree in memory and a runner that
# answers only as told.
#
# Ports these tests of crates/js-host-step/tests/plan.rs, in their order:
#   the_fake_runner_refuses_what_it_was_not_told,
#   the_fake_tree_makes_parents_and_can_deny_reads,
#   the_fake_can_hold_a_link_and_a_command_can_leave_a_file,
#   the_fake_resolves_symbolic_links and
#   the_fake_node_hides_contents_and_reads_like_the_real_host.
#
# Differences from the Rust tests: a call that fails raises a `HostError`, and
# the helpers below return it (or its absence) where the Rust tests read an
# `io::Error`; `host.calls()` is a list of argument lists. The tests after the
# ported ones are new: the fake's account lookups, its replies that replace
# each other, an effect that is left once per run of its command, and the
# reads that cover the fake's `stat`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_host_step import (
    Cmd,
    FakeHost,
    GETENT,
    Host,
    HostError,
    HostErrorKind,
    Ids,
    Kind,
    Meta,
    Node,
)


def _b(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _read_failure[H: Host](mut host: H, path: String) -> Optional[HostError]:
    """What `read` of `path` raised, if it raised."""
    try:
        _ = host.read(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _limited_failure[H: Host](mut host: H, path: String, limit: Int) -> Optional[HostError]:
    """What `read_limited` of `path` raised, if it raised."""
    try:
        _ = host.read_limited(path, limit)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def _run_failure[H: Host](mut host: H, cmd: Cmd) -> Optional[HostError]:
    """What `run` of `cmd` raised, if it raised."""
    try:
        _ = host.run(cmd)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_the_fake_runner_refuses_what_it_was_not_told() raises:
    """The runner fails closed with an error that names the line, records the
    line it refused, and answers a family of lines from a prefix reply unless
    a reply for the whole line is registered."""
    var host = FakeHost(0)
    var failure = _run_failure(host, Cmd("/bin/surprise").arg("x"))
    assert_true(Bool(failure))
    assert_equal(failure.value().text(), "fake host: unexpected command /bin/surprise x")
    assert_true(failure.value().kind == HostErrorKind.OTHER)
    var calls = host.calls()
    assert_equal(len(calls), 1)
    assert_equal(len(calls[0]), 2)
    assert_equal(calls[0][0], "/bin/surprise")
    assert_equal(calls[0][1], "x")
    host.clear_calls()
    assert_equal(len(host.calls()), 0)
    # Prefix replies answer a family of lines; an exact reply wins.
    host.reply_prefix(List[String]("/bin/fam"), 0, "any")
    host.reply(List[String]("/bin/fam", "one"), 5, "one")
    assert_equal(host.run(Cmd("/bin/fam").arg("two")).stdout, "any")
    assert_equal(host.run(Cmd("/bin/fam").arg("one")).code, 5)
    assert_equal(host.run(Cmd("/bin/fam")).stdout, "any")
    print("  test_the_fake_runner_refuses_what_it_was_not_told: PASS")


def test_the_fake_tree_makes_parents_and_can_deny_reads() raises:
    """A fake mkdir makes every parent that is missing (as root's 0755), a
    write is a stat away, a denied read fails with permission denied while the
    file is still there, and a remove is quiet."""
    var host = FakeHost(0)
    assert_equal(host.euid(), 0)
    assert_equal(host.egid(), 0)
    host.mkdir("/a/b/c", 0o700, Ids(1, 2))
    var paths = host.paths()
    assert_equal(len(paths), 3)
    assert_equal(paths[0], "/a")
    assert_equal(paths[1], "/a/b")
    assert_equal(paths[2], "/a/b/c")
    assert_equal(host.node("/a").value().mode, 0o755)
    assert_equal(host.node("/a/b/c").value().mode, 0o700)
    assert_equal(host.node("/a/b/c").value().uid, 1)
    assert_equal(host.node("/a/b/c").value().gid, 2)
    host.write("/a/f", 0o600, Ids(0, 0), _b("x"))
    assert_equal(host.stat("/a/f").value().size, 1)
    host.deny_read("/a/f")
    var denied = _read_failure(host, "/a/f")
    assert_true(denied.value().kind == HostErrorKind.PERMISSION_DENIED)
    assert_equal(denied.value().text(), "permission denied")
    assert_false(Bool(host.read("/a/none")))
    host.remove("/a/f")
    assert_false(Bool(host.stat("/a/f")))
    host.remove("/a/f")
    print("  test_the_fake_tree_makes_parents_and_can_deny_reads: PASS")


def test_the_fake_can_hold_a_link_and_a_command_can_leave_a_file() raises:
    """A link is a node of kind other, and an effect leaves its file only when
    its own command runs, with the mode, owner and bytes it was given."""
    var host = FakeHost(0)
    host.put_link("/l")
    assert_equal(host.stat("/l").value().kind, Kind.OTHER)
    host.reply(List[String]("/bin/make"), 0, "")
    host.reply(List[String]("/bin/other"), 0, "")
    host.effect(List[String]("/bin/make"), "/made", 0o600, Ids(1, 2), _b("data"))
    _ = host.run(Cmd("/bin/other"))
    assert_false(Bool(host.node("/made")))
    _ = host.run(Cmd("/bin/make"))
    var made = host.node("/made").value()
    assert_equal(made.kind, Kind.FILE)
    assert_equal(made.mode, 0o600)
    assert_equal(made.uid, 1)
    assert_equal(made.gid, 2)
    assert_true(made.bytes == _b("data"))
    print("  test_the_fake_can_hold_a_link_and_a_command_can_leave_a_file: PASS")


def test_the_fake_resolves_symbolic_links() raises:
    """A link in the middle of a path is replaced by its target, the part that
    does not exist is kept, and a loop of links is an error rather than a
    hang."""
    var host = FakeHost(0)
    host.put_symlink("/users/op/archives", "/store/real")
    host.put_symlink("/store/real/inner", "/elsewhere")
    assert_equal(host.canonical("/plain/path"), "/plain/path")
    assert_equal(host.canonical("/"), "/")
    assert_equal(host.canonical("/users/op/archives/x"), "/store/real/x")
    assert_equal(host.canonical("/users/op/archives/inner/y"), "/elsewhere/y")
    host.put_symlink("/loop/a", "/loop/b")
    host.put_symlink("/loop/b", "/loop/a")
    var said = String()
    try:
        _ = host.canonical("/loop/a")
    except e:
        said = e.text()
    assert_equal(said, "fake host: too many symbolic links")
    print("  test_the_fake_resolves_symbolic_links: PASS")


def test_the_fake_node_hides_contents_and_reads_like_the_real_host() raises:
    """A node's text holds the length of its bytes and not the bytes; a read
    of a file above the limit is file-too-large, a read of a link is refused,
    and a denied read is permission denied."""
    var host = FakeHost(0)
    host.put_file("/s", 0o600, Ids(0, 0), _b("TOPSECRET"))
    var shown = String(host.node("/s").value())
    assert_false("TOPSECRET" in shown)
    assert_true("9 bytes" in shown and "0600" in shown)
    assert_equal(shown, "Node { kind: File, mode: 0600, uid: 0, gid: 0, bytes: 9 bytes }")
    assert_true(host.read_limited("/s", 9).value() == _b("TOPSECRET"))
    var big = _limited_failure(host, "/s", 8)
    assert_true(big.value().kind == HostErrorKind.FILE_TOO_LARGE)
    assert_equal(big.value().text(), "file too large")
    assert_false(Bool(host.read_limited("/none", 8)))
    host.put_link("/l")
    var linked = _read_failure(host, "/l")
    assert_true("refused" in linked.value().text())
    assert_equal(linked.value().text(), "fake host: refused: a symbolic link")
    host.deny_read("/s")
    var denied = _read_failure(host, "/s")
    assert_true(denied.value().kind == HostErrorKind.PERMISSION_DENIED)
    print("  test_the_fake_node_hides_contents_and_reads_like_the_real_host: PASS")


def test_the_fake_answers_the_lookups_of_root_and_of_the_users_it_is_given() raises:
    """`getent` of root is answered from the start; `add_user` registers a
    user and its group, with the id as uid and gid."""
    var host = FakeHost(0)
    var root = host.run(Cmd(GETENT).arg("passwd").arg("root"))
    assert_equal(root.code, 0)
    assert_equal(root.stdout, "root:x:0:0:root:/root:/bin/sh\n")
    assert_equal(root.stderr, "")
    assert_equal(host.run(Cmd(GETENT).arg("group").arg("root")).stdout, "root:x:0:\n")
    host.add_user("svc", 900)
    assert_equal(host.run(Cmd(GETENT).arg("passwd").arg("svc")).stdout, "svc:x:900:900::/nonexistent:/usr/sbin/nologin\n")
    assert_equal(host.run(Cmd(GETENT).arg("group").arg("svc")).stdout, "svc:x:900:\n")
    # A second registration of a name replaces the first.
    host.add_user("svc", 901)
    assert_equal(host.run(Cmd(GETENT).arg("group").arg("svc")).stdout, "svc:x:901:\n")
    var failure = _run_failure(host, Cmd(GETENT).arg("passwd").arg("nobody-such"))
    assert_true(Bool(failure))
    var other = FakeHost(1000)
    assert_equal(other.euid(), 1000)
    assert_equal(other.egid(), 1000)
    print("  test_the_fake_answers_the_lookups_of_root_and_of_the_users_it_is_given: PASS")


def test_a_reply_registered_again_replaces_the_one_before() raises:
    """An exact reply and a prefix reply for the same words are each replaced
    by the next one registered; the others stay."""
    var host = FakeHost(0)
    host.reply(List[String]("/bin/a"), 1, "first")
    host.reply(List[String]("/bin/b"), 2, "b")
    host.reply(List[String]("/bin/a"), 3, "second")
    assert_equal(host.run(Cmd("/bin/a")).code, 3)
    assert_equal(host.run(Cmd("/bin/a")).stdout, "second")
    assert_equal(host.run(Cmd("/bin/b")).code, 2)
    host.reply_prefix(List[String]("/bin/p"), 1, "one")
    host.reply_prefix(List[String]("/bin/p"), 4, "two")
    assert_equal(host.run(Cmd("/bin/p").arg("z")).code, 4)
    assert_equal(host.run(Cmd("/bin/p").arg("z")).stdout, "two")
    # A prefix of the arguments is not a prefix of a longer program name.
    var failure = _run_failure(host, Cmd("/bin/pp"))
    assert_true(Bool(failure))
    print("  test_a_reply_registered_again_replaces_the_one_before: PASS")


def test_the_fake_stat_reports_what_it_holds_and_what_it_is_told_to_deny() raises:
    """`stat` gives kind, mode, owner and size of a node, nothing for a gap,
    and permission denied for a path that was denied; a write replaces a file
    whole."""
    var host = FakeHost(0)
    host.put_dir("/d", 0o750, Ids(3, 4))
    host.put_file("/d/f", 0o640, Ids(5, 6), _b("hello"))
    assert_true(host.stat("/d").value() == Meta(Kind.DIR, 0o750, 3, 4, 0))
    assert_true(host.stat("/d/f").value() == Meta(Kind.FILE, 0o640, 5, 6, 5))
    assert_false(Bool(host.stat("/d/none")))
    host.deny_stat("/d/f")
    var said = String()
    try:
        _ = host.stat("/d/f")
    except e:
        said = e.text()
        assert_true(e.kind == HostErrorKind.PERMISSION_DENIED)
    assert_equal(said, "permission denied")
    # The read is not the stat: a path denied to stat can still be read.
    assert_true(host.read("/d/f").value() == _b("hello"))
    host.write("/d/f", 0o600, Ids(7, 8), _b("hi"))
    var node = host.node("/d/f").value()
    assert_true(node.bytes == _b("hi"))
    assert_equal(node.mode, 0o600)
    assert_equal(node.uid, 7)
    assert_true(node == Node(Kind.FILE, 0o600, 7, 8, _b("hi")))
    assert_true(node != Node(Kind.FILE, 0o600, 7, 8, _b("ho")))
    assert_true(node != Node(Kind.DIR, 0o600, 7, 8, _b("hi")))
    host.mkdir("/d", 0o700, Ids(9, 9))
    assert_equal(host.node("/d").value().mode, 0o700)
    assert_equal(len(host.paths()), 2)
    print("  test_the_fake_stat_reports_what_it_holds_and_what_it_is_told_to_deny: PASS")


def main() raises:
    test_the_fake_runner_refuses_what_it_was_not_told()
    test_the_fake_tree_makes_parents_and_can_deny_reads()
    test_the_fake_can_hold_a_link_and_a_command_can_leave_a_file()
    test_the_fake_resolves_symbolic_links()
    test_the_fake_node_hides_contents_and_reads_like_the_real_host()
    test_the_fake_answers_the_lookups_of_root_and_of_the_users_it_is_given()
    test_a_reply_registered_again_replaces_the_one_before()
    test_the_fake_stat_reports_what_it_holds_and_what_it_is_told_to_deny()
    print("test_fake: PASS")
