# =============================================================================
# test_edges.mojo: the failure paths of the store's own helpers: what its disk
# calls say when a call fails, how an error text is quoted, what a blob sink
# does with a failing write, and what the sealer's system calls report.
#
# There is no Rust test file for these: Rust reached them through `io::Error`
# and `format!("{:?}")`, which the Rust standard library tests. Each test names
# the helper it drives and asserts the message by exact equality or by the
# errno it carries.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.owned_fd import OwnedFd
from std.os import makedirs
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Digest, ErrorKind, FetchError, LabelError, Owner, SealError, StoreError, UnpackError
from js_treestore._disk import (
    create_exclusive,
    make_dir,
    make_dirs,
    names,
    names_or_none,
    remove_file,
    remove_tree,
    rename_path,
    sync_dir,
    sync_fd,
    write_fd,
)
from js_treestore.mac.seal import (
    _chown_link,
    _fchmod,
    _fchown,
    _fstat,
    _list,
    _open,
    _statat,
    _unlink,
)
from js_treestore.store import create_lock_file
from js_treestore.values import _PartSink


def _io(failure: Optional[StoreError]) raises -> StoreError:
    if not failure:
        raise Error("expected an IO failure, the call succeeded")
    assert_true(failure.value().kind() == ErrorKind.IO)
    return failure.value().copy()


