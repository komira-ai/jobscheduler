# =============================================================================
# fakes.mojo: stand-ins for the store's seams, for tests: a layer source that
# serves blobs from memory, a sealer that seals nothing and counts, an
# extractor for uncompressed tar layers, a free-space reading over a directory,
# a crash hook that stops at one step, a rig that owns a scratch directory, and
# layers made with komira's `tar.pack_reproducible`.
#
# The port of crates/js-treestore/tests/treestore/common/mod.rs, less what
# only a second thread or a panic could use (gates, held fetches, panicking
# source and sealer, `Arc` counters shared between clones).
#
# Differences from the Rust fakes:
#   - The fakes are values the store owns; a test reads what they counted
#     through the store's public fields (`store.sealer.seals`), and a test that
#     reopens a directory takes `copy()` of them first, which keeps the counters
#     and the blobs (Rust cloned a shared `Arc`).
#   - The extractor, `TarUnpacker`, reads an uncompressed tar blob
#     (`LayerEncoding.Tar`) with komira's tar reader and writes its
#     directories, files and symlinks into the stage; it refuses what it cannot
#     write (a path or target `js_bundle` refuses, a hard link, a device, more
#     entries or bytes than the limits allow, a blob that does not hash to the
#     diff id). The compressed encoding is the extractor of step J33.
#   - `FakeSealer` records that it synced by making a file in its `log` directory
#     (a hook has no other way to see its counters, which the store owns).
# =============================================================================

from clock import ManualClock
from crypto import hex_lower, sha256
from js_bundle import DiffId, LayerEncoding, Limits, check_path, check_target
from libc.at_calls import OpenFlags, at_cwd, fchmodat, mkdirat, openat, symlinkat
from libc.dir_walk import list_dir
from libc.fd_write_all import write_all_fd
from libc.path_calls import FileKind, lstat
from std.os.path import exists, isdir
from std.tempfile import mkdtemp
from tar import TarKind, TarReader, TreeEntry, pack_reproducible

from ._disk import make_dirs, names, remove_tree
from .error import Step, StoreError
from .seams import CrashHook, NoCrash, SpaceReader
from .sealer import Owner, SealError, Sealed, Sealer
from .source import BlobRef, BlobSink, Digest, FetchError, LayerSource, SinkError
from .store import TreeStore
from .unpacker import UnpackError, Unpacker
from .values import Config, RunId, TreeWanted


struct _Blob(Copyable, Movable):
    var digest: String
    var bytes: List[UInt8]

    def __init__(out self, var digest: String, var bytes: List[UInt8]):
        self.digest = digest^
        self.bytes = bytes^


struct FakeSource(LayerSource, Copyable, Movable):
    """A layer source that serves blobs from memory, in chunks of 7 bytes, and
    counts its fetches."""

    var blobs: List[_Blob]
    """The blobs served, by digest."""
    var fetches: Int
    """Calls of `fetch`."""
    var fail_fetches: Int
    """The next this many fetches fail with `source down`."""

    def __init__(out self):
        self.blobs = List[_Blob]()
        self.fetches = 0
        self.fail_fetches = 0

    def add(mut self, digest: Digest, bytes: List[UInt8]):
        """Serves `bytes` for `digest`, whether or not they hash to it."""
        for i in range(len(self.blobs)):
            if self.blobs[i].digest == digest.as_str():
                self.blobs[i].bytes = bytes.copy()
                return
        self.blobs.append(_Blob(digest.as_str(), bytes.copy()))

    def fetch[K: BlobSink](mut self, blob: BlobRef, mut sink: K) raises FetchError:
        self.fetches += 1
        if self.fail_fetches > 0:
            self.fail_fetches -= 1
            raise FetchError("source down")
        var at = -1
        for i in range(len(self.blobs)):
            if self.blobs[i].digest == blob.digest.as_str():
                at = i
        if at < 0:
            raise FetchError("no such blob")
        var total = len(self.blobs[at].bytes)
        var start = 0
        while start < total:
            var end = min(start + 7, total)
            var chunk = List[UInt8]()
            for i in range(start, end):
                chunk.append(self.blobs[at].bytes[i])
            try:
                sink.write(chunk)
            except e:
                raise FetchError(e.message)
            start = end


