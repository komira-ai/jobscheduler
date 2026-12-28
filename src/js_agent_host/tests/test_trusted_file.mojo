# =============================================================================
# test_trusted_file.mojo: reading a file the host trusts
# (js_agent_host.trusted_file).
#
# Ports the tests of crates/js-agent/src/trusted_file.rs
# (`a_file_is_read_only_when_it_keeps_every_rule`,
# `each_bit_is_judged_alone_and_the_cap_is_inclusive`,
# `a_directory_its_group_or_others_can_write_is_refused`,
# `the_directory_of_a_bare_file_name_is_the_current_one`,
# `a_file_longer_than_its_reported_length_is_refused`) on real files in a
# scratch directory made by `mkdtemp` and resolved with `realpath`. A file of
# another owner is shown by asking for the owner `geteuid() + 1`, which needs
# no privilege.
#
# Catches: a secret that group or others may read, a link followed, a pipe or
# a directory read, a cap off by one or applied to the reported length only, a
# file of another user trusted, a directory that group or others can write
# trusted, a file that is not text returned, one permission bit missed by a
# mask, and a bare file name whose directory is not the current one.
# =============================================================================

from std.ffi import external_call
from std.os import mkdir
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.process_calls import geteuid

from js_agent_host.seams import read_descriptor
from js_agent_host.trusted_file import (
    NOT_WRITABLE_BY_OTHERS,
    SECRET,
    Rule,
    TrustedFileError,
    TrustedRefusal,
    directory_of,
    read_trusted,
)

comptime SECRET_SAYS = "not owned by the expected user, or readable or writable by group or others"
comptime LIST_SAYS = "not owned by the expected user, or writable by group or others"
comptime DIRECTORY_SAYS = "its directory is not owned by the expected user, or is writable by group or others"
comptime TOO_LARGE = "larger than the size cap"


def _symlink(target: String, link: String) raises:
    """Make `link` a symbolic link to `target`."""
    var t = target
    var l = link
    # SAFETY: `t` and `l` own NUL-terminated paths that outlive this
    # synchronous call; symlink reads both and keeps no pointer.
    var rc = external_call["symlink", Int32](
        t.as_c_string_slice().unsafe_ptr(), l.as_c_string_slice().unsafe_ptr()
    )
    if rc != 0:
        raise Error("test: symlink failed for '" + link + "'")


def _me() -> UInt32:
    """The user running the test."""
    return UInt32(Int(geteuid()))


def _chmod(path: String, mode: Int) raises:
    """Give `path` exactly `mode`."""
    var p = path
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; chmod reads it and keeps no pointer.
    var rc = external_call["chmod", Int32](
        p.as_c_string_slice().unsafe_ptr(), Int32(mode)
    )
    if rc != 0:
        raise Error("test: chmod failed for '" + path + "'")


def _scratch() raises -> String:
    """A new private directory, as its real path."""
    var dir = realpath(mkdtemp())
    _chmod(dir, 0o700)
    return dir^


def _write_bytes(path: String, bytes: List[UInt8]) raises:
    """Write `bytes` to `path`."""
    with open(path, "w") as f:
        f.write_bytes(Span(bytes))


def _file(dir: String, name: String, text: String, mode: Int) raises -> String:
    """The file `name` in the private directory `dir`, holding `text` at
    `mode`."""
    _chmod(dir, 0o700)
    var path = dir + "/" + name
    with open(path, "w") as f:
        f.write(text)
    _chmod(path, mode)
    return path^


def _error(
    path: String, owner: UInt32, rule: Rule, cap: UInt64
) -> Optional[TrustedFileError]:
    """The refusal of the file, or nothing when it is read."""
    try:
        _ = read_trusted(path, owner, rule, cap)
    except e:
        return Optional[TrustedFileError](e^)
    return None


def _refusal(path: String, owner: UInt32, rule: Rule, cap: UInt64) -> String:
    """The text of the refusal of the file; `read` when it is read."""
    var e = _error(path, owner, rule, cap)
    if e:
        return e.value().message.copy()
    return String("read")


def _repeat(ch: String, n: Int) -> String:
    """`ch` `n` times."""
    var out = String()
    for _ in range(n):
        out += ch
    return out^


