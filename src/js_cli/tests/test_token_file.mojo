# =============================================================================
# test_token_file.mojo: a token file that is refused is named in the failure
# `run_with` prints, before anything is dialled.
#
# The port of the missing-file case of crates/js-cli/tests/cli/flags.rs
# `a_bad_token_file_is_refused`, over the real services.
# =============================================================================

from std.testing import assert_equal, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_cli import MemoryOutput, SystemServices, run_with


def _scratch() raises -> String:
    var dir = test_tmpdir() + "/js_cli_token"
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir^


def _write(path: String, text: String, mode: Int) raises:
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(text.as_bytes())
    fchmod(file.raw(), mode)
    file.close()


def _get(token_file: String, mut err: MemoryOutput, mut out: MemoryOutput) -> Int:
    var args = List[String]()
    args.append("job")
    args.append("get")
    args.append("--job-id")
    args.append("j-1")
    args.append("--server")
    args.append("http://127.0.0.1:1")
    args.append("--token-file")
    args.append(token_file.copy())
    var services = SystemServices()
    return run_with(args, out.copy(), err.copy(), services)


def test_a_missing_token_file_is_refused_by_name() raises:
    """A token file that does not exist is `js: --token-file: <path> cannot be
    read: No such file or directory (os error 2)` on stderr, exit 2, and
    nothing on stdout."""
    var path = _scratch() + "/missing"
    var out = MemoryOutput()
    var err = MemoryOutput()
    var status = _get(path, err, out)
    assert_equal(status, 2)
    assert_equal(out.text(), "")
    assert_equal(
        err.text(),
        "js: --token-file: " + path + " cannot be read: No such file or directory (os error 2)\n",
    )


def test_a_token_file_others_can_read_or_with_no_token_is_refused_by_name() raises:
    """A file of mode 0644 is refused with its mode, an empty one with `is
    empty`, one with a space inside with the printable-ASCII rule; each names
    the flag and the file, exit 2, and the token is in none of the messages."""
    var dir = _scratch()
    var loose = dir + "/loose"
    _write(loose, "secret-token-1\n", 0o644)
    var empty = dir + "/empty"
    _write(empty, " \n", 0o600)
    var spaced = dir + "/spaced"
    _write(spaced, "two words\n", 0o600)
    var out = MemoryOutput()
    var err = MemoryOutput()
    assert_equal(_get(loose, err, out), 2)
    assert_true(
        err.text().startswith(
            "js: --token-file: " + loose + " must be a regular file owned by you and readable only by you (mode 0600 or 0400), not mode 0644 owned by uid "
        ),
        err.text(),
    )
    assert_true("secret-token-1" not in err.text(), err.text())
    var empty_err = MemoryOutput()
    assert_equal(_get(empty, empty_err, out), 2)
    assert_equal(empty_err.text(), "js: --token-file: " + empty + " is empty\n")
    var spaced_err = MemoryOutput()
    assert_equal(_get(spaced, spaced_err, out), 2)
    assert_equal(
        spaced_err.text(),
        "js: --token-file: " + spaced + " must hold one token of printable ASCII with no space or line break inside it\n",
    )
    assert_equal(out.text(), "")


def main() raises:
    test_a_missing_token_file_is_refused_by_name()
    test_a_token_file_others_can_read_or_with_no_token_is_refused_by_name()
