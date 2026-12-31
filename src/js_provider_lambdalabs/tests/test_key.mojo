# =============================================================================
# test_key.mojo: the API key: read from a file only its owner can use, held so
# that it cannot be printed.
#
# The port of the inline test of crates/js-provider-lambdalabs/src/key.rs
# (a_file_of_another_owner_is_refused_without_being_read) and of
# crates/js-provider-lambdalabs/tests/offline/key.rs (the nine tests). Files are
# made in the run's scratch directory.
# =============================================================================

from std.ffi import external_call
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat, symlinkat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import ApiKey, KeyFileError


def _dir(name: String) raises -> String:
    """A new directory `name` in the run's scratch directory."""
    var path = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _write(dir: String, name: String, content: List[UInt8], mode: Int) raises -> String:
    """A file `name` in `dir` holding `content`, with exactly `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(Span(content))
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _rep(byte: UInt8, n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(n):
        out.append(byte)
    return out^


def _accepted(name: String, content: List[UInt8], mode: Int) raises -> Bool:
    """Whether a key file `key_<name>/key` holding `content` with `mode` is read."""
    var path = _write(_dir("key_" + name), "key", content, mode)
    try:
        _ = ApiKey.from_file(path)
    except:
        return False
    return True


def _refusal(name: String, content: List[UInt8], mode: Int) raises -> KeyFileError:
    """The refusal of a key file `key_<name>/key` holding `content` with `mode`."""
    var path = _write(_dir("key_" + name), "key", content, mode)
    var refused = Optional[KeyFileError]()
    try:
        _ = ApiKey.from_file(path)
    except e:
        refused = e^
    if not refused:
        raise Error("the key file " + name + " was accepted")
    return refused.take()


def test_an_owner_only_file_is_read_and_its_line_end_dropped() raises:
    """Modes 0600 and 0400 are read; a line end, a carriage return and blank
    lines after the key are dropped and a bare key is read."""
    var names: List[String] = ["m600", "m400"]
    var modes: List[Int] = [0o600, 0o400]
    for i in range(len(names)):
        assert_true(_accepted(names[i], _bytes("abc123\n"), modes[i]), names[i])
    var more: List[String] = ["crlf", "bare", "blank"]
    var texts: List[String] = ["abc123\r\n", "abc123", "abc123\n\n  \n"]
    for i in range(len(more)):
        assert_true(_accepted(more[i], _bytes(texts[i]), 0o600), more[i])
    var dir = _dir("key_value")
    var path = _write(dir, "key", _bytes("abc123\r\n"), 0o600)
    assert_equal(ApiKey.from_file(path).authorization(), "Bearer abc123")


def test_a_file_others_can_read_or_write_is_refused() raises:
    """A file with any group or other bit is refused as untrusted, naming its
    mode."""
    var names: List[String] = ["m644", "m640", "m604", "m660", "m602", "m777", "m610"]
    var modes: List[Int] = [0o644, 0o640, 0o604, 0o660, 0o602, 0o777, 0o610]
    for i in range(len(names)):
        var err = _refusal(names[i], _bytes("abc123\n"), modes[i])
        assert_equal(err.kind, KeyFileError.UNTRUSTED, names[i])
        assert_equal(err.mode, modes[i], names[i])
        assert_equal(err.owner, Int(geteuid()), names[i])


def test_the_refusal_names_the_file_and_leaves_the_key_out() raises:
    """The refusal of an untrusted file holds its path in the text and never
    its content; the whole text is the documented one."""
    var path = _write(_dir("key_named"), "key", _bytes("TOPSECRETKEY\n"), 0o644)
    var refused = Optional[KeyFileError]()
    try:
        _ = ApiKey.from_file(path)
    except e:
        refused = e^
    assert_true(Bool(refused))
    var shown = String(refused.value())
    assert_true(shown.find("key_named/key").or_else(-1) >= 0, shown)
    assert_true(shown.find("TOPSECRET").or_else(-1) < 0, shown)
    assert_equal(
        shown,
        path
        + ": must be a regular file owned by you that nobody else can read or write, not mode 0644 owned by uid "
        + String(Int(geteuid())),
    )


def test_a_file_that_is_not_a_single_token_is_refused_without_quoting_it() raises:
    """An inner space, two lines, a leading space, a control character and a
    non-ASCII byte are each refused as not plain, and the text never holds the
    key."""
    var names: List[String] = ["inner_space", "two_lines", "leading_space", "control", "non_ascii"]
    var contents = List[List[UInt8]]()
    contents.append(_bytes("abc def\n"))
    contents.append(_bytes("abc\ndef\n"))
    contents.append(_bytes(" abc\n"))
    contents.append(_bytes("abc" + chr(7) + "def\n"))
    contents.append([UInt8(0x61), UInt8(0x62), UInt8(0x63), UInt8(0xC3), UInt8(0xA9), UInt8(0x0A)])
    for i in range(len(names)):
        var err = _refusal(names[i], contents[i], 0o600)
        assert_equal(err.kind, KeyFileError.NOT_PLAIN, names[i])
        var shown = String(err)
        assert_true(shown.endswith(": must hold one key of printable ASCII with no space or line break inside it"), shown)
        assert_true(shown.find("def").or_else(-1) < 0, shown)


def test_an_empty_or_oversized_file_is_refused() raises:
    """An empty file, a lone line end and spaces are empty; 4097 bytes are too
    large and 4096 are read."""
    var names: List[String] = ["empty", "only_newline", "spaces"]
    var texts: List[String] = ["", "\n", "   \n"]
    for i in range(len(names)):
        var err = _refusal(names[i], _bytes(texts[i]), 0o600)
        assert_equal(err.kind, KeyFileError.EMPTY, names[i])
        assert_true(String(err).endswith("key: is empty"), String(err))
    var big = _refusal("big", _rep(UInt8(ord("a")), 4097), 0o600)
    assert_equal(big.kind, KeyFileError.TOO_LARGE)
    assert_true(String(big).endswith("key: is longer than 4096 bytes"), String(big))
    assert_true(_accepted("edge", _rep(UInt8(ord("a")), 4096), 0o600))


def test_a_missing_file_is_a_read_error_naming_it() raises:
    """A file that is not there is a read error that names the path and the
    system's reason."""
    var path = _dir("key_missing") + "/absent"
    var refused = Optional[KeyFileError]()
    try:
        _ = ApiKey.from_file(path)
    except e:
        refused = e^
    assert_true(Bool(refused))
    var err = refused.take()
    assert_equal(err.kind, KeyFileError.READ)
    assert_equal(err.path, path)
    assert_equal(String(err), path + ": cannot be read: No such file or directory (os error 2)")


