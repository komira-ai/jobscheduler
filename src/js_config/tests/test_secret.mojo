# =============================================================================
# test_secret.mojo: the secret files and the bearer token (js_config.secret).
#
# The ported cases of `a_token_file_must_be_the_servers_own_private_file`
# (config/private.rs), of the `parse_token` cases of config/tests.rs
# (`b" \r\n"` is empty; `two\nlines\n`, `has space`, ` leading`,
# `tab\tinside`, `nul\0byte` and `café` are not one run of printable ASCII;
# 31 bytes are too few and 32 are enough) and of the `token_at` of
# config/tokens.rs, with the refusals of the host's files by their full text:
# a file others can read, a directory, a missing path, a link followed, a file
# nobody can read, and the io errors of `read_plain`.
# =============================================================================

from std.ffi import external_call
from std.os import remove, rmdir, stat
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_config.refusal import BadValue
from js_config.secret import (
    HostFiles,
    SecretFiles,
    Token,
    is_utf8,
    parse_token,
    token_at,
    trusted,
    untrusted_reason,
    _errno_in,
)

comptime M0000: UInt32 = 0
comptime M0007: UInt32 = 7
comptime M0400: UInt32 = 256
comptime M0600: UInt32 = 384
comptime M0640: UInt32 = 416
comptime M0644: UInt32 = 420
comptime M0755: UInt32 = 493