# ---- the rules, one by one ----------------------------------------------------


def test_a_file_that_keeps_every_rule_is_read() raises:
    """A private file of the expected owner is read whole, under either rule.

    Catches: a reader that refuses the file all the rules allow."""
    var dir = _scratch()
    var ok = _file(dir, "ok", "line\n", 0o600)
    assert_equal(read_trusted(ok, _me(), SECRET, 16), "line\n")
    assert_equal(read_trusted(ok, _me(), NOT_WRITABLE_BY_OTHERS, 16), "line\n")


def test_a_file_owned_by_another_user_is_refused() raises:
    """Asked for the owner `geteuid() + 1`, a file of this user is refused with
    the owner-or-mode text of its rule, of either rule, and the kind says so.

    Catches: an owner check that is missing or compares the wrong way, so
    another user's file is trusted."""
    var dir = _scratch()
    var ok = _file(dir, "ok", "line\n", 0o600)
    var other = _me() + 1
    assert_equal(_refusal(ok, other, SECRET, 16), SECRET_SAYS)
    assert_equal(_refusal(ok, other, NOT_WRITABLE_BY_OTHERS, 16), LIST_SAYS)
    var e = _error(ok, other, SECRET, 16)
    assert_true(e.value().kind == TrustedRefusal.OWNER_OR_MODE)
    # The same file is read for its own owner.
    assert_equal(_refusal(ok, _me(), SECRET, 16), "read")


def test_the_owner_one_below_is_refused_too() raises:
    """The owner `geteuid() - 1` (wrapping at 0) is refused, so the check is
    one of equality and not of an order.

    Catches: an owner check written as `<=` or `>=`."""
    var dir = _scratch()
    var ok = _file(dir, "ok", "line\n", 0o600)
    assert_equal(_refusal(ok, _me() - 1, SECRET, 16), SECRET_SAYS)


def test_a_secret_that_group_or_others_can_read_is_refused() raises:
    """A mode of 0644 passes a list rule and fails the secret rule, naming
    the secret's own words.

    Catches: the secret rule applied as the list rule."""
    var dir = _scratch()
    var shared = _file(dir, "shared", "line\n", 0o644)
    assert_equal(read_trusted(shared, _me(), NOT_WRITABLE_BY_OTHERS, 16), "line\n")
    assert_equal(_refusal(shared, _me(), SECRET, 16), SECRET_SAYS)


def test_a_list_that_group_can_write_is_refused() raises:
    """A mode of 0620 fails the list rule in the list's own words.

    Catches: a list rule that lets a group-writable file through."""
    var dir = _scratch()
    var writable = _file(dir, "writable", "line\n", 0o620)
    assert_equal(_refusal(writable, _me(), NOT_WRITABLE_BY_OTHERS, 16), LIST_SAYS)


def test_each_permission_bit_is_judged_alone() raises:
    """Each bit of group and of others alone (and the owner's own two modes):
    a secret takes 0600 and 0400 only, a list refuses the two write bits only.

    Catches: a mask that misses one bit, such as a world-readable secret."""
    var dir = _scratch()
    var modes: List[Int] = [0o600, 0o400, 0o640, 0o620, 0o610, 0o604, 0o602, 0o601]
    var secret_ok: List[Bool] = [True, True, False, False, False, False, False, False]
    var list_ok: List[Bool] = [True, True, True, False, True, True, False, True]
    for i in range(len(modes)):
        var path = _file(dir, "m" + String(i), "line\n", modes[i])
        var as_secret = _refusal(path, _me(), SECRET, 5)
        var as_list = _refusal(path, _me(), NOT_WRITABLE_BY_OTHERS, 5)
        assert_equal(as_secret, "read" if secret_ok[i] else SECRET_SAYS, String(modes[i]))
        assert_equal(as_list, "read" if list_ok[i] else LIST_SAYS, String(modes[i]))


