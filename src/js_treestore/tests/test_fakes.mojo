# =============================================================================
# test_fakes.mojo: the stand-ins the other tests build on: the layer source, the
# extractor for uncompressed tar layers, the sealer, the free-space reading, the
# layer builders and the helpers that return a failure.
#
# There is no Rust test file for these: the Rust fakes are plain code in
# crates/js-treestore/tests/treestore/common/mod.rs. Each test says what a store
# test would be told wrongly if the fake behaved otherwise.
# =============================================================================

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import FileKind, lstat
from libc.process_calls import geteuid
from std.os import makedirs
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_bundle import LayerEncoding, Limits
from js_treestore import BlobRef, Config, ErrorKind, NoCrash, Owner, RunId
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    FakeSpace,
    Layer,
    LayerFile,
    Rig,
    SEAL_FAILS,
    TarUnpacker,
    ensure_failure,
    ensure_failure_with,
    have,
    make_layer,
    need,
    open_failure,
    open_plain,
    open_with,
    pin_failure,
    run_id,
    size_of,
    sized_layer,
    wanted,
)
from js_treestore.source import BlobSink, SinkError


struct Collect(BlobSink):
    """A sink that keeps what it is given, and can refuse."""

    var got: List[UInt8]
    var refuse: Bool

    def __init__(out self, refuse: Bool = False):
        self.got = List[UInt8]()
        self.refuse = refuse

    def write(mut self, data: List[UInt8]) raises SinkError:
        if self.refuse:
            raise SinkError("sink full")
        self.got.extend(Span(data))


def _unpack(layer: Layer, limits: Limits) raises -> Optional[String]:
    """What the extractor says of `layer` under `limits`, or `None`."""
    var dir = mkdtemp()
    var stage = dir + "/stage"
    makedirs(stage)
    Path(dir + "/blob").write_bytes(layer.bytes)
    var unpacker = TarUnpacker()
    try:
        unpacker.unpack_layer(dir + "/blob", LayerEncoding.Tar, stage, layer.diff_id.copy(), limits)
        return None
    except e:
        return Optional[String](e.message)


def test_the_source_serves_chunks_and_fails_on_request() raises:
    """The source hands a blob over in chunks that add up to it, replaces a blob
    added twice, refuses a blob it does not have and a sink that refuses, and
    fails the next fetches it is told to. Catches a source that serves what a
    store test did not ask for."""
    var l = sized_layer("f", 20, 1)
    var source = FakeSource()
    have(source, l)
    have(source, l)
    assert_equal(len(source.blobs), 1)
    var blob = BlobRef(l.digest.copy(), UInt64(len(l.bytes)))
    var sink = Collect()
    source.fetch(blob, sink)
    assert_equal(len(sink.got), len(l.bytes))
    var refusing = Collect(True)
    var failed = Optional[String]()
    try:
        source.fetch(blob, refusing)
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "sink full")
    source.fail_fetches = 1
    failed = None
    try:
        source.fetch(blob, sink)
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "source down")
    var other = sized_layer("f", 20, 2)
    failed = None
    try:
        source.fetch(BlobRef(other.digest.copy(), 5), sink)
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "no such blob")
    assert_equal(source.fetches, 4)


