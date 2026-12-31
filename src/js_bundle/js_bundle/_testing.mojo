# =============================================================================
# _testing.mojo: what the tests of this package build trees, archives and runs
# with. Private to the package: it is not exported by `__init__.mojo` and no
# production code imports it (the way `js_treestore/fakes.mojo` serves the
# tests of that package).
#
# The port of crates/js-bundle/tests/layer/mod.rs and
# crates/js-bundle/tests/common/mod.rs:
#   - `Scratch`: a directory of its own with an empty `root` and an empty
#     `outside` beside it, removed when it is dropped;
#   - `Entry`, `Tar`, `pax_record`: a raw tar writer that can write what no
#     sane writer writes (any type flag, a size that does not match the data,
#     any mode, a name cut at 100 bytes);
#   - `Seen`, `snapshot`, `mode_of`: a tree read back for comparison;
#   - `write`, `link`, `make_dirs`, `fixture`, `deep_dir`: trees to pack;
#   - `extract`, `extract_with`, `Run`: an extraction and the scratch it ran in;
#   - `MatRun`: the inputs of `materialise` the tests change one at a time;
#   - `golden`, `minimal` and the fixture texts of the config tests.
#
# What differs from Rust: the builders change the tar in place (`tar.dir("a")`) because
# Mojo has no chained consuming methods worth the noise, the scratch directory
# is made by `std.tempfile.mkdtemp`, and the root descriptor of a scratch
# directory is opened once and kept for as long as the scratch lives.
# =============================================================================

from crypto import hex_lower, sha256
from libc.at_calls import OpenFlags, Resolve, at_cwd, fchmodat, mkdirat, openat, openat2, symlinkat, unlinkat
from libc.dir_walk import list_dir, walk_dir
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, lstat, readlink
from libc.sys_error import Errno
from std.ffi import external_call
from std.tempfile import mkdtemp

from .config import BundleConfig
from .error import ConfigError
from .materialise import Inputs, Materialised, MaterialiseError, EnvPair, NamedPath, materialise
from .names import DiffId, TreeName
from .stream import StreamError
from .tree import TreeRefusal
from .unpack import Limits, UnpackError, Unpacked, unpack_tar


# ---- bytes and text ----


def b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](Span(text.as_bytes()))


def rep(text: String, count: Int) -> String:
    """`text` `count` times."""
    var out = String("")
    for _ in range(count):
        out += text
    return out^


def text_of(bytes: Span[UInt8, _]) -> String:
    """The bytes as text (the caller says they are UTF-8)."""
    return String(unsafe_from_utf8=bytes)


# ---- scratch ----


def make_dirs(path: String) raises:
    """Makes `path` and the directories above it that are missing (mode 0755)."""
    var bytes = path.as_bytes()
    for at in range(1, len(bytes) + 1):
        if at == len(bytes) or bytes[at] == UInt8(ord("/")):
            var prefix = String(path[byte=0:at])
            try:
                _ = mkdirat(at_cwd(), prefix, 0o755)
            except e:
                raise Error(String(e))


