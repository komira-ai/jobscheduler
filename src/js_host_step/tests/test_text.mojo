# =============================================================================
# test_text.mojo: the text the layer writes and reads that the Rust tests reach
# only through the operating system: the lossy decoding of a program's output
# (Rust's `String::from_utf8_lossy`), the quoting of a string in the text of a
# command, and the links `canonical` follows.
#
# These tests are new in the Mojo port: the Rust crate gets its lossy decoding
# from the standard library and its string quoting from `Debug`.
# =============================================================================

from std.os import makedirs, remove, rmdir, symlink
from std.os.path import isdir, islink, realpath
from std.os import listdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from libc.path_calls import lstat

from libc.process_calls import geteuid

from js_host_step import (
    Account,
    Cmd,
    FakeHost,
    GETENT,
    HostError,
    HostErrorKind,
    Ids,
    Kind,
    Meta,
    RealHost,
    ids,
    lossy_utf8,
)


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _f(count: Int) -> String:
    """`count` replacement characters."""
    return String(chr(0xFFFD)) * count


def _remove_tree(path: String):
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _canonical_failure(host: RealHost, path: String) -> Optional[HostError]:
    try:
        _ = host.canonical(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_valid_text_is_decoded_unchanged() raises:
    """ASCII and one, two, three and four byte characters read as they are."""
    assert_equal(lossy_utf8(_bytes(0x61, 0x62)), "ab")
    assert_equal(lossy_utf8(_bytes(0xC3, 0xA9)), chr(0xE9))
    assert_equal(lossy_utf8(_bytes(0xE2, 0x82, 0xAC)), chr(0x20AC))
    assert_equal(lossy_utf8(_bytes(0xF0, 0x9F, 0x98, 0x80)), chr(0x1F600))
    assert_equal(lossy_utf8(_bytes(0xE1, 0x80, 0x80, 0xEE, 0x80, 0x80)), chr(0x1000) + chr(0xE000))
    assert_equal(lossy_utf8(_bytes(0xF1, 0x80, 0x80, 0x80, 0xF4, 0x80, 0x80, 0x80)), chr(0x40000) + chr(0x100000))
    assert_equal(lossy_utf8(List[UInt8]()), "")
    print("  test_valid_text_is_decoded_unchanged: PASS")


def test_each_maximal_invalid_run_is_one_replacement() raises:
    """A byte that cannot start a character, a character cut short and a
    sequence of the wrong range (overlong, a surrogate, above U+10FFFF) each
    read as one U+FFFD, and the text after it is kept."""
    assert_equal(lossy_utf8(_bytes(0x61, 0xFF, 0x62)), "a" + _f(1) + "b")
    assert_equal(lossy_utf8(_bytes(0x80, 0x61)), _f(1) + "a")
    assert_equal(lossy_utf8(_bytes(0xC0, 0xAF)), _f(2))
    assert_equal(lossy_utf8(_bytes(0xE2, 0x82)), _f(1))
    assert_equal(lossy_utf8(_bytes(0xE2, 0x82, 0x61)), _f(1) + "a")
    assert_equal(lossy_utf8(_bytes(0xE0, 0x80, 0x80)), _f(3))
    assert_equal(lossy_utf8(_bytes(0xED, 0xA0, 0x80)), _f(3))
    assert_equal(lossy_utf8(_bytes(0xF0, 0x80, 0x80, 0x80)), _f(4))
    assert_equal(lossy_utf8(_bytes(0xF4, 0x90, 0x80, 0x80)), _f(4))
    assert_equal(lossy_utf8(_bytes(0xF0, 0x9F, 0x98)), _f(1))
    assert_equal(lossy_utf8(_bytes(0xF5, 0x80)), _f(2))
    print("  test_each_maximal_invalid_run_is_one_replacement: PASS")


def test_a_command_is_written_with_the_escapes_of_rust_debug() raises:
    """A quote, a backslash, a line end, a carriage return, a tab and another
    control character in a command's text are escaped as Rust's `Debug` does;
    text that is not ASCII is kept."""
    var cmd = Cmd("/bin/x").arg('a"b').arg("c\\d").arg("e\nf\rg\th").arg(chr(1) + chr(127)).arg(chr(0xE9))
    assert_equal(
        String(cmd),
        'Cmd { program: "/bin/x", args: ["a\\"b", "c\\\\d", "e\\nf\\rg\\th", "\\u{1}\\u{7f}", "' + chr(0xE9) + '"] }',
    )
    assert_equal(String(Cmd("/bin/x").arg(chr(0x1F))), 'Cmd { program: "/bin/x", args: ["\\u{1f}"] }')
    assert_equal(String(Cmd("/bin/x").arg(chr(0x10))), 'Cmd { program: "/bin/x", args: ["\\u{10}"] }')
    print("  test_a_command_is_written_with_the_escapes_of_rust_debug: PASS")


def test_canonical_follows_relative_and_dotdot_links_and_gives_up_on_a_loop() raises:
    """A relative link and a `..` in a link's target are followed from the
    link's own directory, a path through a link that leaves the root reads as
    the root, a loop of links is an error, and the host of `/` answers a path
    of the machine."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    makedirs(dir + "/a/b")
    makedirs(dir + "/a/c")
    symlink("../c", dir + "/a/b/up")
    symlink("b/up/./", dir + "/a/rel")
    assert_equal(host.canonical("/a/b/up"), "/a/c")
    assert_equal(host.canonical("/a/rel/x"), "/a/c/x")
    assert_equal(host.canonical("/a/b/../b/up"), "/a/c")
    symlink("/", dir + "/out")
    assert_equal(host.canonical("/out/proc/self"), "/")
    symlink("loop", dir + "/loop")
    assert_true(Bool(_canonical_failure(host, "/loop")))
    assert_true("symbolic links" in _canonical_failure(host, "/loop").value().text())
    var machine = RealHost()
    assert_equal(machine.canonical("/proc"), "/proc")
    assert_equal(machine.canonical("/proc/definitely-not-there/x"), "/proc/definitely-not-there/x")
    _remove_tree(dir)
    print("  test_canonical_follows_relative_and_dotdot_links_and_gives_up_on_a_loop: PASS")


def _read_failure(host: RealHost, path: String) -> Optional[HostError]:
    try:
        _ = host.read(path)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_a_link_directly_below_the_root_is_named_as_a_link() raises:
    """A link in the first directory of a path (one that leads nowhere and one
    that leads to a directory) is refused as a link, not as a file in the
    place of a directory."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    makedirs(dir + "/real")
    symlink(dir + "/real", dir + "/lead")
    symlink("/nowhere/at/all", dir + "/dangling")
    assert_equal(
        _read_failure(host, "/lead/f").value().text(),
        "refused: /lead/f: lead is a symbolic link; give the real path",
    )
    assert_equal(
        _read_failure(host, "/dangling/f").value().text(),
        "refused: /dangling/f: dangling is a symbolic link; give the real path",
    )
    # A link to a directory that the host made, as the README of the package does.
    var owner = Ids(Int(lstat(dir).value().uid), Int(lstat(dir).value().gid))
    host.mkdir("/etc/x", 0o750, owner)
    host.write("/etc/x/f", 0o640, owner, _bytes(0x61))
    symlink("/etc/x", dir + "/link")
    assert_equal(
        _read_failure(host, "/link/f").value().text(),
        "refused: /link/f: link is a symbolic link; give the real path",
    )
    _remove_tree(dir)
    print("  test_a_link_directly_below_the_root_is_named_as_a_link: PASS")


def test_an_id_is_read_as_rust_reads_a_u32() raises:
    """A plus sign is allowed, an empty or signed-only number, a letter or a
    number above 4294967295 is no id, and the largest id is read."""
    var host = FakeHost(0)
    host.reply([GETENT, "group", "g"], 0, "g:x:7:\n")
    var cases = ["+5", "+", "", "-1", "1x", "4294967296", "99999999999999999999", "4294967295"]
    var want = [5, -1, -1, -1, -1, -1, -1, 4294967295]
    for i in range(len(cases)):
        host.reply([GETENT, "passwd", "u"], 0, "u:x:" + cases[i] + ":1\n")
        var found = ids(host, Account("u", "g"))
        if want[i] < 0:
            assert_true(not found)
        else:
            assert_equal(found.value().uid, want[i])
    print("  test_an_id_is_read_as_rust_reads_a_u32: PASS")


def test_a_prefix_longer_than_the_command_does_not_answer_it() raises:
    """A prefix reply of two words does not answer a one-word command."""
    var host = FakeHost(0)
    host.reply_prefix(["/bin/a", "b"], 0, "x")
    var said = String()
    try:
        _ = host.run(Cmd("/bin/a"))
    except e:
        said = e.text()
    assert_equal(said, "fake host: unexpected command /bin/a")
    print("  test_a_prefix_longer_than_the_command_does_not_answer_it: PASS")


def test_a_meta_is_written_with_its_facts() raises:
    """The text of a meta names kind, mode, owner and size."""
    assert_equal(
        String(Meta(Kind.DIR, 0o750, 1, 2, 3)), "Meta { kind: Dir, mode: 0750, uid: 1, gid: 2, size: 3 }"
    )
    print("  test_a_meta_is_written_with_its_facts: PASS")


def test_a_name_the_system_rejects_is_an_error_of_every_operation() raises:
    """A path with a NUL byte cannot reach the system: stat, read and remove
    fail with an error, and so does a program of that name."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var bad = "/x" + chr(0) + "y"
    var said = List[String]()
    try:
        _ = host.stat(bad)
    except e:
        said.append(e.text())
    try:
        _ = host.read(bad)
    except e:
        said.append(e.text())
    try:
        host.remove(bad)
    except e:
        said.append(e.text())
    try:
        _ = host.run(Cmd(bad))
    except e:
        said.append(e.text())
    assert_equal(len(said), 4)
    for text in said:
        assert_true(text.byte_length() > 0)
    _remove_tree(dir)
    print("  test_a_name_the_system_rejects_is_an_error_of_every_operation: PASS")


def test_giving_a_file_to_another_user_is_refused_unless_root() raises:
    """Without root a write or a mkdir for another user fails as permission
    denied (the owner cannot be changed); with root it is done."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var me = Ids(Int(lstat(dir).value().uid), Int(lstat(dir).value().gid))
    var other = Ids(me.uid + 1, me.gid)
    var wrote = String()
    var made = String()
    try:
        host.write("/f", 0o600, other, _bytes(0x61))
    except e:
        assert_true(e.kind == HostErrorKind.PERMISSION_DENIED)
        wrote = e.text()
    try:
        host.mkdir("/d", 0o700, other)
    except e:
        assert_true(e.kind == HostErrorKind.PERMISSION_DENIED)
        made = e.text()
    if Int(geteuid()) == 0:
        assert_equal(wrote, "")
    else:
        assert_true("EPERM" in wrote and "EPERM" in made)
    _remove_tree(dir)
    print("  test_giving_a_file_to_another_user_is_refused_unless_root: PASS")


def main() raises:
    test_valid_text_is_decoded_unchanged()
    test_each_maximal_invalid_run_is_one_replacement()
    test_a_command_is_written_with_the_escapes_of_rust_debug()
    test_canonical_follows_relative_and_dotdot_links_and_gives_up_on_a_loop()
    test_a_link_directly_below_the_root_is_named_as_a_link()
    test_an_id_is_read_as_rust_reads_a_u32()
    test_a_prefix_longer_than_the_command_does_not_answer_it()
    test_a_meta_is_written_with_its_facts()
    test_a_name_the_system_rejects_is_an_error_of_every_operation()
    test_giving_a_file_to_another_user_is_refused_unless_root()
    print("test_text: PASS")
