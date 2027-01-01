# =============================================================================
# test_layout_hostile.mojo: a layout directory is data someone else wrote, and
# is read like a hostile one: no link is followed below the root, only regular
# files are read, an unknown version, a missing blob and a manifest the index
# does not list are refused, each with the layout fault and the path it names.
#
# The ported tests of crates/js-oci/tests/layout.rs
# (`a_layout_of_an_unknown_version_is_refused`, `a_missing_blob_is_refused`,
# `a_blob_that_is_a_symlink_is_refused`,
# `a_blob_directory_that_leaves_the_layout_is_refused`,
# `a_blob_path_of_the_wrong_kind_of_file_is_refused`,
# `a_manifest_the_index_does_not_list_is_refused`,
# `a_symlinked_index_or_marker_is_refused`,
# `a_hard_linked_blob_with_the_right_bytes_is_read`,
# `a_missing_root_or_blobs_directory_is_unreadable`).
#
# NOT ported: `a_fifo_where_a_file_belongs_is_refused`. It makes a FIFO with
# mkfifo(3), which neither komira's `libc` nor Mojo's standard library has, and
# a test may not start a program to make one (the hermetic rule). What it holds
# is held in part by the directory standing in the place of a blob, which is
# refused by the same `fstat` check (`a_blob_path_of_the_wrong_kind_of_file_is_refused`);
# a FIFO is opened without blocking, which a Mojo layout reader does with the
# same `NONBLOCK` flag, and is not tested. Step J18 may add `mkfifo` to `libc`.
#
# Differences from the Rust tests: a refusal is an `OciError` of kind `LAYOUT`
# whose `fault` is a `LayoutFault` constant, `path` the path (or file, digest,
# or version) the Rust variant carries, and `not_found` whether an unreadable
# path was not there; links are made with komira's `symlinkat` and
# `link_create_only`.
# =============================================================================

from std.os import mkdir, remove, rmdir
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, renameat, symlinkat
from libc.path_calls import LinkAnswer, link_create_only

from js_oci import (
    BlobSink,
    Digest,
    Kind,
    Layout,
    LayoutFault,
    OciError,
    OciErrorKind,
    fetch_config,
)
from js_oci.testing import (
    Artifact,
    Scratch,
    blob_path,
    remove_tree,
    write_file,
    write_index,
    write_layout,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _bundle() -> Artifact:
    var layers = List[List[UInt8]]()
    layers.append(_bytes("first layer"))
    layers.append(_filled(7, 200000))
    return Artifact.bundle(layers^)


struct _Keep(BlobSink, Movable):
    var bytes: List[UInt8]
    var finished: Bool

    def __init__(out self):
        self.bytes = List[UInt8]()
        self.finished = False

    def write(mut self, chunk: Span[UInt8, _]) raises:
        self.bytes.extend(chunk)

    def finish(mut self) raises:
        self.finished = True


struct _World(Movable):
    """A layout of the bundle under a scratch directory, and the bundle."""

    var scratch: Scratch
    var artifact: Artifact

    def __init__(out self) raises:
        var scratch = Scratch("hostile")
        var artifact = _bundle()
        write_layout(scratch.path, artifact)
        self.scratch = scratch^
        self.artifact = artifact^


def _none() -> OciError:
    return OciError(OciErrorKind.NONE, String(""))


def _open_refusal(root: String) -> OciError:
    try:
        _ = Layout.open(root)
    except e:
        return e^
    return _none()


def _manifest_refusal(layout: Layout, digest: Digest) -> OciError:
    try:
        _ = layout.fetch_manifest(digest, Kind.bundle())
    except e:
        return e^
    return _none()


def _is_fault(err: OciError, fault: Int) -> Bool:
    return err.kind == OciErrorKind.LAYOUT and err.fault == fault


def _hex_path(digest: Digest) -> String:
    return "blobs/sha256/" + digest.hex()


def _rename(old: String, new: String) raises:
    renameat(at_cwd(), old, at_cwd(), new)


def test_a_layout_of_an_unknown_version_is_refused() raises:
    var world = _World()
    var scratch = world.scratch.path
    _ = Layout.open(scratch)
    var marker = world.scratch.join("oci-layout")
    write_file(marker, _bytes('{"imageLayoutVersion":"1.1.0"}'))
    var version = _open_refusal(scratch)
    assert_true(_is_fault(version, LayoutFault.VERSION), String(version))
    assert_true(version.path.find("1.1.0").or_else(-1) >= 0, version.path)
    assert_true(String(version).find("only version 1.0.0").or_else(-1) >= 0, String(version))
    var bodies = List[String]()
    bodies.append("{}")
    bodies.append("not json")
    bodies.append("")
    for body in bodies:
        write_file(marker, _bytes(body))
        var malformed = _open_refusal(scratch)
        assert_true(_is_fault(malformed, LayoutFault.MALFORMED), "'" + body + "': " + String(malformed))
        assert_equal(malformed.path, "oci-layout")
        assert_true(String(malformed).find("oci-layout").or_else(-1) >= 0)
    remove(marker)
    var absent = _open_refusal(scratch)
    assert_true(_is_fault(absent, LayoutFault.UNREADABLE), String(absent))
    assert_equal(absent.path, "oci-layout")
    assert_true(absent.not_found)
    assert_true(String(absent).find("cannot be read").or_else(-1) >= 0)


def test_a_missing_blob_is_refused() raises:
    var kind = Kind.bundle()
    var world = _World()
    var artifact = world.artifact.copy()
    var layout = Layout.open(world.scratch.path)
    var manifest = layout.fetch_manifest(artifact.digest, kind)
    var layer = manifest.layers()[0].copy()
    remove(blob_path(world.scratch.path, layer.digest()))
    var sink = _Keep()
    var layer_err = _none()
    try:
        layout.fetch_blob(layer, sink)
    except e:
        layer_err = e^
    assert_true(_is_fault(layer_err, LayoutFault.UNREADABLE), String(layer_err))
    assert_equal(layer_err.path, _hex_path(layer.digest()))
    assert_true(layer_err.not_found)
    remove(blob_path(world.scratch.path, Digest.of(artifact.config)))
    var config_err = _none()
    try:
        _ = fetch_config(layout, manifest, kind)
    except e:
        config_err = e^
    assert_true(_is_fault(config_err, LayoutFault.UNREADABLE), String(config_err))
    remove(blob_path(world.scratch.path, artifact.digest))
    var manifest_err = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(manifest_err, LayoutFault.UNREADABLE), String(manifest_err))