def test_the_disk_helpers_say_what_they_were_doing_when_a_call_fails() raises:
    """Each disk helper that fails is an `IO` failure whose `what` is the thing
    being done: a directory under a file, a directory that cannot be synced, a
    file that cannot be made twice, a write to a descriptor that is not open, a
    directory that is not there. Catches a failure that is reported under
    another name or not at all."""
    var dir = mkdtemp()
    Path(dir + "/file").write_text("x")
    var failed = Optional[StoreError]()
    try:
        make_dirs(dir + "/file/below")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "create store directory")
    failed = None
    try:
        make_dir(dir + "/file", 0o700)
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "create store directory")
    failed = None
    try:
        sync_dir(dir + "/missing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "sync directory")
    failed = None
    try:
        sync_fd(-1, "sync thing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "sync thing")
    failed = None
    var bytes = List[UInt8](length=1, fill=UInt8(0))
    try:
        write_fd(-1, Span(bytes), "write thing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "write thing")
    failed = None
    try:
        _ = create_exclusive(dir + "/file", 0o600, "make thing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "make thing")
    failed = None
    try:
        _ = names(dir + "/missing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "read directory")
    assert_equal(len(names_or_none(dir + "/missing")), 0)
    assert_equal(len(names_or_none(dir)), 1)
    var refused = rename_path(dir + "/missing", dir + "/other")
    assert_true(Bool(refused))
    assert_true("ENOENT" in refused.value())
    assert_false(Bool(rename_path(dir + "/file", dir + "/moved")))
    remove_file(dir + "/nothing")
    remove_tree(dir)
    assert_false(Path(dir).exists())


def test_a_directory_that_cannot_be_made_is_an_io_failure() raises:
    """A name too long for the file system fails `make_dirs` with `IO` of `create
    store directory`. Catches a directory taken for made when the system
    refused it."""
    var dir = mkdtemp()
    var failed = Optional[StoreError]()
    try:
        make_dirs(dir + "/" + String("a") * 300)
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "create store directory")


def test_a_lock_file_that_cannot_be_opened_is_an_io_failure() raises:
    """A lock file in a directory that is not there fails with `IO` of `open
    lock file`. Catches a store that starts without its lock."""
    var dir = mkdtemp()
    var failed = Optional[StoreError]()
    try:
        _ = create_lock_file(dir + "/missing")
    except e:
        failed = Optional[StoreError](e.copy())
    assert_equal(_io(failed).head.what, "open lock file")


def test_a_blob_that_cannot_be_written_is_a_sink_failure() raises:
    """A sink on a descriptor that is not open for writing fails the write with
    the `IO` text, and a write past the cap fails with the cap's text. Catches
    a blob write error taken for success."""
    var dir = mkdtemp()
    Path(dir + "/blob").write_text("x")
    var fd = openat(at_cwd(), dir + "/blob", OpenFlags.READ_ONLY)
    var sink = _PartSink(fd^, 4)
    var data = List[UInt8](length=2, fill=UInt8(1))
    var failed = Optional[String]()
    try:
        sink.write(data)
    except e:
        failed = Optional[String](e.message)
    assert_true(Bool(failed))
    assert_true(failed.value().startswith("write blob: "))
    var over = List[UInt8](length=5, fill=UInt8(1))
    failed = None
    try:
        sink.write(over)
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "blob over its size cap")


def test_a_text_is_quoted_as_rust_quotes_a_debug_string() raises:
    """A label error writes its text in quotes with the quote, backslash, line
    feed, carriage return, tab, nul, other control characters and delete
    escaped, and a non-ASCII character copied. Catches a quoting that differs
    from Rust's `{:?}`."""
    var text = String("a\"b\\c\nd\re\tf") + chr(0) + chr(1) + chr(0x1F) + chr(0x7F) + "é"
    assert_equal(
        String(LabelError("run id", text)),
        'invalid run id: "a\\"b\\\\c\\nd\\re\\tf\\0\\u{1}\\u{1f}\\u{7f}é"',
    )


def test_a_digest_with_the_wrong_prefix_is_refused() raises:
    """A text of the right length that does not start with `sha256:` is
    refused. Catches a prefix that is not compared."""
    var failed = Optional[LabelError]()
    try:
        _ = Digest.parse("sha257:" + String("a") * 64)
    except e:
        failed = Optional[LabelError](e^)
    assert_true(Bool(failed))
    assert_equal(String(SealError("why")), "why")
    assert_equal(String(FetchError("down")), "down")
    assert_equal(String(UnpackError("bad")), "bad")


def test_the_sealers_system_calls_report_their_failures() raises:
    """Each system call of the sealer raises a `SealError` that names the call
    and its errno when it fails: here on a descriptor that is not open, a name
    that is not there and a directory that cannot be read. Catches a failed call
    taken for success."""
    var dir = mkdtemp()
    var fd = openat(at_cwd(), dir, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    var owner = Owner.caller()
    var seen = List[String]()
    try:
        _ = _open(-1, "x", OpenFlags.READ_ONLY)
    except e:
        seen.append(e.message)
    try:
        _ = _fstat(-1)
    except e:
        seen.append(e.message)
    try:
        _ = _statat(-1, "x")
    except e:
        seen.append(e.message)
    try:
        _ = _statat(fd.raw(), "missing")
    except e:
        seen.append(e.message)
    try:
        _fchown(-1, owner)
    except e:
        seen.append(e.message)
    try:
        _fchmod(-1, 0o700)
    except e:
        seen.append(e.message)
    try:
        _chown_link(-1, "x", owner)
    except e:
        seen.append(e.message)
    try:
        _unlink(-1, "x", False)
    except e:
        seen.append(e.message)
    try:
        _ = _list(dir + "/missing")
    except e:
        seen.append(e.message)
    _ = fd^
    assert_equal(len(seen), 9)
    for i in range(8):
        assert_true("EBADF" in seen[i] or "ENOENT" in seen[i], String(i) + ": " + seen[i])
    assert_true("ENOENT" in seen[3], seen[3])
    assert_true("ENOENT" in seen[8], seen[8])


def main() raises:
    test_the_disk_helpers_say_what_they_were_doing_when_a_call_fails()
    test_a_directory_that_cannot_be_made_is_an_io_failure()
    test_a_lock_file_that_cannot_be_opened_is_an_io_failure()
    test_a_blob_that_cannot_be_written_is_a_sink_failure()
    test_a_text_is_quoted_as_rust_quotes_a_debug_string()
    test_a_digest_with_the_wrong_prefix_is_refused()
    test_the_sealers_system_calls_report_their_failures()
    print("test_edges: PASS")