def test_a_directory_and_a_named_pipe_are_refused_without_waiting() raises:
    """A directory and a named pipe are untrusted: the open does not block on
    the pipe and nothing is read."""
    var dir = _dir("key_kinds")
    var directory = Optional[KeyFileError]()
    try:
        _ = ApiKey.from_file(dir)
    except e:
        directory = e^
    assert_true(Bool(directory))
    assert_equal(directory.take().kind, KeyFileError.UNTRUSTED)
    var pipe = Optional[KeyFileError]()
    var fifo = _make_fifo(dir + "/pipe")
    try:
        _ = ApiKey.from_file(fifo)
    except e:
        pipe = e^
    assert_true(Bool(pipe))
    assert_equal(pipe.take().kind, KeyFileError.UNTRUSTED)


def _make_fifo(path: String) raises -> String:
    """A named pipe at `path` (komira's `libc` has no `mkfifo`)."""
    var c_path = path
    # SAFETY: `c_path` owns the NUL-terminated path and outlives this
    # synchronous call; mkfifo reads it and keeps no pointer.
    # FFI-BOUNDARY: the C string stays owned by `c_path` here; mkfifo borrows
    # it for the call and nothing is returned to free.
    var rc = external_call["mkfifo", Int32](c_path.as_c_string_slice().unsafe_ptr(), UInt32(0o600))
    if rc != 0:
        raise Error("test: mkfifo failed for '" + path + "'")
    return path


def test_a_symbolic_link_to_an_owner_only_file_is_followed() raises:
    """A link is followed: the mount of a secret is a link to the file."""
    var dir = _dir("key_link")
    var target = _write(dir, "real", _bytes("abc123\n"), 0o600)
    symlinkat(target, at_cwd(), dir + "/link")
    assert_equal(ApiKey.from_file(dir + "/link").authorization(), "Bearer abc123")


def test_the_key_prints_as_redacted() raises:
    """A key, and a copy of it, print as `ApiKey(<redacted>)`."""
    var path = _write(_dir("key_debug"), "key", _bytes("VERYSECRETVALUE\n"), 0o600)
    var key = ApiKey.from_file(path)
    assert_equal(String(key), "ApiKey(<redacted>)")
    assert_equal(String(key.copy()), "ApiKey(<redacted>)")
    assert_false(String(key).find("SECRET").or_else(-1) >= 0)


def test_a_file_of_another_owner_is_refused_without_being_read() raises:
    """A file the given user does not own is untrusted whatever its mode, and
    names the mode and the owner; the same file is read for its own owner."""
    var path = _write(_dir("key_owner"), "key", _bytes("k\n"), 0o600)
    var mine = Int(geteuid())
    var refused = Optional[KeyFileError]()
    try:
        _ = ApiKey.load(path, mine + 1)
    except e:
        refused = e^
    assert_true(Bool(refused))
    var err = refused.take()
    assert_equal(err.kind, KeyFileError.UNTRUSTED)
    assert_equal(err.mode, 0o600)
    assert_equal(err.owner, mine)
    assert_equal(err.path, path)
    assert_equal(ApiKey.load(path, mine).authorization(), "Bearer k")


def test_parse_judges_the_bytes_of_a_file_the_caller_read() raises:
    """`parse` applies the content rules to bytes already read, and `path`
    only names the file in a refusal."""
    assert_equal(ApiKey.parse("p", _bytes("tok \n")).authorization(), "Bearer tok")
    var refused = Optional[KeyFileError]()
    try:
        _ = ApiKey.parse("p", _bytes("a b"))
    except e:
        refused = e^
    assert_true(Bool(refused))
    assert_equal(String(refused.take()), "p: must hold one key of printable ASCII with no space or line break inside it")


def main() raises:
    test_an_owner_only_file_is_read_and_its_line_end_dropped()
    test_a_file_others_can_read_or_write_is_refused()
    test_the_refusal_names_the_file_and_leaves_the_key_out()
    test_a_file_that_is_not_a_single_token_is_refused_without_quoting_it()
    test_an_empty_or_oversized_file_is_refused()
    test_a_missing_file_is_a_read_error_naming_it()
    test_a_directory_and_a_named_pipe_are_refused_without_waiting()
    test_a_symbolic_link_to_an_owner_only_file_is_followed()
    test_the_key_prints_as_redacted()
    test_a_file_of_another_owner_is_refused_without_being_read()
    test_parse_judges_the_bytes_of_a_file_the_caller_read()
    print("test_key: PASS")