struct Scratch(Movable):
    """A directory of its own with an empty `root` (to extract into or to pack)
    and an empty `outside` beside it (where an escape would land), made in the
    test's temporary directory. Mojo destroys a value right after its last use,
    which can be in the middle of an expression (`unpack_tar(..., scratch.root_raw(), ...)`
    or `snapshot(run.root())`), so a scratch removes nothing and closes nothing
    when it is dropped: the harness removes the temporary directory of a test
    when the test ends, and the descriptor of `root` stays open until then."""

    var dir: String
    var _root: Int32

    def __init__(out self) raises:
        self.dir = mkdtemp()
        try:
            _ = mkdirat(at_cwd(), self.dir + "/root", 0o755)
            _ = mkdirat(at_cwd(), self.dir + "/outside", 0o755)
            var opened = openat(at_cwd(), self.dir + "/root", OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
            self._root = opened.raw()
            # the descriptor is kept open for the life of the test process: the wrapper is told it
            # holds none, so dropping it closes nothing
            opened._fd[] = Int32(-1)
        except e:
            raise Error(String(e))

    def root(self) -> String:
        """The directory to extract into."""
        return self.dir + "/root"

    def outside(self) -> String:
        """The directory beside it, which must stay empty."""
        return self.dir + "/outside"

    def root_raw(self) -> Int32:
        """The open descriptor of `root`."""
        return self._root

    def assert_contained(self) raises:
        """Nothing was created beside `root`, and nothing in `outside`."""
        var beside = List[String]()
        var listed = list_dir(self.dir)
        for i in range(len(listed)):
            beside.append(listed[i].path)
        if len(beside) != 2 or beside[0] != "outside" or beside[1] != "root":
            raise Error("something was created beside root: " + String(len(beside)) + " names")
        if len(list_dir(self.outside())) != 0:
            raise Error("something was created in outside")


def limits() -> Limits:
    """Generous limits for tests that are not about limits."""
    return Limits(entries=1000, bytes=1 << 20, model_bytes=1 << 28)


def diff_id_of(tar: Span[UInt8, _]) raises -> DiffId:
    """The diff id of `tar`, computed here."""
    var sum = sha256(tar)
    return DiffId.parse("sha256:" + hex_lower(Span(sum)))


# ---- a raw tar writer ----


struct Entry(Copyable, Movable):
    """One entry to write, with every header field a hostile writer may
    choose. The size the header says may differ from the data."""

    var name: List[UInt8]
    var typeflag: UInt8
    var mode: Int
    var size: UInt64
    var link: List[UInt8]
    var data: List[UInt8]

    def __init__(out self, name: String, typeflag: String):
        self.name = b(name)
        self.typeflag = typeflag.as_bytes()[0]
        self.mode = 0o644
        self.size = 0
        self.link = List[UInt8]()
        self.data = List[UInt8]()

    @staticmethod
    def raw(name: List[UInt8], typeflag: String) -> Entry:
        """An entry whose name is any bytes."""
        var e = Entry("", typeflag)
        e.name = name.copy()
        return e^

    def set_link(mut self, link: List[UInt8]):
        """The link name of the header."""
        self.link = link.copy()

    def set_data(mut self, data: List[UInt8]):
        """The data, and the size the header says (its length)."""
        self.size = UInt64(len(data))
        self.data = data.copy()


def _octal(mut field: List[UInt8], start: Int, width: Int, value: UInt64):
    """Writes `value` as `width - 1` octal digits and a NUL at `start`."""
    var digits = width - 1
    var v = value
    for i in range(digits):
        field[start + digits - 1 - i] = UInt8(0x30) + UInt8(v & 7)
        v = v >> 3
    field[start + digits] = 0


def header(e: Entry) -> List[UInt8]:
    """A ustar header; names longer than 100 bytes are cut (use a long-name
    record for them)."""
    var h = List[UInt8](length=512, fill=0)
    var n = min(len(e.name), 100)
    for i in range(n):
        h[i] = e.name[i]
    _octal(h, 100, 8, UInt64(e.mode))
    _octal(h, 108, 8, 0)
    _octal(h, 116, 8, 0)
    _octal(h, 124, 12, e.size)
    _octal(h, 136, 12, 0)
    for i in range(148, 156):
        h[i] = UInt8(0x20)
    h[156] = e.typeflag
    var l = min(len(e.link), 100)
    for i in range(l):
        h[157 + i] = e.link[i]
    var magic = "ustar".as_bytes()
    for i in range(5):
        h[257 + i] = magic[i]
    h[263] = UInt8(ord("0"))
    h[264] = UInt8(ord("0"))
    var sum = 0
    for i in range(512):
        sum += Int(h[i])
    _octal(h, 148, 7, UInt64(sum))  # six digits and a NUL, then the space stays
    h[155] = UInt8(0x20)
    return h^


struct Tar(Movable):
    """A tar stream under construction."""

    var bytes: List[UInt8]

    def __init__(out self):
        self.bytes = List[UInt8]()

    def entry(mut self, e: Entry):
        """Appends the header, the data and its padding to a block."""
        self.bytes.extend(Span(header(e)))
        self.bytes.extend(Span(e.data))
        var pad = (512 - len(e.data) % 512) % 512
        for _ in range(pad):
            self.bytes.append(0)

    def dir(mut self, name: String):
        """A directory entry, mode 0755."""
        var e = Entry(name, "5")
        e.mode = 0o755
        self.entry(e)

    def file_bytes(mut self, name: String, data: List[UInt8]):
        """A regular file entry, mode 0644."""
        var e = Entry(name, "0")
        e.set_data(data)
        self.entry(e)

    def file(mut self, name: String, text: String):
        """A regular file entry holding `text`, mode 0644."""
        self.file_bytes(name, b(text))

    def exec(mut self, name: String, text: String):
        """A regular file entry holding `text`, mode 0755."""
        var e = Entry(name, "0")
        e.mode = 0o755
        e.set_data(b(text))
        self.entry(e)

    def symlink(mut self, name: String, target: String):
        """A symlink entry."""
        var e = Entry(name, "2")
        e.set_link(b(target))
        self.entry(e)

    def record(mut self, typeflag: String, data: List[UInt8]):
        """A record that describes the next entry: GNU long name (`L`), GNU long
        link (`K`) or PAX (`x`) with `data` as its body."""
        var e = Entry("././@LongLink", typeflag)
        e.set_data(data)
        self.entry(e)

    def long_name(mut self, name: List[UInt8]):
        """A GNU long-name record holding `name` and a NUL."""
        var data = name.copy()
        data.append(0)
        self.record("L", data)

    def long_link(mut self, target: List[UInt8]):
        """A GNU long-link record holding `target` and a NUL."""
        var data = target.copy()
        data.append(0)
        self.record("K", data)

    def pax(mut self, pairs: List[String]):
        """A PAX record for the next entry; `pairs` is key, value, key, value."""
        var data = List[UInt8]()
        var i = 0
        while i + 1 < len(pairs):
            data.extend(Span(pax_record(pairs[i], b(pairs[i + 1]))))
            i += 2
        self.record("x", data)

    def long_file(mut self, name: String, text: String):
        """A file whose name is longer than a header holds: a long-name record,
        then the entry with the first 100 bytes."""
        self.long_name(b(name))
        self.file(name, text)

    def body(self) -> List[UInt8]:
        """The stream so far, without end blocks."""
        return self.bytes.copy()

    def end(self) -> List[UInt8]:
        """The stream with its two end blocks."""
        var out = self.bytes.copy()
        for _ in range(1024):
            out.append(0)
        return out^


def pax_record(key: String, value: List[UInt8]) -> List[UInt8]:
    """`"<len> <key>=<value>\\n"`, where `len` counts the whole record."""
    var rest = key.byte_length() + len(value) + 3
    var digits = 1
    while rest + digits != String(rest + digits).byte_length() + rest:
        digits += 1
    var out = b(String(rest + digits) + " " + key + "=")
    out.extend(Span(value))
    out.append(UInt8(0x0A))
    return out^


# ---- reading a tree back ----

comptime SEEN_DIR: Int = 0
comptime SEEN_FILE: Int = 1
comptime SEEN_LINK: Int = 2


struct Seen(Copyable, Equatable, Movable, Writable):
    """One thing in a tree, for comparing trees."""

    var path: String
    var kind: Int
    var exec: Bool
    var bytes: List[UInt8]
    var link: String

    def __init__(out self, path: String, kind: Int, exec: Bool, var bytes: List[UInt8], link: String):
        self.path = path
        self.kind = kind
        self.exec = exec
        self.bytes = bytes^
        self.link = link

    def __eq__(self, other: Self) -> Bool:
        return (
            self.path == other.path
            and self.kind == other.kind
            and self.exec == other.exec
            and self.bytes == other.bytes
            and self.link == other.link
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.path, " kind=", self.kind, " exec=", self.exec, " bytes=", len(self.bytes), " link=", self.link)


def snapshot(root: String) raises -> List[Seen]:
    """Every path below `root` and what it is, in path order (bytewise)."""
    var out = List[Seen]()
    var walked = walk_dir(root)
    for i in range(len(walked)):
        var path = walked[i].path
        var full = root + "/" + path
        var stat = walked[i].stat
        if stat.kind == FileKind.DIRECTORY:
            out.append(Seen(path, SEEN_DIR, False, List[UInt8](), ""))
        elif stat.kind == FileKind.SYMLINK:
            out.append(Seen(path, SEEN_LINK, False, List[UInt8](), readlink(full)))
        else:
            var data = List[UInt8]()
            with open(full, "r") as f:
                data = f.read_bytes()
            out.append(Seen(path, SEEN_FILE, (stat.mode & 0o111) != 0, data^, ""))
    # insertion sort by path: the trees of these tests are small
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j].path < out[j - 1].path:
            var tmp = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = tmp^
            j -= 1
    return out^