comptime SEAL_OK = 0
"""`FakeSealer.mode`: sealing works."""
comptime SEAL_FAILS = 1
"""`FakeSealer.mode`: sealing is refused."""
comptime SEAL_VANISHES = 2
"""`FakeSealer.mode`: sealing removes the stage and answers 1 byte."""


def _last_name(path: String) -> String:
    """The last component of `path`."""
    var cut = path.rfind("/").or_else(-1)
    return String(path[byte = cut + 1 :])


def _parent_name(path: String) -> String:
    """The name of the directory `path` is in."""
    var cut = path.rfind("/").or_else(-1)
    return _last_name(String(path[byte=0:cut]))


def _parent_of_parent(path: String) -> String:
    """The directory above the directory `path` is in."""
    var up = String(path[byte=0 : path.rfind("/").or_else(-1)])
    return String(up[byte=0 : up.rfind("/").or_else(-1)])


def size_of(path: String) raises -> UInt64:
    """The bytes of the files under `path` (a directory counts for nothing)."""
    var stat = lstat(path)
    if not stat:
        return 0
    if stat.value().kind != FileKind.DIRECTORY:
        return UInt64(stat.value().size)
    var total = UInt64(0)
    var entries = list_dir(path)
    for i in range(len(entries)):
        total += size_of(path + "/" + entries[i].path)
    return total


def _size_or_zero(path: String) -> UInt64:
    """`size_of`, with a path that cannot be read counting nothing."""
    try:
        return size_of(path)
    except:
        return 0


struct FakeSealer(Sealer, Copyable, Movable):
    """A sealer that seals nothing: it reports the bytes under the stage, counts
    what it is asked, and fails as a test tells it to."""

    var seals: Int
    """Calls of `seal`."""
    var unsealed: List[String]
    """The paths `unseal_for_delete` was called on and did not refuse."""
    var mode: Int
    """`SEAL_OK`, `SEAL_FAILS` or `SEAL_VANISHES`."""
    var syncs: Int
    """Calls of `seal` that returned with the tree's data and directories
    synced."""
    var log: String
    """A directory (or empty): each synced seal makes a file `synced-<n>` in
    it."""
    var unsealing: Int
    """Calls of `unseal_for_delete` that have started."""
    var unseal_repairs_trash: Bool
    """Calling `unseal_for_delete` on a tree in place makes the `trash`
    directory exist again, as clearing immutability makes a refused move
    possible."""
    var unseal_repairs_trees: Bool
    """Calling `unseal_for_delete` on a stage makes the `trees` directory exist
    again."""
    var fail_unseals_of_stage: Int
    """Calls of `unseal_for_delete` on a stage that fail."""
    var fail_unseals_in_place: Int
    """Calls of `unseal_for_delete` on a tree in place that fail."""
    var fail_seals_in_place: Bool
    """Calls of `seal` on a tree in place fail."""

    def __init__(out self):
        self.seals = 0
        self.unsealed = List[String]()
        self.mode = SEAL_OK
        self.syncs = 0
        self.log = String()
        self.unsealing = 0
        self.unseal_repairs_trash = False
        self.unseal_repairs_trees = False
        self.fail_unseals_of_stage = 0
        self.fail_unseals_in_place = 0
        self.fail_seals_in_place = False

    def seal(mut self, stage: String) raises SealError -> Sealed:
        self.seals += 1
        var in_place = _parent_name(stage) == "trees"
        if self.mode == SEAL_FAILS or (in_place and self.fail_seals_in_place):
            raise SealError("refused")
        if self.mode == SEAL_VANISHES:
            remove_tree(stage)
            return Sealed(1)
        # The contract: data and directories are synced before seal returns.
        self.syncs += 1
        if self.log.byte_length() > 0:
            try:
                var fd = openat(
                    at_cwd(),
                    self.log + "/synced-" + String(self.syncs),
                    OpenFlags.WRITE_ONLY | OpenFlags.CREATE,
                )
                _ = fd^
            except e:
                raise SealError(String(e))
        return Sealed(_size_or_zero(stage))

    def unseal_for_delete(mut self, tree: String) raises SealError:
        self.unsealing += 1
        var parent = _parent_name(tree)
        var in_place = parent == "trees"
        var root = _parent_of_parent(tree)
        if in_place and self.unseal_repairs_trash:
            try:
                make_dirs(root + "/trash")
            except e:
                raise SealError(String(e))
        var staged = parent == "stage"
        if staged and self.unseal_repairs_trees:
            try:
                make_dirs(root + "/trees")
            except e:
                raise SealError(String(e))
        if staged and self.fail_unseals_of_stage > 0:
            self.fail_unseals_of_stage -= 1
            raise SealError("cannot clear flags")
        if in_place and self.fail_unseals_in_place > 0:
            self.fail_unseals_in_place -= 1
            raise SealError("cannot clear flags")
        self.unsealed.append(tree)

    def clone_writable(mut self, src: String, dst: String, owner: Owner) raises SealError:
        raise SealError("the store does not clone")


