# =============================================================================
# testing.mojo: what the tests of this package (and of its callers) run the program with. It is library code, in the
# package so that the tests share it; no production code imports it.
#
# The port of crates/js-bundle-cli/tests/common/mod.rs:
#   - `Scratch`: a directory of its own, removed by `remove` (Mojo drops a value after its last use, so a scratch
#     does not remove itself when it is dropped);
#   - `run`, `run_fake`, `Ran`: the program over `run_with` with its two streams kept in memory;
#   - `FakeServices`: the services of a run: a registry in memory (komira's `FakeOciRegistry`) in place of the loopback
#     server of the Rust tests, and the files a flag names;
#   - `make_tree`, `pack_args`, `packed`, `verify_args`: the sample tree and the command lines that use it;
#   - `json_string`, `json_value`, `json_has`, `edit_json_file`, `rewrite`, `manifest_path` ...: reading a layout and
#     damaging it;
#   - `fs_*`: the file-system calls the tests make, so a test names no path function of its own.
# =============================================================================

from std.ffi import external_call
from std.memory import ArcPointer
from std.tempfile import mkdtemp

from crypto import hex_lower, sha256
from json import JsonValue, parse_json_bytes
from libc.at_calls import OpenFlags, at_cwd, fchmodat, mkdirat, openat, renameat, symlinkat, unlinkat
from libc.dir_walk import list_dir, walk_dir
from libc.fd_write_all import write_all_fd
from libc.path_calls import FileKind, link_create_only, lstat
from oci.oci_fake_registry import FakeOciRegistry

from js_oci import Allow

from ._fs import remove_tree
from .program import run_with
from .services import MemoryOutput, Services, read_file_text

comptime REGISTRY_HOST = "127.0.0.1:5000"
"""The registry the push tests name: an identity only, the fake never listens; the plain-http entry needs a port."""


# --- scratch and runs ----------------------------------------------------------


struct Scratch(Movable):
    """A directory of its own, made in the temporary directory."""

    var _path: String

    def __init__(out self) raises:
        """A new empty directory."""
        self._path = mkdtemp()

    def path(self) -> String:
        """The directory."""
        return self._path.copy()

    def join(self, name: String) -> String:
        """The path of `name` in the directory."""
        return self._path + "/" + name

    def remove(mut self):
        """Removes the directory and everything in it, whatever the depth; a failure is ignored."""
        _ = remove_tree(self._path)


@fieldwise_init
struct Ran(Copyable, Movable):
    """What a run of the program did."""

    var status: Int
    """The exit status."""
    var out: String
    """What it wrote to standard output."""
    var err: String
    """What it wrote to standard error."""


def words(*parts: String) -> List[String]:
    """`parts` as a list: the arguments of a run."""
    var out = List[String]()
    for i in range(len(parts)):
        out.append(parts[i])
    return out^


struct FakeServices(Movable, Services):
    """The services of a test run: a registry in memory and the files `answer` names; any other path is read from
    disk as the real services read it."""

    comptime Transport = FakeOciRegistry

    var registry: Optional[FakeOciRegistry]
    """The registry served; it moves out in `open_registry` and back in `release_registry`."""
    var opened_hosts: List[String]
    """The authority of every `open_registry` call."""
    var opened_plain: List[Bool]
    """Whether each `open_registry` call asked for plain http."""
    var _log: ArcPointer[List[String]]
    var _paths: List[String]
    var _texts: List[String]

    def __init__(out self):
        """Services with no registry and no answers."""
        self.registry = None
        self.opened_hosts = List[String]()
        self.opened_plain = List[Bool]()
        self._log = ArcPointer[List[String]](List[String]())
        self._paths = List[String]()
        self._texts = List[String]()

    def serve(mut self, var registry: FakeOciRegistry):
        """Serves `registry` to the pushes of the run."""
        self.registry = Optional[FakeOciRegistry](registry^)

    def answer(mut self, path: String, text: String):
        """Makes `read_text(path)` answer `text`."""
        self._paths.append(path)
        self._texts.append(text)

    def read_log(self) -> List[String]:
        """Every path `read_text` was asked for, in order."""
        return self._log[].copy()

    def read_text(self, path: String) raises -> String:
        """The text `answer` gave `path`, else the file's text."""
        var log = self._log.copy()
        log[].append(path)
        for i in range(len(self._paths)):
            if self._paths[i] == path:
                return self._texts[i].copy()
        return read_file_text(path)

    def open_registry(mut self, authority: String, plain: Bool, allow: Allow) raises -> FakeOciRegistry:
        """The registry served, taken from the services until it is released."""
        self.opened_hosts.append(authority)
        self.opened_plain.append(plain)
        if not self.registry:
            raise Error("no registry is served")
        return self.registry.take()

    def release_registry(mut self, mut transport: FakeOciRegistry):
        """Takes the registry back, leaving an empty one in its place."""
        var held = FakeOciRegistry(String())
        swap(held, transport)
        self.registry = Optional[FakeOciRegistry](held^)