def seen_at(snap: List[Seen], path: String) raises -> Seen:
    """The entry of `snap` at `path`; raises when there is none."""
    for i in range(len(snap)):
        if snap[i].path == path:
            return snap[i].copy()
    raise Error("no entry at " + path)


def mode_of(path: String) raises -> Int:
    """The permission bits of `path`, set-id bits included."""
    var stat = lstat(path)
    if not stat:
        raise Error("no such path: " + path)
    return stat.value().mode


# ---- writing a tree ----


def _open_for_write(path: String) raises -> OwnedFd:
    """Opens `path` for writing, creating or truncating it, without following a link."""
    try:
        return openat(
            at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE | OpenFlags.NO_FOLLOW
        )
    except e:
        raise Error(String(e))


def write(root: String, rel: String, data: List[UInt8], mode: Int) raises:
    """Writes `data` to `root/rel` (making parent directories) with `mode`
    exactly, whatever the umask."""
    var path = root + "/" + rel
    var slash = -1
    var bytes = path.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            slash = i
    if slash > 0:
        make_dirs(String(path[byte=0:slash]))
    var fd = _open_for_write(path)
    _ = write_all_fd(fd.raw(), Span(data), "write " + path)
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise Error(String(e))
    # the descriptor must outlive the calls above: a value is destroyed after its last use
    _ = fd.is_valid()


