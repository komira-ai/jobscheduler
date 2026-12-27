# =============================================================================
# test_services.mojo: the real services of `js` and the in-memory output: what
# a closed output refuses, how a file is read and what its failures say, the
# pause, the signal flag and the system's client, random bytes and signals.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_cli import (
    FlagSignals,
    MemoryOutput,
    SleepWaiter,
    SystemServices,
    put,
    read_file_text,
    text_bytes,
)


def _scratch() raises -> String:
    var dir = test_tmpdir() + "/js_cli_services"
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir^


def _write(path: String, data: List[UInt8]) raises:
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(Span(data))
    file.close()


def test_a_memory_output_keeps_what_is_written_and_a_copy_shares_it() raises:
    """Writes through any copy are one text, in order; `bytes` is the same
    content."""
    var first = MemoryOutput()
    var second = first.copy()
    put(first, "ab")
    put(second, "cd")
    assert_equal(first.text(), "abcd")
    assert_equal(second.text(), "abcd")
    assert_equal(len(first.bytes()), 4)


def test_a_closed_output_refuses_every_write_with_its_reason() raises:
    """`closed(why)` raises `why` and keeps nothing."""
    var closed = MemoryOutput.closed("gone")
    var said = String()
    try:
        put(closed, "x")
    except e:
        said = String(e)
    assert_equal(said, "gone")
    assert_equal(closed.text(), "")


def test_a_file_is_read_whole_and_its_failures_have_the_words_of_the_os() raises:
    """A missing file is `No such file or directory (os error 2)`, a directory
    is `Is a directory (os error 21)`, bytes that are not UTF-8 are `stream
    did not contain valid UTF-8`, and a file's text comes back as written."""
    var dir = _scratch()
    var path = dir + "/text"
    _write(path, text_bytes("one\ntwo\n"))
    assert_equal(read_file_text(path), "one\ntwo\n")
    var bad = dir + "/bad"
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFE)
    _write(bad, bytes)
    var said = String()
    try:
        _ = read_file_text(bad)
    except e:
        said = String(e)
    assert_equal(said, "stream did not contain valid UTF-8")
    try:
        _ = read_file_text(dir + "/missing")
    except e:
        said = String(e)
    assert_equal(said, "No such file or directory (os error 2)")
    try:
        _ = read_file_text(dir)
    except e:
        said = String(e)
    assert_equal(said, "Is a directory (os error 21)")


def test_a_pause_of_nothing_returns_and_no_signal_is_waiting() raises:
    """`SleepWaiter` returns after a pause of zero seconds; with no handler
    having flagged a signal, `FlagSignals` has none to give."""
    var waiter = SleepWaiter()
    waiter.wait(0)
    var signals = FlagSignals()
    assert_equal(signals.next(), 0)


def test_the_system_services_draw_random_bytes_and_start_a_client_or_name_the_flag() raises:
    """`fill` overwrites all 16 bytes it is given (two draws differ), and a
    server that is not a URL is refused naming `--server`."""
    var services = SystemServices()
    var a = List[UInt8]()
    var b = List[UInt8]()
    for _ in range(16):
        a.append(0)
        b.append(0)
    services.fill(a)
    services.fill(b)
    assert_equal(len(a), 16)
    assert_false(a == b, "two draws of 16 random bytes are the same")
    var flag = String()
    try:
        _ = services.connect("not a url", _scratch() + "/missing", Optional[String]())
    except e:
        flag = String(e)
    assert_true(flag.startswith("--server: "), flag)


def test_the_system_services_read_text_through_the_file_reader() raises:
    """`read_text` is `read_file_text`."""
    var services = SystemServices()
    var said = String()
    try:
        _ = services.read_text(_scratch() + "/missing")
    except e:
        said = String(e)
    assert_equal(said, "No such file or directory (os error 2)")


def main() raises:
    test_a_memory_output_keeps_what_is_written_and_a_copy_shares_it()
    test_a_closed_output_refuses_every_write_with_its_reason()
    test_a_file_is_read_whole_and_its_failures_have_the_words_of_the_os()
    test_a_pause_of_nothing_returns_and_no_signal_is_waiting()
    test_the_system_services_draw_random_bytes_and_start_a_client_or_name_the_flag()
    test_the_system_services_read_text_through_the_file_reader()