struct TarUnpacker(Unpacker, Copyable, Movable):
    """An extractor for uncompressed tar layers (`LayerEncoding.Tar`), for
    tests."""

    var unpacks: Int
    """Calls of `unpack_layer`."""

    def __init__(out self):
        self.unpacks = 0

    def unpack_layer(
        mut self,
        blob: String,
        encoding: LayerEncoding,
        stage: String,
        diff_id: DiffId,
        limits: Limits,
    ) raises UnpackError:
        self.unpacks += 1
        if encoding != LayerEncoding.Tar:
            raise UnpackError("this extractor reads uncompressed tar layers only")
        var bytes = List[UInt8]()
        try:
            with open(blob, "r") as file:
                bytes = file.read_bytes()
        except e:
            raise UnpackError("cannot read the blob: " + String(e))
        var sum = sha256(Span(bytes))
        if hex_lower(Span(sum)) != diff_id.hex():
            raise UnpackError(
                "the layer hashes to sha256:" + hex_lower(Span(sum)) + ", not " + diff_id.as_str()
            )
        try:
            self._extract(bytes^, stage, limits)
        except e:
            raise UnpackError(String(e))

    def _extract(self, var bytes: List[UInt8], stage: String, limits: Limits) raises:
        var reader = TarReader(bytes^)
        var entries = UInt64(0)
        var file_bytes = UInt64(0)
        while True:
            var next = reader.next()
            if not next:
                break
            var entry = next.value().copy()
            entries += 1
            if entries > limits.entries:
                raise Error("more than " + String(limits.entries) + " entries")
            var target = stage + "/" + check_path(Span(entry.path))
            if entry.kind == TarKind.DIRECTORY:
                _ = mkdirat(at_cwd(), target, 0o755)
            elif entry.kind == TarKind.REGULAR:
                file_bytes += UInt64(entry.size)
                if file_bytes > limits.bytes:
                    raise Error("more than " + String(limits.bytes) + " bytes of files")
                var fd = openat(
                    at_cwd(),
                    target,
                    OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE,
                    0o600,
                )
                _ = write_all_fd(fd.raw(), reader.data(entry), "extract " + target)
                _ = fd^
                fchmodat(at_cwd(), target, 0o755 if (entry.mode & 0o100) != 0 else 0o644)
            elif entry.kind == TarKind.SYMLINK:
                symlinkat(check_target(Span(entry.link)), at_cwd(), target)
            else:
                raise Error("an entry of kind " + String(entry.kind) + " is not extracted")