def write_text(root: String, rel: String, text: String, mode: Int) raises:
    """`write` of the bytes of `text`."""
    write(root, rel, b(text), mode)


def link(root: String, rel: String, target: String) raises:
    """A symlink `root/rel` to `target`."""
    var path = root + "/" + rel
    var slash = -1
    var bytes = path.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            slash = i
    if slash > 0:
        make_dirs(String(path[byte=0:slash]))
    try:
        symlinkat(target, at_cwd(), path)
    except e:
        raise Error(String(e))


def remove_file(path: String) raises:
    """Removes the file or symlink `path`."""
    try:
        unlinkat(at_cwd(), path, False)
    except e:
        raise Error(String(e))


def set_mode(path: String, mode: Int) raises:
    """Sets the permission bits of `path` exactly."""
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise Error(String(e))


def make_fifo(path: String) raises:
    """Makes a fifo at `path`, mode 0600."""
    var p = path
    # FFI-BOUNDARY: `mkfifo(3)` reads the NUL-terminated path during the call and keeps no pointer; the fifo file
    # it makes belongs to the scratch directory, which removes it.
    # SAFETY: `p` owns its NUL-terminated buffer and outlives the synchronous call.
    var rc = external_call["mkfifo", Int32](p.as_c_string_slice().unsafe_ptr(), UInt32(0o600))
    if rc != 0:
        raise Error("mkfifo failed for " + path)


def deep_dir() -> String:
    """The path of 136 bytes the fixture tree holds (longer than a header
    field)."""
    return "deep/" + rep("a", 40) + "/" + rep("b", 40) + "/" + rep("c", 40)


def fixture(root: String, reverse: Bool) raises:
    """A tree with every kind of entry: executable and plain files, an empty
    file, an empty directory, symlinks (to a file, to a directory, with a
    target and a path over 100 bytes) and nesting. `reverse` creates it in the
    opposite order. The tree of `crates/js-bundle/tests/fixtures/layer.tar`."""
    var deep = deep_dir()
    var long_target = "../" + deep + "/file.txt"
    var steps = List[Int]()
    for i in range(8):
        steps.append(i)
    if reverse:
        steps.reverse()
    for k in range(len(steps)):
        var s = steps[k]
        if s == 0:
            write_text(root, "bin/tool", "#!/bin/sh\necho tool\n", 0o755)
        elif s == 1:
            link(root, "bin/alias", "tool")
        elif s == 2:
            write_text(root, "lib/data.txt", "hello\n", 0o644)
        elif s == 3:
            write(root, "lib/empty.bin", List[UInt8](), 0o600)
        elif s == 4:
            link(root, "lib/current", "../bin")
        elif s == 5:
            make_dirs(root + "/share/empty")
        elif s == 6:
            write_text(root, deep + "/file.txt", "deep\n", 0o644)
        else:
            link(root, "lib/long-link", long_target)


# ---- judging a symlink by the kernel ----

comptime JUDGE_INSIDE: Int = 0
comptime JUDGE_DANGLING: Int = 1
comptime JUDGE_ESCAPES: Int = 2
comptime JUDGE_UNSUPPORTED: Int = 3


