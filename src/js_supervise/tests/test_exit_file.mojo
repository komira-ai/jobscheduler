# =============================================================================
# test_exit_file.mojo: the exit record on disk: written whole, read back, and
# the files that are refused.
#
# Ports these tests of crates/js-supervise/src/tests.rs, in their order:
#   a_record_is_written_whole_and_read_back_as_it_was and
#   a_record_file_that_is_not_a_plain_small_file_is_refused.
#
# Differences from the Rust tests: the pipe of the second test is a descriptor
# (`load_record_fd` reads the one the test made), because komira has no call
# that makes a named pipe and this repository makes no FFI of its own; the text
# of a failed system call is komira's (`openat(...): ELOOP (errno 40)`), so a
# test asserts the path in front of it and the errno's name in it. A test
# removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from std.sys.info import CompilationTarget

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.path_calls import lstat
from libc.posix_io import RawWriteFd
from supervisor.proc_ffi import proc_close, proc_pipe, proc_write

from js_supervise import (
    ExitRecord,
    ExitRecordError,
    LogTail,
    MAX_RECORD,
    RunEnd,
    StreamTail,
    exit_record_path,
    load_record_fd,
    read_exit_record,
    staged_record_path,
    supervisor_path,
    write_record,
)


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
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
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _stream(text: String, total: UInt64, cut: Bool) -> StreamTail:
    return StreamTail(_bytes(text), total, cut)


def _a_record() -> ExitRecord:
    return ExitRecord(
        RunEnd.Exited(7), LogTail(_stream("out\n", 4, False), _stream("err\n", 9, True)), UInt64(1234)
    )


def _read_refusal(lease: String) -> ExitRecordError:
    """Why the exit record of `lease` is refused; the test fails when it is
    read."""
    try:
        _ = read_exit_record(lease)
    except e:
        return e.copy()
    return ExitRecordError("", "was read")


def _write_refusal(lease: String) -> ExitRecordError:
    """Why the record cannot be written into `lease`."""
    try:
        write_record(lease, _a_record())
    except e:
        return e.copy()
    return ExitRecordError("", "was written")


def test_the_paths_of_a_lease_directory() raises:
    """The exit record, its staged file and the supervisor file are in the
    lease directory under their names, with one slash after a directory that
    ends in one."""
    assert_equal(exit_record_path("/state/lease"), "/state/lease/exit.json")
    assert_equal(exit_record_path("/state/lease/"), "/state/lease/exit.json")
    assert_equal(staged_record_path("/state/lease"), "/state/lease/.exit.json.tmp")
    assert_equal(supervisor_path("/state/lease"), "/state/lease/supervisor")
    assert_equal(supervisor_path("lease/"), "lease/supervisor")
    print("  test_the_paths_of_a_lease_directory: PASS")


def test_a_record_is_written_whole_and_read_back_as_it_was() raises:
    """Every kind of end, every byte value in a tail, the counts and flags of
    both streams come back as written; the staged file is gone and the record
    is readable by its writer alone."""
    var lease = _scratch()
    assert_false(Bool(read_exit_record(lease)))
    var every = List[UInt8]()
    for i in range(256):
        every.append(UInt8(i))
    var records = List[ExitRecord]()
    records.append(_a_record())
    records.append(ExitRecord(RunEnd.Exited(-1), _a_record().tail.copy(), UInt64(1234)))
    records.append(
        ExitRecord(
            RunEnd.Failed('crun run: "quoted"\nsecond line ' + chr(0xE9)),
            LogTail(StreamTail(every^, UInt64.MAX, True), StreamTail()),
            UInt64.MAX,
        )
    )
    for record in records:
        write_record(lease, record)
        var read = read_exit_record(lease)
        assert_true(Bool(read))
        assert_true(read.value() == record)
        assert_false(exists(staged_record_path(lease)))
    var entry = lstat(exit_record_path(lease))
    assert_true(Bool(entry))
    assert_equal(entry.value().mode & 0o777, 0o600)
    _remove_tree(lease)
    print("  test_a_record_is_written_whole_and_read_back_as_it_was: PASS")


def test_a_record_file_that_is_not_a_plain_small_file_is_refused() raises:
    """A missing record is none yet; a link (even to a good record) and a
    directory are refused, and a file over the cap is refused where one at the
    cap is read as far as the cap allows; each refusal names the file."""
    var lease = _scratch()
    var path = exit_record_path(lease)
    write_record(lease, _a_record())
    var good_text = String()
    with open(path, "r") as f:
        good_text = f.read()
    remove(path)

    symlink(lease + "/elsewhere", path)
    var link = _read_refusal(lease)
    assert_equal(link.path, path)
    assert_true("ELOOP" in link.reason, link.reason)
    remove(path)
    with open(lease + "/real", "w") as f:
        f.write(good_text)
    symlink(lease + "/real", path)
    var to_good = _read_refusal(lease)
    assert_equal(to_good.path, path)
    assert_true("ELOOP" in to_good.reason, to_good.reason)
    remove(path)

    mkdir(path)
    assert_equal(String(_read_refusal(lease)), path + ": not a regular file")
    rmdir(path)

    var blank = List[UInt8](length=MAX_RECORD + 1, fill=UInt8(32))
    var long = RawWriteFd.open_truncate(path)
    long.write_bytes(Span(blank))
    long.close()
    assert_equal(String(_read_refusal(lease)), path + ": longer than an exit record can be")
    var at_cap = RawWriteFd.open_truncate(path)
    at_cap.write_bytes(Span(blank)[0:MAX_RECORD])
    at_cap.close()
    var why = String(_read_refusal(lease))
    assert_true(why.startswith(path + ": not JSON: JsonError:"), why)
    with open(path, "w") as f:
        f.write(good_text)
    var read = read_exit_record(lease)
    assert_true(read.value() == _a_record())
    _remove_tree(lease)
    print("  test_a_record_file_that_is_not_a_plain_small_file_is_refused: PASS")