def test_the_cap_is_inclusive() raises:
    """A file of exactly the cap is read, one byte more is refused, and a cap
    of 0 refuses a file of one byte and reads an empty one.

    Catches: a cap off by one in either direction."""
    var dir = _scratch()
    var five = _file(dir, "five", "12345", 0o600)
    assert_equal(read_trusted(five, _me(), SECRET, 5), "12345")
    assert_equal(_refusal(five, _me(), SECRET, 4), TOO_LARGE)
    var e = _error(five, _me(), SECRET, 4)
    assert_true(e.value().kind == TrustedRefusal.TOO_LARGE)
    var none = _file(dir, "none", "", 0o600)
    assert_equal(read_trusted(none, _me(), SECRET, 0), "")
    var one = _file(dir, "one", "x", 0o600)
    assert_equal(_refusal(one, _me(), SECRET, 0), TOO_LARGE)


def test_a_read_of_a_descriptor_stops_at_its_cap() raises:
    """`read_descriptor` with a cap of 4 gives the first 4 bytes of a
    10-byte file, and with a cap above its length the whole of it: the read
    `read_trusted` makes asks for one byte past the cap, so a file that grew
    after its length was checked is seen as larger, not cut to the cap.

    Catches: a read that ignores its cap, or stops short of the end."""
    var dir = _scratch()
    var path = _file(dir, "ten", "0123456789", 0o600)
    var fd = openat(at_cwd(), path, OpenFlags.READ_ONLY)
    var four = read_descriptor(fd.raw(), 4)
    assert_equal(String(unsafe_from_utf8=Span(four)), "0123")
    var whole = read_descriptor(fd.raw(), 64)
    assert_equal(String(unsafe_from_utf8=Span(whole)), "0123456789")
    # The descriptor stays open until both reads are done.
    _ = fd^


def test_a_directory_the_agent_cannot_list_is_judged_by_owner_and_mode() raises:
    """A file in a directory of mode 0100 (search only: the owner can reach
    the file but not list the directory) is read: the directory is judged by
    its owner and mode, as Rust's `fs::metadata` judges it, without being
    opened for reading.

    Catches: a directory check that opens the directory to read it and so
    refuses one that can only be searched."""
    var dir = _scratch()
    var path = _file(dir, "inside", "line\n", 0o600)
    _chmod(dir, 0o100)
    var text = String()
    try:
        text = read_trusted(path, _me(), SECRET, 16)
    except e:
        _chmod(dir, 0o700)
        raise Error(e.message)
    _chmod(dir, 0o700)
    assert_equal(text, "line\n")


# ---- what the file is -------------------------------------------------------------


def test_a_link_is_refused_with_the_kind_link() raises:
    """A symbolic link to a good file is not followed: the open fails and the
    kind is LINK.

    Catches: a link followed, which lets a file other than the one checked be
    read."""
    var dir = _scratch()
    var ok = _file(dir, "ok", "line\n", 0o600)
    var link = dir + "/link"
    _symlink(ok, link)
    var e = _error(link, _me(), SECRET, 16)
    assert_true(Bool(e))
    assert_true(e.value().kind == TrustedRefusal.LINK)
    assert_true(e.value().message.byte_length() > 0)
    assert_false("line" in e.value().message)


def test_a_directory_is_not_a_regular_file() raises:
    """A directory as the file is refused as `not a regular file`.

    Catches: a directory read as a file."""
    var dir = _scratch()
    var sub = dir + "/sub"
    mkdir(sub, 0o700)
    assert_equal(_refusal(sub, _me(), SECRET, 16), "not a regular file")
    var e = _error(sub, _me(), SECRET, 16)
    assert_true(e.value().kind == TrustedRefusal.NOT_REGULAR)


def test_a_missing_file_is_a_system_refusal() raises:
    """A path that is not there is refused with the kind SYSTEM and a text that
    is not one of the rule texts.

    Catches: an open failure that is reported as a rule or not reported."""
    var dir = _scratch()
    var e = _error(dir + "/absent", _me(), SECRET, 16)
    assert_true(Bool(e))
    assert_true(e.value().kind == TrustedRefusal.SYSTEM)
    assert_true(e.value().message != SECRET_SAYS)
    assert_true(e.value().message.byte_length() > 0)