def run_fake(args: List[String], mut services: FakeServices) -> Ran:
    """The program with the arguments `args` over `services`."""
    var out = MemoryOutput()
    var err = MemoryOutput()
    var status = run_with(args, out.copy(), err.copy(), services)
    return Ran(status, out.text(), err.text())


def run(args: List[String]) -> Ran:
    """The program with the arguments `args` over services that serve no registry."""
    var services = FakeServices()
    return run_fake(args, services)


# --- files ---------------------------------------------------------------------


def fs_mkdir(path: String) raises:
    """Makes the directory `path`; one that exists is left as it is."""
    _ = mkdirat(at_cwd(), path, 0o755)


def fs_write_bytes(path: String, bytes: List[UInt8]) raises:
    """Writes `bytes` to the file `path`, made or truncated."""
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o644)
    _ = write_all_fd(fd.raw(), Span(bytes), path)
    # the descriptor must outlive the write above: a value is destroyed after its last use
    _ = fd.is_valid()


def fs_write(path: String, text: String) raises:
    """Writes `text` to the file `path`, made or truncated."""
    fs_write_bytes(path, List[UInt8](Span(text.as_bytes())))


def fs_read(path: String) raises -> List[UInt8]:
    """The bytes of the file `path`."""
    with open(path, "r") as file:
        return file.read_bytes()


def fs_read_text(path: String) raises -> String:
    """The text of the file `path`."""
    return read_file_text(path)


def fs_exists(path: String) -> Bool:
    """Whether `path` names something (a dangling link does)."""
    try:
        return Bool(lstat(path))
    except:
        return False


def fs_count(dir: String) raises -> Int:
    """The number of entries of the directory `dir`."""
    return len(list_dir(dir))


def fs_remove(path: String) raises:
    """Removes the file, the link or the empty directory `path`."""
    var seen = lstat(path)
    var directory = False
    if seen:
        directory = seen.value().kind == FileKind.DIRECTORY
    unlinkat(at_cwd(), path, directory)


def fs_rename(from_: String, to: String) raises:
    """Renames `from_` to `to`."""
    renameat(at_cwd(), from_, at_cwd(), to)


def fs_symlink(target: String, link: String) raises:
    """Makes `link` a symbolic link holding `target`."""
    symlinkat(target, at_cwd(), link)


def fs_hard_link(existing: String, new: String) raises:
    """Gives the file `existing` the second name `new`."""
    _ = link_create_only(existing, new)


def fs_chmod(path: String, mode: Int) raises:
    """Sets the permission bits of `path` to `mode`."""
    fchmodat(at_cwd(), path, mode)


def fs_mkfifo(path: String) raises:
    """Makes a FIFO at `path` (komira's `libc` has no `mkfifo`)."""
    var name = path.copy()
    # FFI-BOUNDARY: the pointer is `name`'s own buffer, owned and freed by `name` in this frame; libc's `mkfifo` reads
    # the path during the call and keeps nothing. The one raw call is here until komira's `libc` owns `mkfifo`.
    # SAFETY: `name` owns its NUL-terminated buffer and outlives the synchronous call; the kernel reads the path and
    # keeps no pointer.
    var failed = external_call["mkfifo", Int32](name.as_c_string_span().ptr(), Int32(0o644))
    _ = name.byte_length()
    if failed != 0:
        raise Error("mkfifo " + path + " failed")


def fs_snapshot(dir: String) raises -> String:
    """The canonical text of every regular file below `dir`: its path relative to `dir` and the SHA-256 of its bytes,
    one to a line, sorted."""
    var lines = List[String]()
    for entry in walk_dir(dir):
        if entry.stat.kind == FileKind.REGULAR:
            var bytes = fs_read(dir + "/" + entry.path)
            var sum = sha256(Span(bytes))
            var line = entry.path + " " + hex_lower(Span(sum))
            var at = 0
            for each in lines:
                at += Int(each < line)
            lines.insert(at, line^)
    return "\n".join(lines)


