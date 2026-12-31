# =============================================================================
# test_token.mojo: the token file: owner-only, one printable token.
#
# The port of crates/js-client/tests/js_client/token.rs (the cases for a file)
# and of the token-file cases of jobs.rs. Files are made in the run's scratch
# directory; the wrong-owner case of Rust (a file given to another user) needs
# a privileged run, so a file of the right owner and a wrong mode shows the
# same message shape with this user's own id.
# =============================================================================

from std.testing import assert_equal, assert_true

from libc.at_calls import at_cwd, mkdirat, symlinkat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from js_client import JobError, bearer


def _dir(name: String) raises -> String:
    """A new directory `name` in the run's scratch directory."""
    var path = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _write(dir: String, name: String, content: List[UInt8], mode: Int) raises -> String:
    """A file `name` in `dir` holding `content`, with exactly `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(Span(content))
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _refused(path: String) raises -> String:
    """The message `bearer` refuses the file at `path` with."""
    try:
        _ = bearer(path)
    except e:
        assert_equal(e.kind, JobError.FLAG)
        assert_equal(e.flag, "--token-file")
        return e.message()
    return String("accepted")


def test_an_owner_only_file_gives_the_bearer_value() raises:
    """A token file of mode 0600 or 0400 gives the header value, with the
    trailing line break dropped."""
    var dir = _dir("token_ok")
    var names: List[String] = ["rw", "r"]
    var modes: List[Int] = [0o600, 0o400]
    for i in range(len(names)):
        var path = _write(dir, names[i], _bytes("abc-123_XYZ\n"), modes[i])
        assert_equal(bearer(path), "Bearer abc-123_XYZ", names[i])


def test_trailing_white_space_is_dropped_and_a_long_file_is_cut() raises:
    """Space, tab, carriage return, form feed and line feed after the token
    are dropped; only the first 4096 bytes are read, so a longer file is cut
    without an error."""
    var dir = _dir("token_trim")
    var path = _write(dir, "t", _bytes("tok" + " \t\r\n" + chr(12) + "\n"), 0o600)
    assert_equal(bearer(path), "Bearer tok")
    var long = String()
    for _ in range(4096):
        long += "a"
    var cut = _write(dir, "long", _bytes(long + "bbbb"), 0o600)
    assert_equal(bearer(cut), "Bearer " + long)


def test_a_symbolic_link_to_an_owner_only_file_is_followed() raises:
    """A link is followed: the mount of a secret is a link to the file."""
    var dir = _dir("token_link")
    var path = _write(dir, "real", _bytes("linked\n"), 0o600)
    symlinkat(path, at_cwd(), dir + "/link")
    assert_equal(bearer(dir + "/link"), "Bearer linked")


def test_a_file_others_can_use_is_refused_with_its_mode() raises:
    """A file other users can read, write or execute is refused with its mode
    and owner in the message, the content never read; so are modes with the
    owner's own bits wrong."""
    var dir = _dir("token_modes")
    var names: List[String] = ["group", "world", "exec", "rw", "ro_exec"]
    var modes: List[Int] = [0o640, 0o604, 0o700, 0o660, 0o500]
    var shown: List[String] = ["0640", "0604", "0700", "0660", "0500"]
    for i in range(len(names)):
        var path = _write(dir, names[i], _bytes("abc"), modes[i])
        assert_equal(
            _refused(path),
            "--token-file: "
            + path
            + " must be a regular file owned by you and readable only by you"
            " (mode 0600 or 0400), not mode "
            + shown[i]
            + " owned by uid "
            + String(Int(geteuid())),
            names[i],
        )


def test_the_exact_text_of_a_wrong_mode() raises:
    """A file of mode 0644 is refused with the whole message, this user's id
    last."""
    var dir = _dir("token_644")
    var path = _write(dir, "t", _bytes("abc"), 0o644)
    assert_equal(
        _refused(path),
        "--token-file: "
        + path
        + " must be a regular file owned by you and readable only by you (mode"
        " 0600 or 0400), not mode 0644 owned by uid "
        + String(Int(geteuid())),
    )


def test_a_missing_file_and_a_directory_are_refused() raises:
    """A missing file is `cannot be read` with the system's text; a directory
    opens, and is refused as not a regular file."""
    var dir = _dir("token_missing")
    var missing = dir + "/missing"
    assert_equal(
        _refused(missing),
        "--token-file: " + missing + " cannot be read: No such file or directory (os error 2)",
    )
    var folder = _dir("token_folder")
    var said = _refused(folder)
    assert_true(said.find("must be a regular file owned by you").or_else(-1) >= 0, said)
    assert_true(said.startswith("--token-file: " + folder + " must be"), said)


def test_a_file_without_one_printable_token_is_refused() raises:
    """An empty file, a token with a space or a line break inside it, leading
    white space, a control character and bytes that are not ASCII are each
    refused with a reason that names the file."""
    var dir = _dir("token_content")
    var empty = _write(dir, "empty", _bytes(" \n"), 0o600)
    assert_equal(_refused(empty), "--token-file: " + empty + " is empty")
    var nothing = _write(dir, "nothing", List[UInt8](), 0o600)
    assert_equal(_refused(nothing), "--token-file: " + nothing + " is empty")
    var names: List[String] = ["space", "lines", "lead", "control", "binary", "high"]
    var contents = List[List[UInt8]]()
    contents.append(_bytes("two words"))
    contents.append(_bytes("one\ntwo"))
    contents.append(_bytes(" lead"))
    contents.append(_bytes("a" + chr(1) + "b"))
    contents.append([UInt8(0xFF), UInt8(0xFE)])
    contents.append(_bytes("a" + chr(0x7F)))
    for i in range(len(names)):
        var path = _write(dir, names[i], contents[i], 0o600)
        assert_equal(
            _refused(path),
            "--token-file: "
            + path
            + " must hold one token of printable ASCII with no space or line break inside it",
            names[i],
        )


def test_the_mode_is_checked_before_the_content() raises:
    """A file others can read that holds garbage reports the mode, never the
    content."""
    var dir = _dir("token_order")
    var path = _write(dir, "t", _bytes("two words"), 0o644)
    var said = _refused(path)
    assert_true(said.find("not mode 0644").or_else(-1) >= 0, said)
    assert_true(said.find("two words").or_else(-1) < 0, said)


def main() raises:
    test_an_owner_only_file_gives_the_bearer_value()
    test_trailing_white_space_is_dropped_and_a_long_file_is_cut()
    test_a_symbolic_link_to_an_owner_only_file_is_followed()
    test_a_file_others_can_use_is_refused_with_its_mode()
    test_the_exact_text_of_a_wrong_mode()
    test_a_missing_file_and_a_directory_are_refused()
    test_a_file_without_one_printable_token_is_refused()
    test_the_mode_is_checked_before_the_content()
    print("test_token: PASS")