def test_a_pipe_is_refused_without_blocking() raises:
    """A named pipe nobody writes to is opened without blocking and refused as
    not a regular file.

    Catches: an open that waits for a writer forever, or a pipe read."""
    var dir = _scratch()
    var fifo = dir + "/fifo"
    var p = fifo
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; mkfifo reads it and keeps no pointer.
    var rc = external_call["mkfifo", Int32](
        p.as_c_string_slice().unsafe_ptr(), Int32(0o600)
    )
    assert_equal(Int(rc), 0)
    assert_equal(_refusal(fifo, _me(), SECRET, 16), "not a regular file")


# ---- the directory --------------------------------------------------------------


def test_a_directory_group_or_others_can_write_is_refused() raises:
    """A directory that group alone, or others alone, can write is refused in
    the directory's words, and the kind says so.

    Catches: a parent check that looks at one of the two."""
    for mode in [0o720, 0o702, 0o777]:
        var dir = _scratch()
        var path = _file(dir, "inside", "line\n", 0o600)
        _chmod(dir, mode)
        assert_equal(_refusal(path, _me(), SECRET, 16), DIRECTORY_SAYS, String(mode))
        var e = _error(path, _me(), SECRET, 16)
        assert_true(e.value().kind == TrustedRefusal.DIRECTORY)
        _chmod(dir, 0o700)


def test_a_directory_group_or_others_can_read_is_trusted() raises:
    """A directory of mode 0755 (read and search for others, no write) is
    fine.

    Catches: a directory rule that refuses every bit of group and others."""
    var dir = _scratch()
    var path = _file(dir, "inside", "line\n", 0o600)
    _chmod(dir, 0o755)
    assert_equal(read_trusted(path, _me(), SECRET, 16), "line\n")
    _chmod(dir, 0o700)


def test_the_directory_is_judged_after_the_file_and_the_cap() raises:
    """A file that breaks its own rule is refused in the file's words even
    when its directory is open, and so is one over its cap: the order is the
    file, the cap, the directory.

    Catches: the rules judged in another order, so the text names another
    cause than the first one."""
    var dir = _scratch()
    var shared = _file(dir, "shared", "line\n", 0o644)
    _chmod(dir, 0o777)
    assert_equal(_refusal(shared, _me(), SECRET, 16), SECRET_SAYS)
    var ok = _file(dir, "ok", "line\n", 0o600)
    _chmod(dir, 0o777)
    assert_equal(_refusal(ok, _me(), SECRET, 2), TOO_LARGE)
    _chmod(dir, 0o700)


def test_a_directory_reached_through_a_link_is_followed() raises:
    """The directory of the file is looked at with links followed: a file
    reached through a linked directory of this user is read.

    Catches: a directory check that fails on a link."""
    var dir = _scratch()
    var real = dir + "/real"
    mkdir(real, 0o700)
    _ = _file(real, "inside", "line\n", 0o600)
    _symlink(real, dir + "/via")
    assert_equal(read_trusted(dir + "/via/inside", _me(), SECRET, 16), "line\n")


# ---- the text -------------------------------------------------------------------


def test_a_file_that_is_not_utf8_is_refused() raises:
    """A file of bytes that are not UTF-8 is refused with the kind NOT_TEXT and
    the text `not UTF-8 text`.

    Catches: a binary file returned as text."""
    var dir = _scratch()
    var path = dir + "/binary"
    var raw = List[UInt8]()
    raw.append(UInt8(0xFF))
    raw.append(UInt8(0xFE))
    _write_bytes(path, raw)
    _chmod(path, 0o600)
    assert_equal(_refusal(path, _me(), SECRET, 16), "not UTF-8 text")
    var e = _error(path, _me(), SECRET, 16)
    assert_true(e.value().kind == TrustedRefusal.NOT_TEXT)


def test_an_empty_file_is_read_as_the_empty_text() raises:
    """A file of no byte is read as the empty text.

    Catches: an empty file refused as too large or as not text."""
    var dir = _scratch()
    var path = _file(dir, "empty", "", 0o600)
    assert_equal(read_trusted(path, _me(), SECRET, 16), "")