# --- the sample bundle ---------------------------------------------------------


def make_tree(root: String, marker: String) raises:
    """The sample tree in the directory `root`: `bin/tool` (an executable script naming `marker`), `lib/data.txt` and
    the link `bin/alias` to `tool`: five entries with the two directories."""
    fs_mkdir(root + "/bin")
    fs_mkdir(root + "/lib")
    fs_write(root + "/bin/tool", "#!/bin/sh\necho " + marker + "\n")
    fs_chmod(root + "/bin/tool", 0o755)
    fs_write(root + "/lib/data.txt", "data " + marker + "\n")
    fs_symlink("tool", root + "/bin/alias")


@fieldwise_init
struct TreeFlag(Copyable, Movable):
    """A `--tree NAME=DIR` flag."""

    var name: String
    """The tree's name."""
    var dir: String
    """The directory it is packed from."""


def pack_args(out_dir: String, trees: List[TreeFlag]) -> List[String]:
    """`pack` into `out_dir` with a name, version and OS version, and each tree with a licence and a source URL."""
    var args = words("pack", "--out", out_dir, "--name", "sample", "--bundle-version", "1.0.0", "--os-version", "14.0")
    for tree in trees:
        args.append("--tree")
        args.append(tree.name + "=" + tree.dir)
        args.append("--license")
        args.append(tree.name + "=MIT")
        args.append("--source-url")
        args.append(tree.name + "=https://example.invalid/" + tree.name)
    return args^


def verify_args(layout: String, scratch: String) -> List[String]:
    """`verify` of `layout` with the scratch directory `scratch`."""
    return words("verify", layout, "--scratch", scratch)


struct Packed(Movable):
    """A bundle `packed` made."""

    var layout: String
    """The layout directory."""
    var digest: String
    """The manifest digest `pack` printed."""

    def __init__(out self, layout: String, digest: String):
        """A bundle in `layout` whose manifest is `digest`."""
        self.layout = layout.copy()
        self.digest = digest.copy()


def packed(work: Scratch, name: String, marker: String) raises -> Packed:
    """Packs the sample tree of `marker` into `work/<name>`; raises when the pack fails."""
    var tree = work.join(name + "-tree")
    fs_mkdir(tree)
    make_tree(tree, marker)
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", tree))
    var layout = work.join(name)
    var ran = run(pack_args(layout, trees))
    if ran.status != 0:
        raise Error("pack failed: " + ran.err)
    return Packed(layout, String(ran.out.strip()))


# --- reading a layout ------------------------------------------------------------


def blob_path(layout: String, digest: String) -> String:
    """The file that holds the blob `digest` (`sha256:<hex>`) in `layout`."""
    return layout + "/blobs/sha256/" + String(digest[byte = 7 : digest.byte_length()])


def _segments(pointer: String) -> List[String]:
    """The parts of a JSON pointer (`/a/0/b`) or of a path without the leading slash (`a/0/b`)."""
    var out = List[String]()
    for part in pointer.split("/"):
        if part.byte_length() > 0:
            out.append(String(part))
    return out^


def _load(path: String) raises -> JsonValue:
    return parse_json_bytes(fs_read(path))


def _at(value: JsonValue, segments: List[String]) raises -> JsonValue:
    var here = value.copy()
    for segment in segments:
        if here.is_array():
            here = here.element_at(Int(segment))
        else:
            here = here.get(segment)
    return here^


def json_string(file: String, pointer: String) raises -> String:
    """The string at the JSON pointer `pointer` of the document `file`."""
    return _at(_load(file), _segments(pointer)).as_string()


def json_value(file: String, pointer: String) raises -> String:
    """The compact JSON text of the value at the pointer `pointer` of the document `file`."""
    return _at(_load(file), _segments(pointer)).serialize()


def json_has(file: String, pointer: String) raises -> Bool:
    """Whether the document `file` has a value at the pointer `pointer`."""
    var here = _load(file)
    for segment in _segments(pointer):
        if here.is_array():
            var at = Int(segment)
            if at >= here.array_len():
                return False
            here = here.element_at(at)
        elif here.is_object() and here.has(segment):
            here = here.get(segment)
        else:
            return False
    return True


def manifest_digest(layout: String) raises -> String:
    """The digest of the first manifest `index.json` lists."""
    return json_string(layout + "/index.json", "/manifests/0/digest")


def manifest_path(layout: String) raises -> String:
    """The file that holds the first manifest."""
    return blob_path(layout, manifest_digest(layout))


