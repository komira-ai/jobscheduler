# =============================================================================
# paths.mojo: the small path and directory helpers the adoption reads the host
# with: path equality as Rust's `Path ==` reads it, `file_name`, `parent`,
# `strip_prefix`, `is_dir`, `in_cgroup`, `named_in` and `removed`.
#
# The port of `is_dir`, `in_cgroup` and `named_in` of
# `crates/js-agent/src/crun/adopt.rs` and of the `Path` calls its checks make.
#
# Differences from Rust:
# - A path is a `String`. Two paths are equal when they have the same
#   components: a doubled `/`, a `.` component and a trailing `/` do not count,
#   and a `..` is never resolved, as `Path ==` does.
# - `named_in` lists a directory through komira's `list_dir`, which raises for
#   a name that is not UTF-8: such a directory lists nothing here, where Rust
#   skips the one name.
# - `removed` is `tree.remove_tree` with its failure as text, and a tree that
#   is not there as removed.
# =============================================================================

from js_contain import read_text_or_empty, text_lines
from libc.dir_walk import DirEntry, list_dir
from libc.path_calls import FileKind, lstat

from .tree import remove_tree

comptime _SLASH: UInt8 = 47


def split_on(text: String, separator: UInt8) -> List[String]:
    """`text` cut at each `separator` byte, as Rust's `str::split` with a
    character does: `a,` gives `a` and an empty text, `""` gives one empty
    text."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == separator:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start : len(bytes)]))
    return out^


def is_absolute(path: String) -> Bool:
    """Whether `path` starts at the root."""
    return path.startswith("/")


def parts_of(path: String) -> List[String]:
    """The components of `path` that name something: not empty and not `.`.
    A `..` is a component."""
    var out = List[String]()
    var pieces = split_on(path, _SLASH)
    for i in range(len(pieces)):
        if pieces[i].byte_length() > 0 and pieces[i] != ".":
            out.append(pieces[i].copy())
    return out^


def _rebuilt(absolute: Bool, parts: List[String], count: Int) -> String:
    """The first `count` of `parts` as a path."""
    var out = String()
    if absolute:
        out += "/"
    for i in range(count):
        if i > 0:
            out += "/"
        out += parts[i]
    return out^


def same_path(a: String, b: String) -> Bool:
    """Whether `a` and `b` are the same path as Rust's `Path ==` reads them:
    the same components, both absolute or both not."""
    return is_absolute(a) == is_absolute(b) and parts_of(a) == parts_of(b)


def file_name(path: String) -> Optional[String]:
    """The last component of `path`; nothing when it has none or ends in
    `..`."""
    var parts = parts_of(path)
    if len(parts) == 0:
        return None
    var last = parts[len(parts) - 1].copy()
    if last == "..":
        return None
    return Optional[String](last^)


def parent_of(path: String) -> Optional[String]:
    """`path` without its last component; nothing for the root or an empty
    path. The parent of a one-component relative path is the empty path."""
    var parts = parts_of(path)
    if len(parts) == 0:
        return None
    return Optional[String](_rebuilt(is_absolute(path), parts, len(parts) - 1))


def strip_prefix(path: String, prefix: String) -> Optional[List[String]]:
    """The components of `path` after `prefix`, when `prefix` is a leading
    run of its components (both absolute or both not); nothing otherwise."""
    if is_absolute(path) != is_absolute(prefix):
        return None
    var whole = parts_of(path)
    var head = parts_of(prefix)
    if len(head) > len(whole):
        return None
    for i in range(len(head)):
        if head[i] != whole[i]:
            return None
    var rest = List[String]()
    for i in range(len(head), len(whole)):
        rest.append(whole[i].copy())
    return Optional[List[String]](rest^)


def join_path(base: String, name: String) -> String:
    """`base/name`, with no second slash after a base that ends in one."""
    if base.endswith("/"):
        return base + name
    return base + "/" + name


def file_stem(path: String) -> String:
    """The last component of `path` without what follows its last dot, when
    that dot is not the first byte; empty when it has no last component."""
    var leaf = file_name(path)
    if not leaf:
        return String()
    var bytes = leaf.value().as_bytes()
    var at = len(bytes)
    while at > 1:
        at -= 1
        if bytes[at] == 46:
            return String(leaf.value()[byte=0:at])
    return leaf.take()


def is_dir(path: String) -> Bool:
    """Whether `path` is a directory and not a link."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def _entries(dir: String) -> List[DirEntry]:
    """What `dir` holds; nothing when it cannot be listed."""
    try:
        return list_dir(dir)
    except:
        return List[DirEntry]()


def in_cgroup(dir: String, pid: UInt32) -> Bool:
    """Whether the process `pid` is in the `cgroup.procs` of the cgroup `dir`,
    or of a cgroup below it (a link is not followed). What cannot be read
    lists nothing."""
    var wanted = String(pid)
    var lines = text_lines(read_text_or_empty(join_path(dir, "cgroup.procs")))
    for i in range(len(lines)):
        if String(lines[i].strip()) == wanted:
            return True
    var children = _entries(dir)
    for i in range(len(children)):
        if children[i].stat.kind == FileKind.DIRECTORY:
            if in_cgroup(join_path(dir, children[i].path), pid):
                return True
    return False


def named_in(dir: String, marker: String) -> List[String]:
    """What follows `marker` in the name of each entry of `dir` that starts
    with it, in the order of the names (a name is listed once). An
    unreadable directory gives nothing."""
    var out = List[String]()
    var entries = _entries(dir)
    for i in range(len(entries)):
        var name = entries[i].path.copy()
        if name.startswith(marker):
            out.append(String(name[byte=marker.byte_length() : name.byte_length()]))
    return out^


def removed(path: String) -> Optional[String]:
    """Removes `path` with everything in it (`tree.remove_tree`). Nothing when
    it is gone or was never there; else what went wrong."""
    try:
        remove_tree(path)
        return None
    except e:
        if e.not_found:
            return None
        return Optional[String](e.message.copy())