def test_a_refusal_never_holds_a_byte_of_the_file() raises:
    """Every refusal of a file that holds `s3cret` leaves the text out.

    Catches: an error text that quotes the content of a secret."""
    var dir = _scratch()
    var shared = _file(dir, "shared", "s3cret", 0o644)
    assert_false("s3cret" in _refusal(shared, _me(), SECRET, 16))
    assert_false("s3cret" in _refusal(shared, _me() + 1, SECRET, 16))
    var ok = _file(dir, "ok", "s3cret", 0o600)
    assert_false("s3cret" in _refusal(ok, _me(), SECRET, 2))
    assert_equal(_refusal(ok, _me(), SECRET, 6), "read")


def test_a_large_file_is_read_whole_up_to_the_cap() raises:
    """A file of 70000 bytes is read whole with a cap of 70000 (more than one
    read of the descriptor), and refused with 69999.

    Catches: a loop that stops after the first chunk."""
    var dir = _scratch()
    var text = _repeat("ab", 35000)
    var path = _file(dir, "big", text, 0o600)
    assert_equal(read_trusted(path, _me(), SECRET, 70000), text)
    assert_equal(_refusal(path, _me(), SECRET, 69999), TOO_LARGE)


# ---- the rules as values ---------------------------------------------------------


def test_the_two_rules_forbid_the_bits_and_say_so() raises:
    """The list rule forbids 0o022 and the secret rule 0o077, each with its own
    words.

    Catches: a rule constant changed without its text."""
    assert_equal(NOT_WRITABLE_BY_OTHERS.forbidden, 0o022)
    assert_equal(String(NOT_WRITABLE_BY_OTHERS.says), "writable by group or others")
    assert_equal(SECRET.forbidden, 0o077)
    assert_equal(String(SECRET.says), "readable or writable by group or others")


# ---- directory_of ----------------------------------------------------------------


def test_the_directory_of_a_bare_file_name_is_the_current_one() raises:
    """`creds` is in `.`, `conf/creds` in `conf`, `/etc/js/creds` in
    `/etc/js`, `/creds` in `/`, and `/` in `/`.

    Catches: a bare file name whose empty parent fails the directory check,
    refusing a file that keeps every rule."""
    assert_equal(directory_of("creds"), ".")
    assert_equal(directory_of("conf/creds"), "conf")
    assert_equal(directory_of("/etc/js/creds"), "/etc/js")
    assert_equal(directory_of("/creds"), "/")
    assert_equal(directory_of("/"), "/")


def test_the_directory_of_a_path_with_a_trailing_slash_is_its_parent() raises:
    """`conf/creds/` is in `conf`, as Rust's `Path::parent` has it; deeper
    paths give their parent whole.

    Catches: a trailing slash that makes the directory the file's own name."""
    assert_equal(directory_of("conf/creds/"), "conf")
    assert_equal(directory_of("a/b/c/d"), "a/b/c")
    assert_equal(directory_of("/a/b"), "/a")


def main() raises:
    test_a_file_that_keeps_every_rule_is_read()
    test_a_file_owned_by_another_user_is_refused()
    test_the_owner_one_below_is_refused_too()
    test_a_secret_that_group_or_others_can_read_is_refused()
    test_a_list_that_group_can_write_is_refused()
    test_each_permission_bit_is_judged_alone()
    test_the_cap_is_inclusive()
    test_a_read_of_a_descriptor_stops_at_its_cap()
    test_a_link_is_refused_with_the_kind_link()
    test_a_directory_is_not_a_regular_file()
    test_a_missing_file_is_a_system_refusal()
    test_a_pipe_is_refused_without_blocking()
    test_a_directory_group_or_others_can_write_is_refused()
    test_a_directory_group_or_others_can_read_is_trusted()
    test_a_directory_the_agent_cannot_list_is_judged_by_owner_and_mode()
    test_the_directory_is_judged_after_the_file_and_the_cap()
    test_a_directory_reached_through_a_link_is_followed()
    test_a_file_that_is_not_utf8_is_refused()
    test_an_empty_file_is_read_as_the_empty_text()
    test_a_refusal_never_holds_a_byte_of_the_file()
    test_a_large_file_is_read_whole_up_to_the_cap()
    test_the_two_rules_forbid_the_bits_and_say_so()
    test_the_directory_of_a_bare_file_name_is_the_current_one()
    test_the_directory_of_a_path_with_a_trailing_slash_is_its_parent()
    print("test_trusted_file: PASS")
