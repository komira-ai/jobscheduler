# =============================================================================
# scan.mojo: the scan of a host's setuid and setgid files.
#
# The port of crates/js-mac-pool/src/seatbelt/scan.rs.
#
# What differs from the Rust crate:
#   - The walk is over komira's `list_dir` (the entries of one directory with their `lstat` facts, by name), so a
#     directory holding an entry whose name is not UTF-8 is skipped as one that cannot be read; Rust reads such a
#     name lossily.
#   - `PrivilegedScan` is made by `scan_privileged` alone (and by `PrivilegedScan.of` for a test that needs a found
#     list); `paths` answers sorted, distinct paths.
# =============================================================================

from libc.path_calls import FileKind

from ._fs import entries_of, stat_of

comptime _PRIVILEGED_BITS = 0o6000


struct PrivilegedScan(Copyable, Equatable, Movable):
    """The setuid and setgid files a scan found: sorted, each once. Only a scan makes one, so the check against the
    base set cannot be skipped by passing an empty list by hand."""

    var _paths: List[String]

    def __init__(out self, *, _paths: List[String]):
        self._paths = _paths.copy()

    def paths(self) -> List[String]:
        """The paths found, sorted."""
        return self._paths.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._paths == other._paths

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _insert_sorted(mut found: List[String], path: String):
    var at = len(found)
    for i in range(len(found)):
        if found[i] == path:
            return
        if path < found[i]:
            at = i
            break
    found.insert(at, path)


def scan_privileged(roots: List[String]) -> PrivilegedScan:
    """Walks `roots` and answers every regular file with a set-user-id or set-group-id bit. Links are not followed; a
    missing root or an unreadable directory holds nothing; the same file under two roots is found once. The agent
    runs it as root."""
    var stack = List[String]()
    for i in range(len(roots)):
        stack.append(roots[i])
    var found = List[String]()
    while len(stack) > 0:
        var path = stack.pop()
        try:
            var meta = stat_of(path)
            if meta.kind == FileKind.DIRECTORY:
                try:
                    var entries = entries_of(path)
                    var base = path if path.endswith("/") else path + "/"
                    for i in range(len(entries)):
                        stack.append(base + entries[i].path)
                except:
                    pass
            elif meta.kind == FileKind.REGULAR and (meta.mode & _PRIVILEGED_BITS) != 0:
                _insert_sorted(found, path)
        except:
            pass
    return PrivilegedScan(_paths=found)