struct FakeSpace(SpaceReader):
    """A volume of fixed size whose free bytes are what the tree directories
    under `root/trees` leave, or a fixed number."""

    var root: String
    """The store's directory."""
    var volume: UInt64
    """The volume's bytes."""
    var fixed: Optional[UInt64]
    """When set, the free bytes are this."""

    def __init__(out self, root: String = "", volume: UInt64 = UInt64.MAX, fixed: Optional[UInt64] = None):
        self.root = root
        self.volume = volume
        self.fixed = fixed

    def free_bytes(mut self) -> UInt64:
        if self.fixed:
            return self.fixed.value()
        var used = UInt64(0)
        try:
            for name in names(self.root + "/trees"):
                var path = self.root + "/trees/" + name
                if isdir(path):
                    used += _size_or_zero(path)
        except:
            pass  # An unreadable directory counts as no use.
        if used > self.volume:
            return 0
        return self.volume - used


struct StopAt(CrashHook):
    """A crash hook that stops after one step."""

    var step: Step
    """The step to stop after."""

    def __init__(out self, step: Step):
        self.step = step

    def stop(mut self, step: Step) -> Bool:
        return step == self.step


struct LayerFile(Copyable, Movable):
    """A file of a test layer, or a symlink when `link` is set."""

    var path: String
    var data: List[UInt8]
    var link: String
    var executable: Bool

    def __init__(
        out self,
        path: String,
        text: String = "",
        link: String = "",
        executable: Bool = False,
    ):
        self.path = path
        self.data = List[UInt8]()
        self.data.extend(Span(text.as_bytes()))
        self.link = link
        self.executable = executable

    def __init__(out self, path: String, var data: List[UInt8]):
        self.path = path
        self.data = data^
        self.link = String()
        self.executable = False


struct Layer(Copyable, Movable):
    """A layer: its diff id, the blob that stores it and how."""

    var diff_id: DiffId
    var digest: Digest
    var bytes: List[UInt8]
    var encoding: LayerEncoding

    def __init__(
        out self,
        var diff_id: DiffId,
        var digest: Digest,
        var bytes: List[UInt8],
        encoding: LayerEncoding,
    ):
        self.diff_id = diff_id^
        self.digest = digest^
        self.bytes = bytes^
        self.encoding = encoding


def make_layer(files: List[LayerFile]) raises -> Layer:
    """An uncompressed tar layer of `files`, with the directories above them."""
    var entries = List[TreeEntry]()
    var dirs = List[String]()
    for i in range(len(files)):
        var path = files[i].path
        var bytes = path.as_bytes()
        for at in range(len(bytes)):
            if bytes[at] == UInt8(ord("/")):
                var dir = String(path[byte=0:at])
                var seen = False
                for d in dirs:
                    if d == dir:
                        seen = True
                if not seen:
                    dirs.append(dir)
                    entries.append(TreeEntry.directory(dir))
        if files[i].link.byte_length() > 0:
            entries.append(TreeEntry.symlink(path, files[i].link))
        else:
            entries.append(TreeEntry.file(path, files[i].data.copy(), files[i].executable))
    var tar = pack_reproducible(entries^)
    var sum = sha256(Span(tar))
    var digest = "sha256:" + hex_lower(Span(sum))
    return Layer(DiffId.parse(digest), Digest.parse(digest), tar^, LayerEncoding.Tar)


def sized_layer(name: String, n: Int, fill: UInt8) raises -> Layer:
    """A layer whose single file is `n` bytes of `fill`, so its tree takes `n`
    bytes."""
    var data = List[UInt8](length=n, fill=fill)
    var files = List[LayerFile]()
    files.append(LayerFile(name, data^))
    return make_layer(files)


def wanted(layer: Layer) -> TreeWanted:
    """The tree wanted for `layer`, under the limits the tests use."""
    return TreeWanted(
        layer.diff_id.copy(),
        BlobRef(layer.digest.copy(), UInt64(len(layer.bytes))),
        layer.encoding,
        Limits(1000, 1 << 24, 1 << 28),
    )


def run_id(text: String) raises -> RunId:
    """The run id `text`, which the test knows is valid."""
    return RunId.new(text)