def judge_link(root_fd: Int32, rel: String) -> Int:
    """What the kernel makes of the symlink `rel` below the directory `root_fd`:
    `openat2` with `BENEATH` follows it and says `JUDGE_INSIDE` when it
    resolves without leaving the directory, `JUDGE_ESCAPES` when it would
    leave it, `JUDGE_DANGLING` when it leads nowhere, and `JUDGE_UNSUPPORTED`
    where the kernel has no `openat2` (before Linux 5.6, and on macOS)."""
    try:
        _ = openat2(root_fd, rel, OpenFlags.PATH, Resolve.BENEATH)
        return JUDGE_INSIDE
    except e:
        if e.errno == Errno.EXDEV:
            return JUDGE_ESCAPES
        if e.errno == Errno.ENOSYS:
            return JUDGE_UNSUPPORTED
        return JUDGE_DANGLING


# ---- a seeded generator ----


struct Rng(Movable):
    """xorshift64: a seeded stream, so a failure replays. Never seeded from the
    clock."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def step(mut self) -> UInt64:
        """The next number."""
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state

    def below(mut self, bound: Int) -> Int:
        """A number in `0..bound`."""
        return Int(self.step() % UInt64(bound))


# ---- extraction ----


struct Run(Movable):
    """An extraction and the scratch directory it ran in."""

    var scratch: Scratch
    var done: Optional[Unpacked]
    var failed: Optional[UnpackError]

    def __init__(out self, var scratch: Scratch, var done: Optional[Unpacked], var failed: Optional[UnpackError]):
        self.scratch = scratch^
        self.done = done^
        self.failed = failed^

    def ok(self) raises -> Unpacked:
        """What the extraction did; raises when it was refused."""
        if self.done:
            return self.done.value().copy()
        raise Error("expected success, got " + String(self.failed.value()))

    def err(self) raises -> UnpackError:
        """Why the extraction was refused; raises when it succeeded."""
        if self.failed:
            return self.failed.value().copy()
        raise Error("expected a refusal, got success")

    def is_ok(self) -> Bool:
        """Whether the extraction succeeded."""
        return Bool(self.done)

    def tree_refusal(self) raises -> TreeRefusal:
        """The tree refusal the extraction was refused with; raises `Error` for
        another outcome."""
        var e = self.err()
        if e.kind != UnpackError.TREE:
            raise Error("not a tree refusal: " + String(e))
        return e.refusal.value().copy()

    def stream_error(self) raises -> StreamError:
        """The stream error the extraction was refused with; raises `Error` for
        another outcome."""
        var e = self.err()
        if e.kind != UnpackError.STREAM:
            raise Error("not a stream error: " + String(e))
        return e.stream_error.value().copy()

    def root(self) -> String:
        """The directory extracted into."""
        return self.scratch.root()


def extract(tar: List[UInt8]) raises -> Run:
    """Extracts `tar` into a fresh scratch directory under `limits()`."""
    return extract_with(tar, limits())


def extract_with(tar: List[UInt8], limits: Limits) raises -> Run:
    """Extracts `tar` into a fresh scratch directory under `limits`."""
    var scratch = Scratch()
    var done = Optional[Unpacked](None)
    var failed = Optional[UnpackError](None)
    try:
        done = unpack_tar(Span(tar), scratch.root_raw(), limits)
    except e:
        failed = e.copy()
    return Run(scratch^, done^, failed^)


# ---- the config fixtures and the materialise runs ----


def two_tree_text() raises -> String:
    """The canonical two-tree config, from the fixture file the Rust crate holds."""
    with open("golden/two_tree.canonical.json", "r") as f:
        return f.read()


def reordered_text() raises -> String:
    """The reordered spelling of it."""
    with open("golden/two_tree.reordered.json", "r") as f:
        return f.read()


def minimal_text() raises -> String:
    """The minimal canonical config."""
    with open("golden/minimal.canonical.json", "r") as f:
        return f.read()


def golden() raises -> BundleConfig:
    """The two-tree config, parsed."""
    return BundleConfig.parse(Span(b(two_tree_text())))


def minimal() raises -> BundleConfig:
    """The minimal config, parsed."""
    return BundleConfig.parse(Span(b(minimal_text())))


def edited(old: String, new: String) raises -> BundleConfig:
    """The two-tree document with the first `old` replaced by `new`, parsed.
    Raises `Error` when `old` is not in the document (the edit would be a
    no-op); a refusal of the config is the typed `ConfigError`."""
    return BundleConfig.parse(Span(b(replaced(old, new))))


def replace_first(text: String, old: String, new: String) raises -> String:
    """`text` with the first `old` replaced by `new`. Raises `Error` when `old`
    is not in `text` (the edit would be a no-op)."""
    var at = text.find(old).or_else(-1)
    if at < 0:
        raise Error("the edit finds nothing to replace: " + old)
    return String(text[byte=0:at]) + new + String(text[byte = at + old.byte_length() :])


def replaced(old: String, new: String) raises -> String:
    """The two-tree document with the first `old` replaced by `new`."""
    return replace_first(two_tree_text(), old, new)


def parse_text(text: String) raises ConfigError -> BundleConfig:
    """`BundleConfig.parse` of the bytes of `text`."""
    return BundleConfig.parse(Span(b(text)))


def dir_of(root: String, c: String) -> String:
    """The store directory of the tree whose diff id is 64 times `c`."""
    return root + "/v1/objects/trees/" + rep(c, 64)


struct MatRun(Movable):
    """The inputs of `materialise` a test changes one at a time."""

    var root: String
    var writable: List[NamedPath]
    var developer_dir: Optional[String]
    var base: List[EnvPair]
    var job_env: List[EnvPair]
    var job_args: List[String]

    def __init__(out self):
        self.root = "/store"
        self.writable = List[NamedPath]()
        self.developer_dir = Optional[String](None)
        self.base = List[EnvPair]()
        self.job_env = List[EnvPair]()
        self.job_args = List[String]()

    def inputs(self) -> Inputs:
        """The inputs as `materialise` takes them."""
        var inputs = Inputs(self.root)
        inputs.writable = self.writable.copy()
        inputs.developer_dir = self.developer_dir.copy()
        inputs.base_env = self.base.copy()
        inputs.job_env = self.job_env.copy()
        inputs.job_args = self.job_args.copy()
        return inputs^

    def go(self, config: BundleConfig) raises MaterialiseError -> Materialised:
        """Resolves `config` for this run."""
        return materialise(config, self.inputs())

    def refusal(self, config: BundleConfig) raises -> MaterialiseError:
        """The refusal of `go`; raises `Error` when it succeeds."""
        try:
            _ = self.go(config)
        except e:
            return e.copy()
        raise Error("materialise accepted")

    def env(self, config: BundleConfig) raises -> List[EnvPair]:
        """The environment of a run that succeeds."""
        try:
            return self.go(config).env.copy()
        except e:
            raise Error(String(e))


# ---- pieces of config documents ----


def hex_id(c: String) -> String:
    """`sha256:` and 64 times `c`."""
    return "sha256:" + rep(c, 64)


def replace_between(text: String, start: String, end: String, new: String) raises -> String:
    """`text` with what lies between the first `start` and the next `end` (both
    kept) replaced by `new`."""
    var a = text.find(start).or_else(-1)
    if a < 0:
        raise Error("no " + start)
    var from_ = a + start.byte_length()
    var rest = String(text[byte=from_:])
    var z = rest.find(end).or_else(-1)
    if z < 0:
        raise Error("no " + end)
    return String(text[byte=0:from_]) + new + String(rest[byte=z:])


def layers_text(count: Int) -> String:
    """The `layers` array of `count` one-byte layers named `t<i>`."""
    var out = String("[")
    for i in range(count):
        if i > 0:
            out += ","
        var hex = String(i)
        out += (
            '{"tree":"t' + String(i) + '","diff_id":"sha256:' + rep("0", 64 - hex.byte_length()) + hex
            + '","uncompressed_bytes":1,"entries":1,"license":"MIT","source_url":"https://example.invalid/s"}'
        )
    return out + "]"


def with_layers(count: Int) raises -> String:
    """The golden document with `count` layers (and no writable tree)."""
    return replace_between(two_tree_text(), '"layers":', ',"env"', layers_text(count))


def rule_text(name: String, op: String, values: String) -> String:
    """One env rule of a document: `values` is the JSON array text."""
    return '{"name":"' + name + '","op":"' + op + '","values":' + values + ',"locked":false}'


def values_text(count: Int) -> String:
    var out = String("")
    for i in range(count):
        if i > 0:
            out += ","
        out += '"/a"'
    return out^


