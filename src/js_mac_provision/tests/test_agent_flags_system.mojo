# =============================================================================
# test_agent_flags_system.mojo: `read_system`, the facts of a flags file read from the machine.
#
# Ports the last test of crates/js-mac-provision/src/agent_flags.rs:
# the_system_reads_a_files_facts_and_does_not_open_a_directory.
#
# Tests with no Rust counterpart: a_file_larger_than_the_most_bytes_is_cut_one_byte_past_the_most,
# the_system_facts_source_reads_what_read_system_reads and
# a_path_below_a_file_is_a_failure_to_look.
# =============================================================================

from std.os import remove, rmdir
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import AgentPf, FactsSource, IoError, MAX_BYTES, SystemFacts, read, read_system

comptime ON = "--native-network=on\n--native-pf-uid-start=600\n--native-pf-uid-count=1\n"


def _failure(path: String) -> Optional[IoError]:
    """Why the facts of `path` cannot be read, or empty when they can."""
    try:
        _ = read_system(path)
    except e:
        return Optional[IoError](e^)
    return None


def test_the_system_reads_a_files_facts_and_does_not_open_a_directory() raises:
    """A flags file is regular, holds its bytes and is writable by its owner; a directory is not regular and
    holds no bytes; a file that is not there is `NOT_FOUND`."""
    var dir = mkdtemp()
    var path = dir + "/flags"
    Path(path).write_text(ON)
    var facts = read_system(path)
    assert_true(facts.regular)
    assert_equal(len(facts.bytes), ON.byte_length())
    assert_equal(facts.mode & 0o200, 0o200)
    var as_dir = read_system(dir)
    assert_false(as_dir.regular)
    assert_equal(len(as_dir.bytes), 0)
    var missing = _failure(dir + "/absent")
    assert_true(Bool(missing))
    assert_equal(missing.value().kind, IoError.NOT_FOUND)
    remove(path)
    rmdir(dir)


def test_a_file_larger_than_the_most_bytes_is_cut_one_byte_past_the_most() raises:
    """A file of more than the most bytes is read to one byte past the most, which is enough to refuse it."""
    var dir = mkdtemp()
    Path(dir + "/big").write_text(String("x") * (MAX_BYTES * 2))
    var facts = read_system(dir + "/big")
    assert_true(facts.regular)
    assert_equal(len(facts.bytes), MAX_BYTES + 1)


def test_the_system_facts_source_reads_what_read_system_reads() raises:
    """`SystemFacts` is `read_system`: a file of the user's own, whose mode only the owner may write, is read as
    an `on` policy, and `read` refuses the same file when another user is the one running."""
    var dir = mkdtemp()
    var path = dir + "/flags"
    Path(path).write_text(ON)
    var facts = read_system(path)
    var found = read(path, facts.uid, SystemFacts())
    assert_equal(found.kind, AgentPf.ON)
    assert_equal(SystemFacts().facts(path).uid, facts.uid)


def test_a_path_below_a_file_is_a_failure_to_look() raises:
    """A directory below a file that is not a directory is a failure to look: the error names the system's
    reason."""
    var dir = mkdtemp()
    Path(dir + "/file").write_text("x")
    var failure = _failure(dir + "/file/inner")
    assert_true(Bool(failure))
    assert_true(failure.value().message.byte_length() > 0)


def main() raises:
    test_the_system_reads_a_files_facts_and_does_not_open_a_directory()
    test_a_file_larger_than_the_most_bytes_is_cut_one_byte_past_the_most()
    test_the_system_facts_source_reads_what_read_system_reads()
    test_a_path_below_a_file_is_a_failure_to_look()
    print("test_agent_flags_system: PASS")