struct Rig(Movable):
    """A scratch directory, a manual clock and what a store test needs of them."""

    var dir: String
    """The scratch directory."""
    var clock: ManualClock
    """The clock a store reads; the test moves it."""

    def __init__(out self) raises:
        self.dir = mkdtemp()
        self.clock = ManualClock(1_000_000 * 1_000_000)

    def root(self) -> String:
        """The store's directory."""
        return self.dir + "/ts"

    def advance(self, ms: UInt64):
        """Moves the clock forward `ms` milliseconds."""
        self.clock.advance_ns(ms * 1_000_000)

    def cfg(self) -> Config:
        """The default config."""
        return Config()

    def names(self, sub: String) raises -> List[String]:
        """The names under the store's `sub` directory, in byte order."""
        return names(self.root() + "/" + sub)

    def present(self, id: DiffId) -> Bool:
        """A tree and its record are in place."""
        var tree = self.root() + "/trees/" + id.hex()
        var record = tree + ".sealed"
        return isdir(tree) and exists(record) and not isdir(record)

    def finish(self):
        """Removes the scratch directory."""
        remove_tree(self.dir)


def open_with[H: CrashHook](
    rig: Rig,
    var source: FakeSource,
    var sealer: FakeSealer,
    var hook: H,
    var cfg: Config,
    live: List[RunId],
    space: FakeSpace,
) raises StoreError -> TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, H]:
    """Opens a store on the rig's directory with the fakes."""
    return TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, H].open(
        rig.root(),
        source^,
        sealer^,
        TarUnpacker(),
        rig.clock.copy(),
        FakeSpace(space.root, space.volume, space.fixed),
        hook^,
        cfg^,
        live,
    )


def open_live(
    rig: Rig,
    var source: FakeSource,
    var sealer: FakeSealer,
    var cfg: Config,
    live: List[RunId],
) raises StoreError -> TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, NoCrash]:
    """Opens a store on the rig's directory with the fakes, the runs in `live`,
    no crash hook and room without limit."""
    return open_with(rig, source^, sealer^, NoCrash(), cfg^, live, FakeSpace())


def open_plain(
    rig: Rig,
    var source: FakeSource,
    var sealer: FakeSealer,
    var cfg: Config,
) raises StoreError -> TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, NoCrash]:
    """Opens a store on the rig's directory with the fakes, no live runs, no
    crash hook and room without limit."""
    return open_live(rig, source^, sealer^, cfg^, List[RunId]())


comptime PlainStore = TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, NoCrash]
"""A store over the fakes with no crash hook."""


def have(mut source: FakeSource, layer: Layer):
    """Serves the layer's blob from `source`."""
    source.add(layer.digest, layer.bytes)


def need(failure: Optional[StoreError], what: String) raises -> StoreError:
    """The failure in `failure`; the test fails, naming `what`, when the call
    that should have failed succeeded."""
    if not failure:
        raise Error(what + ": expected a failure, the call succeeded")
    return failure.value().copy()


def ensure_failure(mut store: PlainStore, want: TreeWanted) -> Optional[StoreError]:
    """What `ensure` of `want` fails with, or `None` when it succeeds."""
    try:
        _ = store.ensure(want)
        return None
    except e:
        return Optional[StoreError](e.copy())


def pin_failure(mut store: PlainStore, id: DiffId, run: RunId) -> Optional[StoreError]:
    """What `pin` fails with, or `None` when it succeeds (the pin is kept)."""
    try:
        _ = store.pin(id, run)
        return None
    except e:
        return Optional[StoreError](e.copy())


def open_failure(
    rig: Rig, var source: FakeSource, var sealer: FakeSealer, var cfg: Config, live: List[RunId]
) -> Optional[StoreError]:
    """What opening the rig's directory fails with, or `None` when it opens (the
    store is dropped at once)."""
    try:
        var store = open_with(rig, source^, sealer^, NoCrash(), cfg^, live, FakeSpace())
        _ = store^
        return None
    except e:
        return Optional[StoreError](e.copy())


def ensure_failure_with[H: CrashHook](
    mut store: TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, H],
    want: TreeWanted,
) -> Optional[StoreError]:
    """What `ensure` of `want` fails with on a store with any crash hook, or
    `None` when it succeeds."""
    try:
        _ = store.ensure(want)
        return None
    except e:
        return Optional[StoreError](e.copy())