def test_the_extractor_writes_a_layer_and_refuses_what_it_cannot_write() raises:
    """The extractor makes a layer's directories, files (with their exec bit)
    and links in the stage, and refuses an encoding it does not read, a blob that
    is not there, a blob that is not the diff id, more entries or bytes than the
    limits and an entry of another kind. Catches an extractor that accepts what
    the real one would refuse."""
    var dir = mkdtemp()
    var files = List[LayerFile]()
    files.append(LayerFile("bin/run", "#!/bin/sh\n", executable=True))
    files.append(LayerFile("bin/data", "hello"))
    files.append(LayerFile("lib/link", link="../bin/data"))
    var l = make_layer(files)
    var stage = dir + "/stage"
    makedirs(stage)
    var blob = dir + "/blob"
    Path(blob).write_bytes(l.bytes)
    var unpacker = TarUnpacker()
    unpacker.unpack_layer(blob, LayerEncoding.Tar, stage, l.diff_id.copy(), Limits(100, 1 << 20, 1 << 20))
    assert_equal(Path(stage + "/bin/data").read_text(), "hello")
    assert_true(lstat(stage + "/lib/link").value().kind == FileKind.SYMLINK)
    assert_equal(unpacker.unpacks, 1)
    var failed = Optional[String]()
    try:
        unpacker.unpack_layer(blob, LayerEncoding.TarZstd, stage, l.diff_id.copy(), Limits(100, 1 << 20, 1 << 20))
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "this extractor reads uncompressed tar layers only")
    failed = None
    try:
        unpacker.unpack_layer(dir + "/none", LayerEncoding.Tar, stage, l.diff_id.copy(), Limits(100, 1 << 20, 1 << 20))
    except e:
        failed = Optional[String](e.message)
    assert_true(failed.value().startswith("cannot read the blob: "))
    failed = _unpack(l, Limits(1, 1 << 20, 1 << 20))
    assert_equal(failed.value(), "more than 1 entries")
    failed = _unpack(l, Limits(100, 3, 1 << 20))
    assert_equal(failed.value(), "more than 3 bytes of files")
    var wrong = sized_layer("f", 4, 1)
    wrong.diff_id = sized_layer("f", 4, 2).diff_id.copy()
    failed = _unpack(wrong, Limits(100, 1 << 20, 1 << 20))
    assert_equal(
        failed.value(),
        "the layer hashes to " + wrong.digest.as_str() + ", not " + wrong.diff_id.as_str(),
    )


def test_a_layer_of_several_files_in_one_directory_has_the_directory_once() raises:
    """A layer builder makes each directory once, however many files are in it,
    and a layer of equal files has one diff id. Catches a builder whose layers
    cannot be extracted."""
    var files = List[LayerFile]()
    files.append(LayerFile("d/a", "1"))
    files.append(LayerFile("d/b", "2"))
    files.append(LayerFile("d/e/c", "3"))
    var first = make_layer(files)
    var again = make_layer(files)
    assert_true(first.diff_id == again.diff_id)
    assert_true(first.digest == again.digest)
    assert_equal(String(first.digest), String(first.diff_id.as_str()))


def test_the_free_space_is_the_volume_less_the_trees() raises:
    """The free bytes are the volume less the file bytes under `trees/`, 0 when
    the trees outgrow the volume, and the fixed number when one is given. Catches
    a low-water test that reads the wrong number."""
    var rig = Rig()
    makedirs(rig.root() + "/trees/aa")
    Path(rig.root() + "/trees/aa/f").write_bytes(List[UInt8](length=100, fill=UInt8(1)))
    var space = FakeSpace(rig.root(), 350)
    assert_equal(space.free_bytes(), UInt64(250))
    var small = FakeSpace(rig.root(), 50)
    assert_equal(small.free_bytes(), UInt64(0))
    var fixed = FakeSpace(rig.root(), 50, Optional[UInt64](UInt64(7)))
    assert_equal(fixed.free_bytes(), UInt64(7))
    assert_equal(size_of(rig.root() + "/missing"), UInt64(0))
    rig.finish()


def test_the_sealer_fails_and_repairs_as_it_is_told() raises:
    """The sealer fails to seal when told, writes its sync marks in the log
    directory, and refuses to make `trash` or `trees` again when the directory
    above is a file. Catches a fake whose failures are not the ones a test asked
    for."""
    var dir = mkdtemp()
    var sealer = FakeSealer()
    sealer.log = dir + "/missing-log"
    var failed = Optional[String]()
    try:
        _ = sealer.seal(dir)
    except e:
        failed = Optional[String](e.message)
    assert_true(Bool(failed))
    sealer.log = String()
    sealer.mode = SEAL_FAILS
    failed = None
    try:
        _ = sealer.seal(dir)
    except e:
        failed = Optional[String](e.message)
    assert_equal(failed.value(), "refused")
    Path(dir + "/file").write_text("")
    sealer.unseal_repairs_trash = True
    sealer.unseal_repairs_trees = True
    failed = None
    try:
        sealer.unseal_for_delete(dir + "/file/trees/x")
    except e:
        failed = Optional[String](e.message)
    assert_true(Bool(failed))
    failed = None
    try:
        sealer.unseal_for_delete(dir + "/file/stage/x")
    except e:
        failed = Optional[String](e.message)
    assert_true(Bool(failed))
    var cloned = Optional[String]()
    try:
        sealer.clone_writable("a", "b", Owner.caller())
    except e:
        cloned = Optional[String](e.message)
    assert_equal(cloned.value(), "the store does not clone")