comptime NOT_PRIVATE = " must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode "
comptime PRINTABLE = "must hold one token of printable ASCII with no space or line break inside it"
comptime GOOD = "abcdefghijklmnopqrstuvwxyz-0123456789"


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files held in memory: a path and the bytes it holds."""

    var paths: List[String]
    var contents: List[List[UInt8]]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()

    def add(mut self, path: String, text: String):
        self.paths.append(path.copy())
        self.contents.append(_bytes(text))

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.contents[i].copy()
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return String(unsafe_from_utf8=Span(self.contents[i]))
        raise BadValue(String("No such file or directory (os error 2)"))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _raw(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _repeat(ch: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += ch
    return out^


def _token_reason(bytes: List[UInt8]) -> String:
    """The reason `parse_token` refuses `bytes` for; `accepted` when it takes
    them."""
    try:
        _ = parse_token(bytes)
    except e:
        return e.reason.copy()
    return String("accepted")


def _text_reason(text: String) -> String:
    return _token_reason(_bytes(text))


def _token_at_reason(path: String, files: MemoryFiles) -> String:
    try:
        _ = token_at(path, files)
    except e:
        return e.reason.copy()
    return String("accepted")


def _private_reason(path: String) -> String:
    """The reason `HostFiles.read_private` refuses `path` for; `accepted`
    when it reads it."""
    try:
        _ = HostFiles().read_private(path)
    except e:
        return e.reason.copy()
    return String("accepted")


def _plain_reason(path: String) -> String:
    try:
        _ = HostFiles().read_plain(path)
    except e:
        return e.reason.copy()
    return String("accepted")


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _write_bytes(path: String, bytes: List[UInt8]) raises:
    with open(path, "w") as f:
        f.write_bytes(Span(bytes))


def _chmod(path: String, mode: Int) raises:
    var p = path
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; chmod reads it and keeps no pointer.
    var rc = external_call["chmod", Int32](
        p.as_c_string_slice().unsafe_ptr(), Int32(mode)
    )
    if rc != 0:
        raise Error("test: chmod failed for '" + path + "'")


def _symlink(target: String, link: String) raises:
    var t = target
    var l = link
    # SAFETY: `t` and `l` own NUL-terminated paths that outlive this
    # synchronous call; symlink reads both and keeps no pointer.
    var rc = external_call["symlink", Int32](
        t.as_c_string_slice().unsafe_ptr(), l.as_c_string_slice().unsafe_ptr()
    )
    if rc != 0:
        raise Error("test: symlink failed for '" + link + "'")


def _uid_of(path: String) raises -> UInt32:
    return UInt32(Int(stat(path).st_uid))


# ---- the rule of a trusted file ---------------------------------------------


def test_a_token_file_must_be_the_servers_own_private_file() raises:
    assert_true(trusted(True, M0600, 1000, 1000))
    assert_true(trusted(True, M0400, 1000, 1000))
    assert_false(trusted(False, M0600, 1000, 1000))
    assert_false(trusted(True, M0640, 1000, 1000))
    assert_false(trusted(True, M0600, 0, 1000))
    assert_false(trusted(True, M0600, 1000, 0))


def test_no_other_mode_than_0600_and_0400_is_trusted() raises:
    for mode in range(512):
        # 384 is 0o600 and 256 is 0o400.
        var wanted = mode == 384 or mode == 256
        assert_equal(trusted(True, UInt32(mode), 5, 5), wanted)


def test_the_refusal_of_a_file_says_its_mode_in_four_octal_digits() raises:
    assert_equal(
        untrusted_reason("/p/tok", M0644, 1000),
        "/p/tok" + NOT_PRIVATE + "0644 owned by uid 1000",
    )
    assert_equal(
        untrusted_reason("/p/tok", M0755, 0),
        "/p/tok" + NOT_PRIVATE + "0755 owned by uid 0",
    )
    assert_equal(
        untrusted_reason("/p/tok", M0000, 7),
        "/p/tok" + NOT_PRIVATE + "0000 owned by uid 7",
    )
    assert_equal(
        untrusted_reason("/p/tok", M0007, 7),
        "/p/tok" + NOT_PRIVATE + "0007 owned by uid 7",
    )


# ---- the token a file holds -------------------------------------------------


def test_a_token_of_whitespace_only_is_empty() raises:
    assert_equal(_text_reason(""), "is empty")
    assert_equal(_text_reason(" \r\n"), "is empty")
    assert_equal(_text_reason("\t \n\n"), "is empty")


def test_a_token_with_a_space_a_line_or_a_byte_outside_ascii_is_refused() raises:
    for text in [
        "two\nlines\n",
        "has space",
        " leading",
        "tab\tinside",
        "café",
        "é",
    ]:
        assert_equal(_text_reason(String(text)), PRINTABLE)
    var with_nul = _bytes("nul")
    with_nul.append(UInt8(0))
    with_nul.extend(_bytes("byte"))
    assert_equal(_token_reason(with_nul), PRINTABLE)
    var with_del = _bytes(GOOD)
    with_del.append(UInt8(0x7F))
    with_del.extend(_bytes("x"))
    assert_equal(_token_reason(with_del), PRINTABLE)


def test_a_token_shorter_than_32_bytes_is_refused() raises:
    var about = " (use a random one)"
    assert_equal(
        _text_reason(_repeat("x", 31) + "\n\n"),
        "holds a token of 31 bytes; a token must have at least 32" + about,
    )
    assert_equal(
        _text_reason("short-token"),
        "holds a token of 11 bytes; a token must have at least 32" + about,
    )
    assert_equal(
        _text_reason("x"),
        "holds a token of 1 bytes; a token must have at least 32" + about,
    )


def test_a_token_of_32_bytes_or_more_is_taken() raises:
    assert_equal(_text_reason(_repeat("x", 32)), "accepted")
    assert_equal(_text_reason(_repeat("x", 33)), "accepted")
    assert_equal(_text_reason(_repeat("x", 4096) + "\n"), "accepted")
    assert_equal(_text_reason(_repeat("x", 32) + "\n\n"), "accepted")


def test_the_whitespace_that_ends_a_file_is_not_part_of_the_token() raises:
    var token = parse_token(_bytes(GOOD + "\r\n"))
    assert_true(token == Token(_bytes(GOOD)))
    var spaced = _bytes(GOOD + "  \t\n")
    spaced.append(UInt8(0x0C))
    assert_true(parse_token(spaced) == Token(_bytes(GOOD)))
    assert_true(parse_token(_bytes(GOOD)) == Token(_bytes(GOOD)))


def test_a_vertical_tab_does_not_end_a_token_as_whitespace() raises:
    var ends_in_tab = _bytes(GOOD)
    ends_in_tab.append(UInt8(0x0B))
    assert_equal(_token_reason(ends_in_tab), PRINTABLE)


def test_two_tokens_are_equal_when_their_bytes_are() raises:
    var a = parse_token(_bytes(GOOD))
    var b = parse_token(_bytes(GOOD + "x"))
    assert_true(a == parse_token(_bytes(GOOD + "\n")))
    assert_true(a != b)
    assert_true(Token(_bytes("abc")) != Token(_bytes("abd")))


def test_a_token_is_never_printed() raises:
    var token = parse_token(_bytes(GOOD))
    assert_equal(String(token), "Token(..)")


# ---- token_at ---------------------------------------------------------------


def test_the_token_of_a_file_is_read_through_the_files() raises:
    var files = MemoryFiles()
    files.add("/p/tok", GOOD + "\n")
    var token = token_at("/p/tok", files)
    assert_true(token == Token(_bytes(GOOD)))


def test_a_refused_read_is_the_reason_of_the_token_unchanged() raises:
    var files = MemoryFiles()
    assert_equal(
        _token_at_reason("/p/none", files),
        "/p/none: No such file or directory (os error 2)",
    )


def test_a_refused_token_names_the_path_before_the_reason() raises:
    var files = MemoryFiles()
    files.add("/p/empty", " \n")
    files.add("/p/short", "short-token")
    files.add("/p/spaced", "two words")
    assert_equal(_token_at_reason("/p/empty", files), "/p/empty is empty")
    assert_equal(
        _token_at_reason("/p/short", files),
        "/p/short holds a token of 11 bytes; a token must have at least 32 (use a random one)",
    )
    assert_equal(_token_at_reason("/p/spaced", files), "/p/spaced " + PRINTABLE)


# ---- UTF-8 -------------------------------------------------------------------


def test_text_is_utf8_when_every_sequence_is_whole_and_in_range() raises:
    assert_true(is_utf8(_bytes("")))
    assert_true(is_utf8(_bytes("plain")))
    assert_true(is_utf8(_bytes("café € 😀")))
    assert_false(is_utf8(_raw(0xFF)))
    assert_false(is_utf8(_raw(0x80)))
    # An overlong 'A', a cut sequence, a surrogate, and above U+10FFFF.
    assert_false(is_utf8(_raw(0xC1, 0x81)))
    assert_false(is_utf8(_raw(0x61, 0xE2, 0x82)))
    assert_false(is_utf8(_raw(0xED, 0xA0, 0x80)))
    assert_false(
        is_utf8(_raw(0xF4, 0x90, 0x80, 0x80))
    )
    assert_false(is_utf8(_raw(0xE2, 0x28, 0xA1)))


# ---- the host's files --------------------------------------------------------


def test_the_host_reads_a_file_only_its_user_can_use() raises:
    var dir = mkdtemp()
    var path = dir + "/token"
    try:
        _write(path, GOOD + "\n")
        _chmod(path, 384)
        assert_equal(_private_reason(path), "accepted")
        assert_equal(len(HostFiles().read_private(path)), GOOD.byte_length() + 1)
        assert_true(parse_token(HostFiles().read_private(path)) == Token(_bytes(GOOD)))
        _chmod(path, 256)
        assert_equal(_private_reason(path), "accepted")
        assert_true(token_at(path, HostFiles()) == Token(_bytes(GOOD)))
    finally:
        remove(path)
        rmdir(dir)


def _refused_at(path: String, uid: UInt32, mode: Int, shown: String) raises:
    """Gives the file at `path` the permission bits `mode` and asserts the
    refusal of it, which says `shown`."""
    _chmod(path, mode)
    assert_equal(
        _private_reason(path),
        path + NOT_PRIVATE + shown + " owned by uid " + String(uid),
    )


def test_the_host_refuses_a_file_other_users_can_use() raises:
    var dir = mkdtemp()
    var path = dir + "/token"
    try:
        _write(path, GOOD)
        var uid = _uid_of(path)
        _refused_at(path, uid, 420, "0644")
        _refused_at(path, uid, 416, "0640")
        _refused_at(path, uid, 448, "0700")
        _refused_at(path, uid, 432, "0660")
        _refused_at(path, uid, 438, "0666")
    finally:
        remove(path)
        rmdir(dir)


def test_the_host_refuses_a_directory_as_a_secret() raises:
    var dir = mkdtemp()
    try:
        var uid = _uid_of(dir)
        assert_equal(
            _private_reason(dir),
            dir + NOT_PRIVATE + "0700 owned by uid " + String(uid),
        )
    finally:
        rmdir(dir)


def test_the_host_names_a_missing_file_by_its_path_and_the_system_error() raises:
    var dir = mkdtemp()
    try:
        var path = dir + "/absent"
        assert_equal(
            _private_reason(path),
            path + ": No such file or directory (os error 2)",
        )
        assert_equal(
            _private_reason(path + "/below"),
            path + "/below: No such file or directory (os error 2)",
        )
    finally:
        rmdir(dir)


def test_the_host_follows_a_link_and_judges_the_file_it_leads_to() raises:
    var dir = mkdtemp()
    var target = dir + "/target"
    var link = dir + "/link"
    var dangling = dir + "/dangling"
    try:
        _write(target, GOOD)
        _symlink(target, link)
        _symlink(dir + "/nowhere", dangling)
        _chmod(target, 384)
        assert_equal(_private_reason(link), "accepted")
        _chmod(target, 420)
        assert_equal(
            _private_reason(link),
            link + NOT_PRIVATE + "0644 owned by uid " + String(_uid_of(target)),
        )
        assert_equal(
            _private_reason(dangling),
            dangling + ": No such file or directory (os error 2)",
        )
    finally:
        remove(dangling)
        remove(link)
        remove(target)
        rmdir(dir)


def test_the_host_names_permission_denied_for_a_file_nobody_can_read() raises:
    var dir = mkdtemp()
    var path = dir + "/token"
    try:
        _write(path, GOOD)
        _chmod(path, 0)
        if _uid_of(path) == 0:
            print("test_secret: skipped the unreadable file: running as root reads it")
        else:
            assert_equal(
                _private_reason(path),
                path + ": Permission denied (os error 13)",
            )
    finally:
        _chmod(path, 384)
        remove(path)
        rmdir(dir)


def test_a_file_only_its_group_can_read_is_permission_denied_not_untrusted() raises:
    var dir = mkdtemp()
    var path = dir + "/token"
    var plain = dir + "/plain"
    try:
        _write(path, GOOD)
        _write(plain, "x")
        _chmod(path, 32)  # 0o040
        _chmod(plain, 32)  # 0o040
        if _uid_of(path) == 0:
            print("test_secret: skipped the group-only file: running as root reads it")
        else:
            assert_equal(
                _private_reason(path),
                path + ": Permission denied (os error 13)",
            )
            assert_equal(
                _plain_reason(plain), "Permission denied (os error 13)"
            )
    finally:
        _chmod(path, 384)
        _chmod(plain, 384)
        remove(path)
        remove(plain)
        rmdir(dir)


# ---- read_plain --------------------------------------------------------------


def test_a_plain_read_gives_the_text_of_any_readable_file() raises:
    var dir = mkdtemp()
    var path = dir + "/pool.toml"
    try:
        _write(path, "name = \"café\"\n")
        _chmod(path, 420)
        assert_equal(HostFiles().read_plain(path), "name = \"café\"\n")
        _write(path, "")
        assert_equal(HostFiles().read_plain(path), "")
    finally:
        remove(path)
        rmdir(dir)


def test_a_plain_read_gives_the_io_error_alone_without_the_path() raises:
    var dir = mkdtemp()
    try:
        assert_equal(
            _plain_reason(dir + "/absent"),
            "No such file or directory (os error 2)",
        )
        assert_equal(_plain_reason(dir), "Is a directory (os error 21)")
    finally:
        rmdir(dir)


def test_a_plain_read_refuses_bytes_that_are_not_utf8() raises:
    var dir = mkdtemp()
    var path = dir + "/pool.toml"
    try:
        var bytes = _bytes("name = ")
        bytes.append(UInt8(0xFF))
        bytes.append(UInt8(0xFE))
        _write_bytes(path, bytes)
        assert_equal(
            _plain_reason(path), "stream did not contain valid UTF-8"
        )
    finally:
        remove(path)
        rmdir(dir)


# ---- errors the path walk gives, and files that open fails on ------------------


def test_a_path_below_a_file_is_named_not_a_directory_with_its_errno() raises:
    var dir = mkdtemp()
    var file = dir + "/token"
    try:
        _write(file, GOOD)
        _chmod(file, 384)
        assert_equal(
            _private_reason(file + "/below"),
            file + "/below: Not a directory (os error 20)",
        )
        assert_equal(
            _plain_reason(file + "/below"), "Not a directory (os error 20)"
        )
    finally:
        remove(file)
        rmdir(dir)


def test_a_plain_read_of_a_file_nobody_can_read_is_permission_denied() raises:
    var dir = mkdtemp()
    var path = dir + "/pool.toml"
    try:
        _write(path, "x")
        _chmod(path, 0)
        if _uid_of(path) == 0:
            print("test_secret: skipped the unreadable plain file: running as root reads it")
        else:
            assert_equal(
                _plain_reason(path), "Permission denied (os error 13)"
            )
    finally:
        _chmod(path, 384)
        remove(path)
        rmdir(dir)


def test_the_errno_is_the_number_after_the_first_errno_mark() raises:
    assert_equal(_errno_in("lstat('x'): ENOTDIR (errno 20)", 13), 20)
    assert_equal(_errno_in("(errno 7) and (errno 9)", 13), 7)
    assert_equal(_errno_in("(errno 123)", 13), 123)
    assert_equal(_errno_in("(errno 5", 13), 5)


def test_the_errno_falls_back_when_no_number_follows_the_mark() raises:
    assert_equal(_errno_in("", 13), 13)
    assert_equal(_errno_in("no mark here", 13), 13)
    assert_equal(_errno_in("(errno )", 13), 13)
    assert_equal(_errno_in("(errno x1)", 13), 13)
    assert_equal(_errno_in("(errno", 13), 13)
    assert_equal(_errno_in("(errn (errno 4)", 13), 4)


def test_text_with_a_bad_continuation_after_the_second_byte_is_not_utf8() raises:
    assert_false(is_utf8(_raw(0xE1, 0x80, 0x41)))
    assert_false(is_utf8(_raw(0xE1, 0x80, 0xC0)))
    assert_false(is_utf8(_raw(0xF1, 0x80, 0x80, 0x41)))
    assert_true(is_utf8(_raw(0xE1, 0x80, 0x80)))


def main() raises:
    test_a_token_file_must_be_the_servers_own_private_file()
    test_no_other_mode_than_0600_and_0400_is_trusted()
    test_the_refusal_of_a_file_says_its_mode_in_four_octal_digits()
    test_a_token_of_whitespace_only_is_empty()
    test_a_token_with_a_space_a_line_or_a_byte_outside_ascii_is_refused()
    test_a_token_shorter_than_32_bytes_is_refused()
    test_a_token_of_32_bytes_or_more_is_taken()
    test_the_whitespace_that_ends_a_file_is_not_part_of_the_token()
    test_a_vertical_tab_does_not_end_a_token_as_whitespace()
    test_two_tokens_are_equal_when_their_bytes_are()
    test_a_token_is_never_printed()
    test_the_token_of_a_file_is_read_through_the_files()
    test_a_refused_read_is_the_reason_of_the_token_unchanged()
    test_a_refused_token_names_the_path_before_the_reason()
    test_text_is_utf8_when_every_sequence_is_whole_and_in_range()
    test_the_host_reads_a_file_only_its_user_can_use()
    test_the_host_refuses_a_file_other_users_can_use()
    test_the_host_refuses_a_directory_as_a_secret()
    test_the_host_names_a_missing_file_by_its_path_and_the_system_error()
    test_the_host_follows_a_link_and_judges_the_file_it_leads_to()
    test_the_host_names_permission_denied_for_a_file_nobody_can_read()
    test_a_file_only_its_group_can_read_is_permission_denied_not_untrusted()
    test_a_plain_read_gives_the_text_of_any_readable_file()
    test_a_plain_read_gives_the_io_error_alone_without_the_path()
    test_a_plain_read_refuses_bytes_that_are_not_utf8()
    test_a_path_below_a_file_is_named_not_a_directory_with_its_errno()
    test_a_plain_read_of_a_file_nobody_can_read_is_permission_denied()
    test_the_errno_is_the_number_after_the_first_errno_mark()
    test_the_errno_falls_back_when_no_number_follows_the_mark()
    test_text_with_a_bad_continuation_after_the_second_byte_is_not_utf8()
    print("test_secret: PASS")