def test_a_blob_that_is_a_symlink_is_refused() raises:
    var kind = Kind.bundle()
    var world = _World()
    var artifact = world.artifact.copy()
    var elsewhere = Scratch("elsewhere")
    var layout = Layout.open(world.scratch.path)
    var manifest = layout.fetch_manifest(artifact.digest, kind)
    var layer_digest = manifest.layers()[0].digest()
    var blobs = List[Digest]()
    blobs.append(layer_digest.copy())
    blobs.append(artifact.digest.copy())
    var contents = List[List[UInt8]]()
    contents.append(artifact.layers[0].copy())
    contents.append(artifact.manifest.copy())
    for i in range(2):
        var target = elsewhere.join(blobs[i].hex())
        write_file(target, contents[i])
        var path = blob_path(world.scratch.path, blobs[i])
        remove(path)
        symlinkat(target, at_cwd(), path)
    var sink = _Keep()
    var linked = _none()
    try:
        layout.fetch_blob(manifest.layers()[0], sink)
    except e:
        linked = e^
    assert_true(_is_fault(linked, LayoutFault.SYMLINK), String(linked))
    assert_equal(linked.path, _hex_path(layer_digest))
    assert_true(String(linked).find("without following").or_else(-1) >= 0)
    assert_false(sink.finished)
    var manifest_err = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(manifest_err, LayoutFault.SYMLINK), String(manifest_err))


def test_a_blob_directory_that_leaves_the_layout_is_refused() raises:
    var names = List[String]()
    names.append("blobs")
    names.append("blobs/sha256")
    for name in names:
        var world = _World()
        var elsewhere = Scratch("escaped")
        var target = elsewhere.join("moved")
        _rename(world.scratch.join(name), target)
        symlinkat(target, at_cwd(), world.scratch.join(name))
        var layout = Layout.open(world.scratch.path)
        var refused = _manifest_refusal(layout, world.artifact.digest)
        assert_true(_is_fault(refused, LayoutFault.SYMLINK), name + ": " + String(refused))
        assert_equal(refused.path, name)


def test_a_blob_path_of_the_wrong_kind_of_file_is_refused() raises:
    var world = _World()
    var artifact = world.artifact.copy()
    var layout = Layout.open(world.scratch.path)
    var manifest_path = blob_path(world.scratch.path, artifact.digest)
    remove(manifest_path)
    mkdir(manifest_path)
    var directory = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(directory, LayoutFault.NOT_REGULAR), String(directory))
    assert_true(directory.path.endswith(artifact.digest.hex()), directory.path)
    assert_true(String(directory).find("not the kind of file").or_else(-1) >= 0)
    rmdir(manifest_path)
    var blobs = world.scratch.join("blobs")
    remove_tree(blobs)
    write_file(blobs, _bytes("a file"))
    var file = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(file, LayoutFault.NOT_REGULAR), String(file))
    assert_equal(file.path, "blobs")


