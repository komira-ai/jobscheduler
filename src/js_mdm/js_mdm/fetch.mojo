# =============================================================================
# fetch.mojo: `js-mdm fetch`: download the pinned archives into a directory, as the operator's own user, checking each
# against its pin.
#
# The port of crates/js-mdm/src/fetch.rs. It refuses to run as root: it does not drop privileges, so run it as your own
# user (a download is never root's). It also refuses a directory inside a git work tree, found after every symbolic link
# in `--dir` is resolved, so a link into a repository does not hide it. An archive already in the directory is kept when
# its sha256 is the pin and refused when it is not (delete it and re-run). A missing one is printed as a `DRY-RUN:` line,
# or with `--apply` downloaded, checked, and written to its name; a download whose sha256 is not the pin is written to
# `<file>.rejected` for inspection and fails the run.
# =============================================================================

from js_host_step import DRY_RUN_NOTE, Host, Ids, Mode, NOTHING_TO_DO
from js_mdm_core import AbsPath, Pin, Pins, Tool

from ._host import canonical_of, mkdir_of, read_of, say, stat_of, write_of
from ._text import sha_hex
from .env import Download, Env, Output, RandomSource
from .error import MdmError

comptime MAX_ARCHIVE: Int = 256 * 1024 * 1024
"""The largest archive downloaded, in bytes."""


struct Fetch(Copyable, Movable):
    """What `fetch` was asked for."""

    var dir: String
    """Where the archives go: absolute, outside every git work tree."""
    var only: List[Tool]
    """Only these tools; every pinned tool when empty."""

    def __init__(out self, dir: String, var only: List[Tool]):
        """A request for the archives in `dir`, of the tools `only` (all when empty)."""
        self.dir = dir
        self.only = only^

    def wants(self, tool: Tool) -> Bool:
        """Whether `tool` is asked for."""
        if len(self.only) == 0:
            return True
        for i in range(len(self.only)):
            if self.only[i] == tool:
                return True
        return False


struct _Todo(Copyable, Movable):
    """A download still to do."""

    var pin: Pin
    var file: String

    def __init__(out self, var pin: Pin, file: String):
        self.pin = pin^
        self.file = file


def _outside_git[H: Host & Deinitable](host: H, dir: String, given: String) raises MdmError:
    """Refuse `dir` when it or a directory above it holds `.git`: archives and keys are never kept where they could be
    committed."""
    var above = dir
    while True:
        var root = above
        if above == "/":
            root = String()
        var git = root + "/.git"
        if stat_of(host, git):
            raise MdmError.in_git_tree(given, git)
        if above.byte_length() <= 1:
            break
        var cut = 0
        var raw = above.as_bytes()
        for i in range(len(raw)):
            if raw[i] == 47:
                cut = i
        if cut > 0:
            var shorter = String(above[byte=0:cut])
            above = shorter
        else:
            above = "/"


def _download[
    H: Host & Deinitable, N: Download, R: RandomSource
](mut env: Env[H, N, R], pin: Pin, dir: AbsPath, file: String) raises MdmError:
    """Download `pin`, check it, and write it to `file`."""
    var owner = Ids(env.host.euid(), env.host.egid())
    var url = String(pin.url)
    var bytes: List[UInt8]
    try:
        bytes = env.net.get(url, MAX_ARCHIVE)
    except e:
        raise MdmError.download(url, String(e))
    if not stat_of(env.host, dir.as_str()):
        mkdir_of(env.host, dir.as_str(), 0o755, owner)
    var got = sha_hex(bytes)
    if got != pin.sha256_hex():
        var kept = file + ".rejected"
        write_of(env.host, kept, 0o644, owner, bytes)
        raise MdmError.rejected(String(pin.tool), got, pin.sha256_hex(), kept)
    write_of(env.host, file, 0o644, owner, bytes)


def fetch_run[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], f: Fetch, pins: Pins, mode: Mode, mut out: O) raises MdmError:
    """Check what is in the directory, then print or carry out the downloads."""
    if env.host.euid() == 0:
        raise MdmError.fetch_as_root()
    try:
        _ = AbsPath.parse(f.dir)
    except e:
        raise MdmError.path(e)
    var canonical = canonical_of(env.host, f.dir)
    var dir: AbsPath
    try:
        dir = AbsPath.parse(canonical)
    except e:
        raise MdmError.path(e)
    _outside_git(env.host, dir.as_str(), f.dir)
    var todo = List[_Todo]()
    var all = pins.all()
    for i in range(len(all)):
        var pin = all[i].copy()
        if not f.wants(pin.tool):
            continue
        var file = dir.as_str() + "/" + pin.archive()
        var bytes = read_of(env.host, file)
        if bytes:
            var got = sha_hex(bytes.value())
            if got != pin.sha256_hex():
                raise MdmError.kept_differs(file, got, pin.sha256_hex())
            say(out, "kept: " + file + " (" + String(pin.tool) + " " + pin.version + ", sha256 is the pin)")
        else:
            todo.append(_Todo(pin^, file))
    if len(todo) == 0:
        say(out, NOTHING_TO_DO)
    for i in range(len(todo)):
        var pin = todo[i].pin.copy()
        var file = todo[i].file
        var url = String(pin.url)
        say(
            out,
            "fetch: " + String(pin.tool) + " " + pin.version + " from " + url + " (pin " + pin.sha256_hex() + ")",
        )
        var step = "download " + url + " to " + file + " and check its sha256"
        if mode == Mode.DRY_RUN:
            say(out, "DRY-RUN: " + step)
        else:
            say(out, "+ " + step)
            _download(env, pin, dir, file)
            say(out, "ok: " + file)
    if mode == Mode.DRY_RUN and len(todo) > 0:
        say(out, DRY_RUN_NOTE)