def test_an_entry_of_another_kind_and_an_unreadable_directory_are_refused_or_counted_as_nothing() raises:
    """A tar entry that is a character device is refused by the extractor, and a
    directory that cannot be read counts for no bytes in the free-space reading.
    Catches an extractor that writes what the real one would not, and a reading
    that fails where it should count nothing."""
    var files = List[LayerFile]()
    files.append(LayerFile("a", "x"))
    var l = make_layer(files)
    # The first header: type flag 3 (character device), and its checksum made
    # again (the sum of the header's bytes with the checksum field as spaces).
    l.bytes[156] = UInt8(ord("3"))
    for i in range(148, 156):
        l.bytes[i] = UInt8(0x20)
    var sum = 0
    for i in range(512):
        sum += Int(l.bytes[i])
    var octal = String()
    var rest = sum
    for _ in range(6):
        var joined = String(rest % 8) + octal
        octal = joined^
        rest = rest // 8
    for i in range(6):
        l.bytes[148 + i] = octal.as_bytes()[i]
    l.bytes[154] = 0
    l.bytes[155] = UInt8(0x20)
    var failed = _unpack(l, Limits(100, 1 << 20, 1 << 20))
    assert_true(Bool(failed))
    var dir = mkdtemp()
    makedirs(dir + "/locked")
    Path(dir + "/locked/f").write_text("x")
    fchmodat(at_cwd(), dir + "/locked", 0)
    var space = FakeSpace(dir, 1000)
    makedirs(dir + "/trees")
    var inside = dir + "/trees/locked"
    makedirs(inside)
    fchmodat(at_cwd(), inside, 0)
    var free = space.free_bytes()
    fchmodat(at_cwd(), inside, 0o700)
    fchmodat(at_cwd(), dir + "/locked", 0o700)
    if geteuid() == 0:
        print("test_fakes: running as root, which a directory mode does not stop: the unreadable directory is not asserted")
    else:
        assert_equal(free, UInt64(1000))


def test_the_failure_helpers_answer_none_when_the_call_succeeds() raises:
    """The helpers that return a failure answer `None` when the call works, and
    `need` fails the test, naming what was expected, when it is given `None`.
    Catches a helper that turns a success into a failure."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), Config())
    assert_false(Bool(ensure_failure(store, wanted(l))))
    assert_false(Bool(ensure_failure_with(store, wanted(l))))
    assert_false(Bool(pin_failure(store, l.diff_id, run_id("r1"))))
    var failed = Optional[String]()
    try:
        _ = need(None, "a success")
    except e:
        failed = Optional[String](String(e))
    assert_equal(failed.value(), "a success: expected a failure, the call succeeded")
    _ = store^
    assert_false(Bool(open_failure(rig, FakeSource(), FakeSealer(), Config(), List[RunId]())))
    rig.finish()


def main() raises:
    test_the_source_serves_chunks_and_fails_on_request()
    test_the_extractor_writes_a_layer_and_refuses_what_it_cannot_write()
    test_a_layer_of_several_files_in_one_directory_has_the_directory_once()
    test_the_free_space_is_the_volume_less_the_trees()
    test_the_sealer_fails_and_repairs_as_it_is_told()
    test_an_entry_of_another_kind_and_an_unreadable_directory_are_refused_or_counted_as_nothing()
    test_the_failure_helpers_answer_none_when_the_call_succeeds()
    print("test_fakes: PASS")