def test_a_pipe_is_not_a_record_and_is_not_waited_on() raises:
    """A descriptor that is a pipe is refused as not a regular file, whether or
    not anything was written to it, without a wait for a writer to close."""
    var read_end = Int32(-1)
    var write_end = Int32(-1)
    assert_equal(Int(proc_pipe(read_end, write_end)), 0)
    var empty = String()
    try:
        _ = load_record_fd(read_end, "the pipe")
    except e:
        empty = String(e)
    assert_equal(empty, "the pipe: not a regular file")
    var text = _bytes("{}")
    assert_equal(proc_write(write_end, Span(text)), 2)
    var full = String()
    try:
        _ = load_record_fd(read_end, "the pipe")
    except e:
        full = String(e)
    assert_equal(full, "the pipe: not a regular file")
    proc_close(read_end)
    proc_close(write_end)
    print("  test_a_pipe_is_not_a_record_and_is_not_waited_on: PASS")


def test_a_closed_descriptor_is_refused_with_the_errno() raises:
    """A descriptor that is not open is refused by the call that asks what it
    is, naming the file."""
    var why = String()
    try:
        _ = load_record_fd(Int32(987654), "gone")
    except e:
        why = String(e)
    assert_equal(why, "gone: fstat(fd 987654): EBADF (errno 9)")
    print("  test_a_closed_descriptor_is_refused_with_the_errno: PASS")


def test_a_record_file_that_cannot_be_read_is_refused_with_the_errno() raises:
    """A regular file open for writing only cannot be read: the refusal names
    the file and the errno the read gave (EBADF, 9)."""
    var lease = _scratch()
    var path = lease + "/write-only"
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE, 0o600)
    var why = String()
    try:
        _ = load_record_fd(fd.raw(), path)
    except e:
        why = String(e)
    _ = fd^
    assert_equal(why, path + ": read failed: errno 9")
    _remove_tree(lease)
    print("  test_a_record_file_that_cannot_be_read_is_refused_with_the_errno: PASS")


def test_a_stale_staged_file_is_written_over() raises:
    """A staged file a crashed writer left, longer than the record, is
    truncated and renamed into place: the record read is the new one, whole."""
    var lease = _scratch()
    with open(staged_record_path(lease), "w") as f:
        f.write(String("x") * 5000)
    write_record(lease, _a_record())
    assert_false(exists(staged_record_path(lease)))
    var read = read_exit_record(lease)
    assert_true(read.value() == _a_record())
    var names = listdir(lease)
    assert_equal(len(names), 1)
    assert_equal(names[0], "exit.json")
    _remove_tree(lease)
    print("  test_a_stale_staged_file_is_written_over: PASS")


def test_a_record_that_cannot_be_written_says_which_file() raises:
    """A lease directory that is not there or is a file fails at the staged
    file; a record's name that is a directory fails at the rename, which
    names the record and leaves the staged file; each says the errno."""
    var lease = _scratch()
    var missing = lease + "/no-such-directory"
    var gone = _write_refusal(missing)
    assert_equal(gone.path, staged_record_path(missing))
    assert_true("ENOENT" in gone.reason, gone.reason)
    with open(lease + "/a-file", "w") as f:
        f.write("x")
    var not_a_directory = _write_refusal(lease + "/a-file")
    assert_equal(not_a_directory.path, staged_record_path(lease + "/a-file"))
    assert_true("ENOTDIR" in not_a_directory.reason, not_a_directory.reason)
    mkdir(exit_record_path(lease))
    var in_the_way = _write_refusal(lease)
    assert_equal(in_the_way.path, exit_record_path(lease))
    assert_true("renameat" in in_the_way.reason, in_the_way.reason)
    assert_true(exists(staged_record_path(lease)))
    _remove_tree(lease)
    print("  test_a_record_that_cannot_be_written_says_which_file: PASS")


def test_a_record_that_cannot_be_stored_says_the_staged_file() raises:
    """A staged file whose writes fail (the lease's staged name is a link to
    `/dev/full`, which refuses every write) fails the write, naming
    the staged file, and no record is made. Linux has `/dev/full`; elsewhere
    the test says so and does not run."""
    comptime if CompilationTarget.is_linux():
        var lease = _scratch()
        symlink("/dev/full", staged_record_path(lease))
        var refused = _write_refusal(lease)
        assert_equal(refused.path, staged_record_path(lease))
        assert_true(
            refused.reason.startswith("the exit record: write(2) returned -1 for a "), refused.reason
        )
        assert_false(exists(exit_record_path(lease)))
        _remove_tree(lease)
    else:
        print("  (not Linux: no /dev/full, so the write cannot be made to fail; not run)")
    print("  test_a_record_that_cannot_be_stored_says_the_staged_file: PASS")


def main() raises:
    test_the_paths_of_a_lease_directory()
    test_a_record_is_written_whole_and_read_back_as_it_was()
    test_a_record_file_that_is_not_a_plain_small_file_is_refused()
    test_a_pipe_is_not_a_record_and_is_not_waited_on()
    test_a_closed_descriptor_is_refused_with_the_errno()
    test_a_record_file_that_cannot_be_read_is_refused_with_the_errno()
    test_a_stale_staged_file_is_written_over()
    test_a_record_that_cannot_be_written_says_which_file()
    test_a_record_that_cannot_be_stored_says_the_staged_file()
    print("test_exit_file: PASS")