def test_a_manifest_the_index_does_not_list_is_refused() raises:
    var world = _World()
    var artifact = world.artifact.copy()
    var layout = Layout.open(world.scratch.path)
    var other = List[Digest]()
    other.append(Digest.of(_bytes("another manifest")))
    write_index(world.scratch.path, other)
    var unlisted = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(unlisted, LayoutFault.NOT_LISTED), String(unlisted))
    assert_equal(unlisted.path, artifact.digest.as_str())
    assert_true(String(unlisted).find("not listed in index.json").or_else(-1) >= 0)
    write_index(world.scratch.path, List[Digest]())
    var empty = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(empty, LayoutFault.NOT_LISTED), String(empty))
    write_file(world.scratch.join("index.json"), _bytes("[]"))
    var malformed = _manifest_refusal(layout, artifact.digest)
    assert_true(_is_fault(malformed, LayoutFault.MALFORMED), String(malformed))
    assert_equal(malformed.path, "index.json")
    var listed = List[Digest]()
    listed.append(artifact.digest.copy())
    write_index(world.scratch.path, listed)
    var short = Kind.bundle()
    short.limits.manifest = 10
    var too_long = OciError(OciErrorKind.NONE, String(""))
    try:
        _ = layout.fetch_manifest(artifact.digest, short)
    except e:
        too_long = e^
    assert_equal(too_long.kind, OciErrorKind.TOO_LARGE, String(too_long))
    assert_equal(too_long.limit, UInt64(10))
    assert_equal(String(too_long), "index.json is larger than 10 bytes")


def test_a_symlinked_index_or_marker_is_refused() raises:
    var world = _World()
    var elsewhere = Scratch("linked-files")
    var layout = Layout.open(world.scratch.path)
    var names = List[String]()
    names.append("oci-layout")
    names.append("index.json")
    for name in names:
        var target = elsewhere.join(name)
        _rename(world.scratch.join(name), target)
        symlinkat(target, at_cwd(), world.scratch.join(name))
    var index = _manifest_refusal(layout, world.artifact.digest)
    assert_true(_is_fault(index, LayoutFault.SYMLINK), String(index))
    assert_equal(index.path, "index.json")
    var marker = _open_refusal(world.scratch.path)
    assert_true(_is_fault(marker, LayoutFault.SYMLINK), String(marker))
    assert_equal(marker.path, "oci-layout")


def test_a_hard_linked_blob_with_the_right_bytes_is_read() raises:
    var world = _World()
    var artifact = world.artifact.copy()
    var elsewhere = Scratch("hard-link")
    var layout = Layout.open(world.scratch.path)
    var manifest = layout.fetch_manifest(artifact.digest, Kind.bundle())
    var path = blob_path(world.scratch.path, manifest.layers()[0].digest())
    var original = elsewhere.join("original")
    _rename(path, original)
    assert_true(link_create_only(original, path) == LinkAnswer.LINKED)
    var sink = _Keep()
    layout.fetch_blob(manifest.layers()[0], sink)
    assert_true(sink.bytes == artifact.layers[0])
    assert_true(sink.finished)


def test_a_missing_root_or_blobs_directory_is_unreadable() raises:
    var world = _World()
    var layout = Layout.open(world.scratch.path)
    remove_tree(world.scratch.join("blobs"))
    var blobs = _manifest_refusal(layout, world.artifact.digest)
    assert_true(_is_fault(blobs, LayoutFault.UNREADABLE), String(blobs))
    assert_equal(blobs.path, "blobs")
    assert_true(blobs.not_found)
    var root = _open_refusal(world.scratch.join("no such layout"))
    assert_true(_is_fault(root, LayoutFault.UNREADABLE), String(root))
    assert_equal(root.path, ".")


def main() raises:
    test_a_layout_of_an_unknown_version_is_refused()
    test_a_missing_blob_is_refused()
    test_a_blob_that_is_a_symlink_is_refused()
    test_a_blob_directory_that_leaves_the_layout_is_refused()
    test_a_blob_path_of_the_wrong_kind_of_file_is_refused()
    test_a_manifest_the_index_does_not_list_is_refused()
    test_a_symlinked_index_or_marker_is_refused()
    test_a_hard_linked_blob_with_the_right_bytes_is_read()
    test_a_missing_root_or_blobs_directory_is_unreadable()
    print("test_layout_hostile: PASS")