def config_path(layout: String) raises -> String:
    """The file that holds the config the first manifest names."""
    return blob_path(layout, json_string(manifest_path(layout), "/config/digest"))


def layer_digest(layout: String, index: Int) raises -> String:
    """The digest of layer `index` of the first manifest."""
    return json_string(manifest_path(layout), "/layers/" + String(index) + "/digest")


# --- damaging a layout -------------------------------------------------------------


struct Edit(Copyable, Movable):
    """A change to a JSON document: a member or element set, or a copy of an element appended."""

    var path: String
    """Where, as `a/b/0/c`: a part of digits indexes an array."""
    var json: String
    """The JSON text to set (empty for a copy)."""
    var index: Int
    """The element of the array at `path` to append a copy of (-1 for a set)."""

    def __init__(out self, path: String, json: String, index: Int):
        """An edit."""
        self.path = path.copy()
        self.json = json.copy()
        self.index = index

    @staticmethod
    def set(path: String, json: String) -> Edit:
        """Sets the member or element at `path` to the JSON text `json`; a member that is not there is appended."""
        return Edit(path, json, -1)

    @staticmethod
    def push_copy(path: String, index: Int) -> Edit:
        """Appends a copy of element `index` of the array at `path`."""
        return Edit(path, String(), index)


def _apply(value: JsonValue, segments: List[String], depth: Int, edit: Edit) raises -> JsonValue:
    """`value` with `edit` applied where `segments` leads from `depth`, members and elements in their order."""
    if depth == len(segments):
        if edit.index < 0:
            return parse_json_bytes(List[UInt8](Span(edit.json.as_bytes())))
        var grown = value.copy()
        grown.push(value.element_at(edit.index))
        return grown^
    var segment = segments[depth].copy()
    if value.is_array():
        var out = JsonValue.empty_array()
        for i in range(value.array_len()):
            if i == Int(segment):
                out.push(_apply(value.element_at(i), segments, depth + 1, edit))
            else:
                out.push(value.element_at(i))
        return out^
    var out = JsonValue.empty_object()
    var found = False
    for i in range(value.num_members()):
        var key = value.key_at(i)
        if key == segment:
            found = True
            out.set_member(key^, _apply(value.value_at(i), segments, depth + 1, edit))
        else:
            out.set_member(key^, value.value_at(i))
    if not found:
        out.set_member(segment^, _apply(JsonValue.null(), segments, depth + 1, edit))
    return out^


def _edited(value: JsonValue, edits: List[Edit]) raises -> JsonValue:
    var out = value.copy()
    for edit in edits:
        out = _apply(out, _segments(edit.path), 0, edit)
    return out^


def edit_json_file(path: String, edits: List[Edit]) raises:
    """Rewrites the document `path` with `edits` applied; members keep their order."""
    fs_write(path, _edited(_load(path), edits).serialize())


def _digest_of(bytes: List[UInt8]) -> String:
    var sum = sha256(Span(bytes))
    return "sha256:" + hex_lower(Span(sum))


def rewrite(layout: String, manifest_edits: List[Edit], config_edits: List[Edit]) raises:
    """Edits the manifest and the config of the first manifest, writes both as blobs of the digests they now have,
    points the manifest at the new config (digest and size) and the index at the new manifest, so the layout is well
    formed except for the edits."""
    var manifest = _load(manifest_path(layout))
    var config = _edited(_load(config_path(layout)), config_edits)
    var config_text = config.serialize()
    var config_bytes = List[UInt8](Span(config_text.as_bytes()))
    var config_digest = _digest_of(config_bytes)
    fs_write_bytes(blob_path(layout, config_digest), config_bytes)
    var repoint = List[Edit]()
    repoint.append(Edit.set("config/digest", JsonValue.from_string(config_digest).serialize()))
    repoint.append(Edit.set("config/size", String(len(config_bytes))))
    var edited = _edited(_edited(manifest, manifest_edits), repoint)
    var manifest_text = edited.serialize()
    var manifest_bytes = List[UInt8](Span(manifest_text.as_bytes()))
    var new_digest = _digest_of(manifest_bytes)
    fs_write_bytes(blob_path(layout, new_digest), manifest_bytes)
    var index_edits = List[Edit]()
    index_edits.append(Edit.set("manifests/0/digest", JsonValue.from_string(new_digest).serialize()))
    index_edits.append(Edit.set("manifests/0/size", String(len(manifest_bytes))))
    edit_json_file(layout + "/index.json", index_edits)
