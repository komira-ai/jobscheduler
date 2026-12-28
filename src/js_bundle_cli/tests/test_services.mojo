# =============================================================================
# test_services.mojo: what the program takes from outside itself: the files its
# flags name, and the two streams it writes.
#
# `SystemServices.read_text` is the call `push` makes for `--password-file`
# (including `/dev/stdin`); the Rust program reads the file with `std::fs` and
# says `<path>: <io error>`, so these tests hold the words of the error. A
# `MemoryOutput` keeps what it is given and its copies share it; one made with
# `closed` refuses every write.
# =============================================================================

from std.testing import assert_equal

from js_bundle_cli import MemoryOutput, SystemServices
from js_bundle_cli.testing import FakeServices, Scratch, fs_write, fs_write_bytes


def _failure_of_read(services: SystemServices, path: String) -> String:
    try:
        _ = services.read_text(path)
    except e:
        return String(e)
    return String()


def test_a_file_is_read_whole_as_text() raises:
    """`read_text` of a file is its text, line ends and all."""
    var work = Scratch()
    var file = work.join("password")
    fs_write(file, "s3cret\r\n")
    assert_equal(SystemServices().read_text(file), "s3cret\r\n")
    work.remove()


def test_a_missing_file_raises_the_operating_systems_words() raises:
    """A file that is not there raises `No such file or directory (os error 2)`."""
    var work = Scratch()
    assert_equal(
        _failure_of_read(SystemServices(), work.join("missing")),
        "No such file or directory (os error 2)",
    )
    work.remove()


def test_a_file_that_is_not_text_raises() raises:
    """Bytes that are not UTF-8 raise `stream did not contain valid UTF-8`."""
    var work = Scratch()
    var file = work.join("not-text")
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFE)
    fs_write_bytes(file, bytes)
    assert_equal(_failure_of_read(SystemServices(), file), "stream did not contain valid UTF-8")
    work.remove()


def test_a_directory_is_not_a_file_to_read() raises:
    """A directory raises the system's `Is a directory (os error 21)`."""
    var work = Scratch()
    assert_equal(_failure_of_read(SystemServices(), work.path()), "Is a directory (os error 21)")
    work.remove()


def test_the_fake_answers_a_path_it_was_told_to_and_reads_the_rest_from_disk() raises:
    """`FakeServices` answers a served path with its text and records every path
    asked for, in order; any other path is read from disk as the real services do."""
    var work = Scratch()
    var file = work.join("password")
    fs_write(file, "from disk\n")
    var services = FakeServices()
    services.answer("/dev/stdin", "from the fake\n")
    assert_equal(services.read_text("/dev/stdin"), "from the fake\n")
    assert_equal(services.read_text(file), "from disk\n")
    var log = services.read_log()
    assert_equal(len(log), 2)
    assert_equal(log[0], "/dev/stdin")
    assert_equal(log[1], file)
    work.remove()


def test_a_memory_output_keeps_what_it_is_given_and_its_copies_share_it() raises:
    """Writes to a copy are seen by the original; `text` and `bytes` agree."""
    var output = MemoryOutput()
    var copy = output.copy()
    copy.write(List[UInt8](String("one\n").as_bytes()))
    output.write(List[UInt8](String("two\n").as_bytes()))
    assert_equal(output.text(), "one\ntwo\n")
    assert_equal(len(copy.bytes()), 8)


def test_a_closed_output_refuses_every_write_with_its_reason() raises:
    """A `closed` output raises its reason and keeps nothing."""
    var output = MemoryOutput.closed("closed for the test")
    var raised = String()
    try:
        output.write(List[UInt8](String("x").as_bytes()))
    except e:
        raised = String(e)
    assert_equal(raised, "closed for the test")
    assert_equal(output.text(), "")


def main() raises:
    test_a_file_is_read_whole_as_text()
    test_a_missing_file_raises_the_operating_systems_words()
    test_a_file_that_is_not_text_raises()
    test_a_directory_is_not_a_file_to_read()
    test_the_fake_answers_a_path_it_was_told_to_and_reads_the_rest_from_disk()
    test_a_memory_output_keeps_what_it_is_given_and_its_copies_share_it()
    test_a_closed_output_refuses_every_write_with_its_reason()
    print("test_services: PASS")
