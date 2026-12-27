# =============================================================================
# test_output.mojo: where `js-mdm` writes: the in-memory output of the tests and
# the output on a file descriptor. (No Rust counterpart: Rust writes to any
# `std::io::Write`; Mojo has the `Output` trait.)
# =============================================================================

from std.testing import assert_equal, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_mdm import FdOutput, StringOutput, put, text_bytes
from js_mdm.fixtures import text_of


def test_a_string_output_keeps_what_is_written_in_order() raises:
    var out = StringOutput()
    put(out, "ab")
    put(out, "cd\n")
    assert_equal(out.text(), "abcd\n")
    assert_equal(len(out.bytes()), 5)


def test_text_bytes_are_the_utf8_of_the_text() raises:
    var bytes = text_bytes("a\u00e9")
    assert_equal(len(bytes), 3)
    assert_equal(text_of(bytes), "a\u00e9")


def test_an_fd_output_writes_every_byte_to_its_descriptor() raises:
    """Two writes to the descriptor of a scratch file are the file's text, and a
    descriptor that is not open refuses with a reason."""
    var dir = test_tmpdir() + "/js_mdm_output"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/out"
    var file = RawWriteFd.open_truncate(path)
    var out = FdOutput(file.raw())
    put(out, "hello ")
    put(out, "world\n")
    file.close()
    with open(path, "r") as f:
        assert_equal(f.read(), "hello world\n")
    var closed = FdOutput(Int32(-1))
    var refused = False
    try:
        put(closed, "x")
    except e:
        refused = True
        assert_true(String(e).byte_length() > 0, "an empty reason")
    assert_true(refused, "a write to an unopened descriptor succeeded")


def main() raises:
    test_a_string_output_keeps_what_is_written_in_order()
    test_text_bytes_are_the_utf8_of_the_text()
    test_an_fd_output_writes_every_byte_to_its_descriptor()
