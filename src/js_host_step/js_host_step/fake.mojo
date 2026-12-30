# =============================================================================
# fake.mojo: a host in memory for tests: a file tree, and programs that answer
# only as told.
#
# The port of `crates/js-host-step/src/fake.rs`. The runner is fail closed:
# `FakeHost.run` records every command line, then answers it from a reply
# registered for exactly that line, or for a prefix of it, and fails with an
# error for any other: a program a test did not expect is never "run", and
# never silently succeeds. The account lookups of `root` are answered from the
# start.
#
# The tree is two lists kept in the byte order of the paths (the Rust
# `BTreeMap`), so `paths` is sorted.
# =============================================================================

from .consts import GETENT
from .host import Cmd, Host, HostError, Ids, Kind, Meta, RunOutput, octal4

# The longest chain of links `canonical` follows before it gives up.
comptime _MAX_HOPS: Int = 40


struct Node(Copyable, Equatable, Movable, Writable):
    """A file or directory in the fake tree. What it writes as text holds the
    length of the content, not the content: a failed assertion on a tree that
    holds a secret does not print it."""

    var kind: Kind
    """File or directory (or other, for a link)."""
    var mode: Int
    """The permission bits."""
    var uid: Int
    """The owning user."""
    var gid: Int
    """The owning group."""
    var bytes: List[UInt8]
    """The content (empty for a directory; the absolute target of a link)."""

    def __init__(out self, kind: Kind, mode: Int, uid: Int, gid: Int, bytes: List[UInt8]):
        """A node of these facts."""
        self.kind = kind
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.bytes = bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.mode == other.mode
            and self.uid == other.uid
            and self.gid == other.gid
            and self.bytes == other.bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Node { kind: File, mode: 0600, uid: 0, gid: 0, bytes: 9 bytes }`."""
        writer.write(
            "Node { kind: ", self.kind, ", mode: ", octal4(self.mode), ", uid: ", self.uid,
            ", gid: ", self.gid, ", bytes: ", len(self.bytes), " bytes }",
        )


struct _Reply(Copyable, Movable):
    """A command line and what it answers."""

    var argv: List[String]
    var output: RunOutput

    def __init__(out self, argv: List[String], output: RunOutput):
        self.argv = argv.copy()
        self.output = output.copy()


struct _Effect(Copyable, Movable):
    """A command line, and the file it leaves when it runs."""

    var argv: List[String]
    var path: String
    var node: Node

    def __init__(out self, argv: List[String], path: String, node: Node):
        self.argv = argv.copy()
        self.path = path
        self.node = node.copy()


def _starts_with(argv: List[String], prefix: List[String]) -> Bool:
    """Whether the words of `argv` begin with the words of `prefix`."""
    if len(prefix) > len(argv):
        return False
    for i in range(len(prefix)):
        if argv[i] != prefix[i]:
            return False
    return True


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _components(path: String) -> List[String]:
    """The non-empty parts of `path` between slashes."""
    var out = List[String]()
    for part in path.split("/"):
        if part.byte_length() > 0:
            out.append(String(part))
    return out^


struct FakeHost(Host):
    """The fake host: a tree of `Node`s, replies for the commands it may run,
    and a record of the commands it was asked to."""

    var _euid: Int
    var _paths: List[String]
    var _nodes: List[Node]
    var _exact: List[_Reply]
    var _prefixes: List[_Reply]
    var _calls: List[List[String]]
    var _unreadable: List[String]
    var _unstattable: List[String]
    var _effects: List[_Effect]

    def __init__(out self, euid: Int):
        """A host whose effective user is `euid`, with an empty tree. The
        account lookups of `root` are answered."""
        self._euid = euid
        self._paths = List[String]()
        self._nodes = List[Node]()
        self._exact = List[_Reply]()
        self._prefixes = List[_Reply]()
        self._calls = List[List[String]]()
        self._unreadable = List[String]()
        self._unstattable = List[String]()
        self._effects = List[_Effect]()
        self.reply([GETENT, "passwd", "root"], 0, "root:x:0:0:root:/root:/bin/sh\n")
        self.reply([GETENT, "group", "root"], 0, "root:x:0:\n")

    def reply(mut self, argv: List[String], code: Int, stdout: String):
        """Makes `argv` (the program first) answer with `code` and `stdout`,
        replacing an earlier reply for the same line."""
        _set_reply(self._exact, argv, RunOutput(code, stdout, ""))

    def reply_prefix(mut self, argv: List[String], code: Int, stdout: String):
        """Makes every line that starts with `argv` answer with `code` and
        `stdout`, unless a reply for the whole line is registered."""
        _set_reply(self._prefixes, argv, RunOutput(code, stdout, ""))

    def add_user(mut self, name: String, id: Int):
        """Registers the user `name` with `id` as its uid and gid, and its
        group."""
        var passwd = name + ":x:" + String(id) + ":" + String(id) + "::/nonexistent:/usr/sbin/nologin\n"
        self.reply([GETENT, "passwd", name], 0, passwd)
        self.reply([GETENT, "group", name], 0, name + ":x:" + String(id) + ":\n")

    def effect(mut self, argv: List[String], path: String, mode: Int, owner: Ids, bytes: List[UInt8]):
        """Makes the command `argv`, when it runs, leave a file at `path` (as a
        program that writes one does)."""
        self._effects.append(_Effect(argv, path, Node(Kind.FILE, mode, owner.uid, owner.gid, bytes)))

    def put_symlink(mut self, path: String, target: String):
        """A symbolic link at `path` to the absolute path `target`."""
        self._put(path, Kind.OTHER, 0o777, Ids(0, 0), _bytes(target))

    def put_link(mut self, path: String):
        """A symbolic link at `path` to somewhere that does not matter."""
        self.put_symlink(path, "/link-target")

    def put_file(mut self, path: String, mode: Int, owner: Ids, bytes: List[UInt8]):
        """A file at `path`, replacing what is there."""
        self._put(path, Kind.FILE, mode, owner, bytes)

    def put_dir(mut self, path: String, mode: Int, owner: Ids):
        """A directory at `path`, replacing what is there."""
        self._put(path, Kind.DIR, mode, owner, List[UInt8]())

    def _put(mut self, path: String, kind: Kind, mode: Int, owner: Ids, bytes: List[UInt8]):
        var node = Node(kind, mode, owner.uid, owner.gid, bytes)
        var at = self._index(path)
        if at >= 0:
            self._nodes[at] = node^
            return
        # Insert in the byte order of the paths.
        var place = len(self._paths)
        for i in range(len(self._paths)):
            if path < self._paths[i]:
                place = i
                break
        self._paths.insert(place, path)
        self._nodes.insert(place, node^)

    def _index(self, path: String) -> Int:
        for i in range(len(self._paths)):
            if self._paths[i] == path:
                return i
        return -1

    def deny_read(mut self, path: String):
        """Makes reading `path` fail with "permission denied" (it is still
        there)."""
        self._unreadable.append(path)

    def deny_stat(mut self, path: String):
        """Makes `stat` of `path` fail with "permission denied"."""
        self._unstattable.append(path)

    def node(self, path: String) -> Optional[Node]:
        """The node at `path`."""
        var at = self._index(path)
        if at < 0:
            return None
        return Optional[Node](self._nodes[at].copy())

    def paths(self) -> List[String]:
        """The paths below the root, sorted."""
        return self._paths.copy()

    def calls(self) -> List[List[String]]:
        """Every command line run so far (program first), in order."""
        return self._calls.copy()

    def clear_calls(mut self):
        """Forgets the commands run so far."""
        self._calls.clear()

    def euid(self) -> Int:
        """The effective user id it was made with."""
        return self._euid

    def egid(self) -> Int:
        """The effective group id: the same number."""
        return self._euid

    def canonical(self, path: String) raises HostError -> String:
        """`path` with every symbolic link on the way replaced by its
        target (an absolute path); the part that does not exist is kept. A
        chain of more than 40 links raises `fake host: too many symbolic
        links`."""
        # The components still to walk, the next one last; targets are absolute.
        var todo = _components(path)
        todo.reverse()
        var done = List[String]()
        var hops = 0
        while len(todo) > 0:
            done.append(todo.pop())
            var here = "/" + "/".join(done)
            var link = self.node(here)
            if link and link.value().kind == Kind.OTHER:
                hops += 1
                if hops > _MAX_HOPS:
                    raise HostError.other("fake host: too many symbolic links")
                done.clear()
                var target = String(unsafe_from_utf8=Span(link.value().bytes))
                var parts = _components(target)
                parts.reverse()
                todo.extend(parts^)
        return "/" + "/".join(done)

    def stat(self, path: String) raises HostError -> Optional[Meta]:
        """The facts of the node at `path`; raises "permission denied" for a
        path denied to `stat`."""
        for denied in self._unstattable:
            if denied == path:
                raise HostError.permission_denied()
        var node = self.node(path)
        if not node:
            return None
        var n = node.take()
        return Optional[Meta](Meta(n.kind, n.mode, n.uid, n.gid, len(n.bytes)))

    def read(self, path: String) raises HostError -> Optional[List[UInt8]]:
        """The bytes of the file at `path`; as `read_limited` with no limit."""
        return self.read_limited(path, 1 << 62)

    def read_limited(self, path: String, limit: Int) raises HostError -> Optional[List[UInt8]]:
        """The bytes of the file at `path`. A denied path raises "permission
        denied", a link raises `fake host: refused: a symbolic link`, a file
        above `limit` raises "file too large"."""
        for denied in self._unreadable:
            if denied == path:
                raise HostError.permission_denied()
        var node = self.node(path)
        if not node:
            return None
        var n = node.take()
        if n.kind == Kind.OTHER:
            raise HostError.other("fake host: refused: a symbolic link")
        if len(n.bytes) > limit:
            raise HostError.file_too_large()
        return Optional[List[UInt8]](n.bytes.copy())

    def write(mut self, path: String, mode: Int, owner: Ids, bytes: List[UInt8]) raises HostError:
        """Puts the file at `path`."""
        self.put_file(path, mode, owner, bytes)

    def mkdir(mut self, path: String, mode: Int, owner: Ids) raises HostError:
        """Makes every parent of `path` that is missing (as root's 0755), then
        the directory itself."""
        var seen_first = False
        var raw = path.as_bytes()
        for i in range(len(raw)):
            if raw[i] != 47:
                continue
            if not seen_first:
                seen_first = True
                continue
            var above = String(unsafe_from_utf8=raw[0:i])
            if self._index(above) < 0:
                self.put_dir(above, 0o755, Ids(0, 0))
        self.put_dir(path, mode, owner)

    def remove(mut self, path: String) raises HostError:
        """Removes the node at `path`; nothing there is quiet."""
        var at = self._index(path)
        if at >= 0:
            _ = self._paths.pop(at)
            _ = self._nodes.pop(at)

    def run(mut self, cmd: Cmd) raises HostError -> RunOutput:
        """Records the command line, then answers it from the reply registered
        for exactly that line, or else the first prefix reply that matches;
        any other line raises `fake host: unexpected command LINE`. The effects
        of the command are applied once a reply is found."""
        var argv = cmd.argv()
        self._calls.append(argv.copy())
        var found = Optional[RunOutput]()
        for r in self._exact:
            if r.argv == argv:
                found = Optional[RunOutput](r.output.copy())
                break
        if not found:
            for r in self._prefixes:
                if _starts_with(argv, r.argv):
                    found = Optional[RunOutput](r.output.copy())
                    break
        if not found:
            raise HostError.other("fake host: unexpected command " + cmd.line())
        var effects = self._effects.copy()
        for e in effects:
            if e.argv == argv:
                self._put_node(e.path, e.node)
        return found.take()

    def _put_node(mut self, path: String, node: Node):
        self._put(path, node.kind, node.mode, Ids(node.uid, node.gid), node.bytes)


def _set_reply(mut replies: List[_Reply], argv: List[String], output: RunOutput):
    """Registers `output` for `argv` in `replies`, replacing the reply of the
    same words."""
    for i in range(len(replies)):
        if replies[i].argv == argv:
            _ = replies.pop(i)
            break
    replies.append(_Reply(argv, output))
