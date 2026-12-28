# =============================================================================
# subid.mojo: the subordinate id range every contained job runs in.
#
# The port of crates/js-agent/src/cli_runtime/subid.rs. The agent maps the ids
# 0 to 65535 of a job's user namespace onto one range of subordinate ids, so
# that no id inside a container is an id of the host. `Mapping.read` checks
# the four id files (`/etc/subuid`, `/etc/subgid`, `/etc/passwd`,
# `/etc/group`, read through js_agent_host's `FileReader`):
#
# - both subordinate files have an entry for the user (by name or by uid), of
#   at least `RANGE_LEN` ids, and the first entry is the range (for Docker the
#   user must have exactly one entry of exactly `RANGE_LEN` ids);
# - the range does not begin at 0 and ends below the largest id;
# - no other user's entry shares an id with the range;
# - no uid of `/etc/passwd` is in the uid range, and no gid of `/etc/group` or
#   primary gid of `/etc/passwd` is in the gid range.
#
# `RangeClaim` keeps two agents of one host from using overlapping ranges: it
# holds an `flock` for as long as it lives.
#
# Differences from Rust: the four files come through the `FileReader` seam
# (there is no `IdFiles` value); `JobUsers` holds a shared cell the settings
# fill when the runtime opens, as the `Arc<OnceLock>` of Rust does.
# =============================================================================

from std.memory import ArcPointer
from std.os import listdir

from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, lstat
from libc.process_calls import geteuid

from js_agent_host.seams import FileReader, ReadFailed
from js_agent_host.text import parse_u64, rust_lines, rust_trim, split_on

comptime RANGE_LEN: UInt32 = 65_536
"""How many ids a job's user namespace has, and so how many a range must
hold."""

comptime CLAIM_DIR: StaticString = "/run/js-agent/subid"
"""The directory in which running agents hold their claims of a range."""

comptime SUBUID_FILE: StaticString = "/etc/subuid"
"""The file holding the subordinate uid ranges."""
comptime SUBGID_FILE: StaticString = "/etc/subgid"
"""The file holding the subordinate gid ranges."""
comptime PASSWD_FILE: StaticString = "/etc/passwd"
"""The user database."""
comptime GROUP_FILE: StaticString = "/etc/group"
"""The group database."""


struct SubidErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why a range cannot be used."""

    var _v: Int

    comptime NO_ENTRY = SubidErrorKind(0)
    """The user has no entry."""
    comptime MALFORMED = SubidErrorKind(1)
    """The user's entry is not `name:start:count`."""
    comptime TOO_SMALL = SubidErrorKind(2)
    """The entry holds too few ids."""
    comptime IDENTITY = SubidErrorKind(3)
    """The range begins at 0."""
    comptime NOT_EXACT = SubidErrorKind(4)
    """Docker needs one entry of exactly `RANGE_LEN` ids."""
    comptime PAST_THE_END = SubidErrorKind(5)
    """The range runs past the largest id."""
    comptime UNRESOLVED = SubidErrorKind(6)
    """No runtime has resolved the range."""
    comptime OVERLAPS = SubidErrorKind(7)
    """The range holds an id of a host user or another user's range."""
    comptime CLAIMED = SubidErrorKind(8)
    """Another agent of this host holds an overlapping range."""
    comptime CLAIM = SubidErrorKind(9)
    """The claim directory or file cannot be made or read."""
    comptime UNREADABLE = SubidErrorKind(10)
    """One of the four files cannot be read."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct SubidError(Copyable, Movable, Writable):
    """Why a range cannot be used. The text names the flag."""

    var kind: SubidErrorKind
    """Which failure."""
    var message: String
    """The text, Rust's."""

    def __init__(out self, kind: SubidErrorKind, var message: String):
        self.kind = kind
        self.message = "--container-subuid: " + message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct IdRange(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A run of ids: `count` of them from `start`."""

    var _start: UInt32
    var _count: UInt32

    def __init__(out self, start: UInt32, count: UInt32):
        self._start = start
        self._count = count

    @staticmethod
    def single(id: UInt32) -> Self:
        """The one id `id`."""
        return Self(id, 1)

    @staticmethod
    def of_job(start: UInt32) -> Self:
        """The `RANGE_LEN` ids from `start`."""
        return Self(start, RANGE_LEN)

    def start(self) -> UInt32:
        """The first id."""
        return self._start

    def contains(self, id: UInt32) -> Bool:
        """Whether `id` is one of the ids."""
        return id >= self._start and id - self._start < self._count

    def overlaps(self, other: Self) -> Bool:
        """Whether the two runs share an id."""
        var mine = UInt64(self._start) + UInt64(self._count)
        var theirs = UInt64(other._start) + UInt64(other._count)
        return UInt64(self._start) < theirs and UInt64(other._start) < mine

    def __eq__(self, other: Self) -> Bool:
        return self._start == other._start and self._count == other._count


def _number(text: String) -> Optional[UInt32]:
    """`text` trimmed and read as a `u32`."""
    var n = parse_u64(rust_trim(text))
    if n and n.value() <= UInt64(UInt32.MAX):
        return Optional[UInt32](UInt32(n.value()))
    return None


def _owner_uid(passwd: String, user: String) -> Optional[String]:
    """The uid `passwd` gives the user `user` (a numeric entry in the
    subordinate id files names the user by it)."""
    for line in rust_lines(passwd):
        var fields = split_on(line, UInt8(ord(":")))
        if fields[0] == user and len(fields) > 2:
            return Optional[String](fields[2].copy())
    return None


def _is_owner(line: String, user: String, uid: Optional[String]) -> Bool:
    """Whether the line of a subordinate id file is the user's: it names the
    user or its uid."""
    var first = split_on(line, UInt8(ord(":")))[0]
    return first == user or (Bool(uid) and first == uid.value())


def _start_of(
    text: String, user: String, uid: Optional[String], file: StaticString, exact: Bool
) raises SubidError -> UInt32:
    """The first id of the first entry of `user` in `text`. With `exact` the
    user must have no other entry and the entry exactly `RANGE_LEN` ids."""
    var mine = List[String]()
    for line in rust_lines(text):
        if _is_owner(line, user, uid):
            mine.append(line.copy())
    var f = String(file)
    if len(mine) == 0:
        raise SubidError(SubidErrorKind.NO_ENTRY, f + " has no entry for " + user)
    var fields = split_on(mine[0], UInt8(ord(":")))
    var start = Optional[UInt32]()
    var count = Optional[UInt32]()
    if len(fields) == 3:
        start = _number(fields[1])
        count = _number(fields[2])
    if not start or not count:
        raise SubidError(SubidErrorKind.MALFORMED, f + ": the entry for " + user + " is not name:start:count")
    if count.value() < RANGE_LEN:
        raise SubidError(
            SubidErrorKind.TOO_SMALL,
            f + ": " + user + " has " + String(count.value()) + " ids, at least " + String(RANGE_LEN) + " are needed",
        )
    if exact and (len(mine) > 1 or count.value() != RANGE_LEN):
        raise SubidError(
            SubidErrorKind.NOT_EXACT,
            f
            + ": Docker maps the whole allocation of "
            + user
            + ", so "
            + user
            + " needs exactly one entry of exactly 65536 ids",
        )
    if start.value() == 0:
        raise SubidError(
            SubidErrorKind.IDENTITY,
            f + ": the range of " + user + " begins at 0, so a container id would be a host id",
        )
    if start.value() > UInt32.MAX - RANGE_LEN:
        raise SubidError(
            SubidErrorKind.PAST_THE_END,
            f + ": the range of " + user + " (from " + String(start.value()) + ") runs past the largest id",
        )
    return start.value()


def _other_overlap(text: String, user: String, uid: Optional[String], range: IdRange) -> Optional[UInt32]:
    """The first id of `range` that a line of `text` of a user other than
    `user` also allocates (lines that are not `name:start:count` allocate
    nothing)."""
    for line in rust_lines(text):
        if _is_owner(line, user, uid):
            continue
        var fields = split_on(line, UInt8(ord(":")))
        if len(fields) != 3:
            continue
        var start = _number(fields[1])
        var count = _number(fields[2])
        if start and count and IdRange(start.value(), count.value()).overlaps(range):
            return Optional[UInt32](max(start.value(), range.start()))
    return None


def _id_in(database: String, field: Int, range: IdRange) -> Optional[UInt32]:
    """An id of `range` in the colon-separated field number `field` of a line
    of `database`, if there is one. A line whose field is not a number (such
    as a `+` line) names no id."""
    for line in rust_lines(database):
        var fields = split_on(line, UInt8(ord(":")))
        if len(fields) > field:
            var id = _number(fields[field])
            if id and range.contains(id.value()):
                return id
    return None


def _overlap(user: String, file: StaticString, start: UInt32, database: StaticString, id: UInt32) -> SubidError:
    return SubidError(
        SubidErrorKind.OVERLAPS,
        String(file)
        + ": the range of "
        + user
        + " (from "
        + String(start)
        + ") holds the id "
        + String(id)
        + " of "
        + String(database)
        + ", so a container id would be that host id",
    )


def _text[F: FileReader](files: F, path: StaticString) raises SubidError -> String:
    try:
        return files.read(String(path))
    except e:
        raise SubidError(SubidErrorKind.UNREADABLE, "cannot read the id files: " + e.message)


@fieldwise_init
struct Mapping(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The host ids a job's ids 0 to 65535 are mapped onto: one range of uids
    and one of gids."""

    var _uid_start: UInt32
    var _gid_start: UInt32

    def uid(self) -> IdRange:
        """The host uids."""
        return IdRange.of_job(self._uid_start)

    def gid(self) -> IdRange:
        """The host gids."""
        return IdRange.of_job(self._gid_start)

    def __eq__(self, other: Self) -> Bool:
        return self._uid_start == other._uid_start and self._gid_start == other._gid_start

    @staticmethod
    def read[F: FileReader](user: String, files: F) raises SubidError -> Self:
        """The mapping of `user`, read from the four id files with `files`.
        Raises `SubidError` when a file cannot be read or the range is not
        one the agent accepts."""
        return Self._resolve(user, files, False)

    @staticmethod
    def read_exact[F: FileReader](user: String, files: F) raises SubidError -> Self:
        """`read` for Docker: the user must have exactly one entry in each
        file, of exactly `RANGE_LEN` ids. Docker's `userns-remap` maps
        container ids across the user's whole allocation, and the post-job
        checks watch only the first `RANGE_LEN` ids."""
        return Self._resolve(user, files, True)

    @staticmethod
    def _resolve[F: FileReader](user: String, files: F, exact: Bool) raises SubidError -> Self:
        var subuid = _text(files, SUBUID_FILE)
        var subgid = _text(files, SUBGID_FILE)
        var passwd = _text(files, PASSWD_FILE)
        var group = _text(files, GROUP_FILE)
        var uid = _owner_uid(passwd, user)
        var uid_start = _start_of(subuid, user, uid, SUBUID_FILE, exact)
        var gid_start = _start_of(subgid, user, uid, SUBGID_FILE, exact)
        var mapping = Self(uid_start, gid_start)
        var found = _other_overlap(subuid, user, uid, mapping.uid())
        if found:
            raise _overlap(user, SUBUID_FILE, uid_start, SUBUID_FILE, found.value())
        found = _other_overlap(subgid, user, uid, mapping.gid())
        if found:
            raise _overlap(user, SUBGID_FILE, gid_start, SUBGID_FILE, found.value())
        found = _id_in(passwd, 2, mapping.uid())
        if found:
            raise _overlap(user, SUBUID_FILE, uid_start, PASSWD_FILE, found.value())
        found = _id_in(passwd, 3, mapping.gid())
        if found:
            raise _overlap(user, SUBGID_FILE, gid_start, PASSWD_FILE, found.value())
        found = _id_in(group, 2, mapping.gid())
        if found:
            raise _overlap(user, SUBGID_FILE, gid_start, GROUP_FILE, found.value())
        return mapping

    def podman_args(self) -> List[String]:
        """The `--uidmap` and `--gidmap` arguments of Podman's `create`."""
        var out = List[String]()
        out.append("--uidmap")
        out.append("0:" + String(self._uid_start) + ":" + String(RANGE_LEN))
        out.append("--gidmap")
        out.append("0:" + String(self._gid_start) + ":" + String(RANGE_LEN))
        return out^

    def overlaps(self, other: Self) -> Bool:
        """Whether the two mappings share a uid or a gid."""
        return self.uid().overlaps(other.uid()) or self.gid().overlaps(other.gid())

    def claim_name(self) -> String:
        """The name of this mapping's claim: `<uid start>-<gid start>`."""
        return String(self._uid_start) + "-" + String(self._gid_start)


def _of_claim(name: String) -> Optional[Mapping]:
    """The mapping a claim name stands for."""
    var parts = split_on(name, UInt8(ord("-")))
    if len(parts) != 2:
        return None
    var uid = parse_u64(parts[0])
    var gid = parse_u64(parts[1])
    if uid and gid and uid.value() <= UInt64(UInt32.MAX) and gid.value() <= UInt64(UInt32.MAX):
        return Optional[Mapping](Mapping(UInt32(uid.value()), UInt32(gid.value())))
    return None


struct _Cell(Movable):
    """The mapping the runtime resolved, once it has."""

    var set: Bool
    var mapping: Mapping

    def __init__(out self):
        self.set = False
        self.mapping = Mapping(0, 0)


struct JobUsers(Copyable, Movable):
    """Who the job's processes are, as the post-job checks look for them: the
    one host uid of containers that run in the host's user namespace, or the
    uids of the range the runtime resolved when it opened (the cell is shared
    with the settings it came from and never read from the id files again)."""

    var _uid: UInt32
    var _mapped: Bool
    var _cell: ArcPointer[_Cell]

    def __init__(out self, uid: UInt32, mapped: Bool, cell: ArcPointer[_Cell]):
        self._uid = uid
        self._mapped = mapped
        self._cell = cell

    @staticmethod
    def of_uid(uid: UInt32) -> Self:
        """The one host uid `uid`."""
        return Self(uid, False, ArcPointer(_Cell()))

    @staticmethod
    def resolved(mapping: Mapping) -> Self:
        """The users of a mapped job whose range is `mapping`."""
        var cell = ArcPointer(_Cell())
        cell[].set = True
        cell[].mapping = mapping
        return Self(0, True, cell)

    @staticmethod
    def unresolved() -> Self:
        """The users of jobs mapped onto a range no runtime has resolved yet."""
        return Self(0, True, ArcPointer(_Cell()))

    def resolve(self, mapping: Mapping):
        """Records the mapping the runtime resolved; every copy of these users
        sees it."""
        self._cell[].set = True
        self._cell[].mapping = mapping

    def is_mapped(self) -> Bool:
        """Whether the jobs are mapped onto a subordinate range."""
        return self._mapped

    def range(self) raises SubidError -> IdRange:
        """The host uids of the job's processes. Raises `UNRESOLVED` for a
        mapped range that no runtime has resolved."""
        if not self._mapped:
            return IdRange.single(self._uid)
        if not self._cell[].set:
            raise SubidError(
                SubidErrorKind.UNRESOLVED, "the id range has not been resolved: the runtime did not open"
            )
        return self._cell[].mapping.uid()


def _claim_error(why: String) -> SubidError:
    return SubidError(SubidErrorKind.CLAIM, "cannot claim the id range: " + why)


def _make_dir(dir: String) raises SubidError:
    """Makes `dir` and the directories above it that are missing, `0700`."""
    var made = String()
    var parts = split_on(dir, UInt8(ord("/")))
    for i in range(len(parts)):
        if i > 0:
            made += "/"
        made += parts[i]
        if parts[i] != "":
            try:
                _ = mkdirat(at_cwd(), made, 0o700)
            except e:
                raise _claim_error(String(e))


def _stat(path: String) raises SubidError -> Optional[FileStat]:
    """The facts of `path`, a link described and not followed."""
    try:
        return lstat(path)
    except e:
        raise _claim_error(String(e))


def _open_regular(path: String, create: Bool) raises SubidError -> OwnedFd:
    """Opens the claim file at `path` (made when `create`), and requires that
    what was opened is the regular file the path names and not a link to
    something else."""
    var flags = OpenFlags.READ_ONLY
    if create:
        flags = OpenFlags.READ_WRITE | OpenFlags.CREATE
    var file: OwnedFd
    var opened: FileStat
    try:
        file = openat(at_cwd(), path, flags, 0o600)
        opened = fstat(file.raw())
    except e:
        raise _claim_error(String(e))
    var named = _stat(path)
    if (
        not named
        or named.value().kind != FileKind.REGULAR
        or named.value().inode != opened.inode
        or named.value().device != opened.device
    ):
        raise _claim_error(path + ": not a regular file (a link is not accepted)")
    return file^


def _held(file: OwnedFd) raises SubidError -> Bool:
    """Whether another open file holds the lock; the lock is taken when not."""
    try:
        return flock_try(file.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.HELD
    except e:
        raise _claim_error(String(e))


def _names(dir: String) raises SubidError -> List[String]:
    try:
        return listdir(dir)
    except e:
        raise _claim_error(String(e))


struct RangeClaim(Movable):
    """A host-wide claim of a `Mapping`, held for as long as the value lives.

    The claim is an exclusive lock (`flock`) on the file `<uid start>-<gid
    start>` in a directory every agent of the host uses (`CLAIM_DIR`). It is
    refused when that lock is held, and when the lock of another file there
    whose name stands for an overlapping mapping is held. A file whose lock is
    free belongs to an agent that has gone (the system drops a lock with its
    process) and is ignored."""

    var _held: OwnedFd

    def __init__(out self, var held: OwnedFd):
        self._held = held^

    @staticmethod
    def take(dir: String, mapping: Mapping) raises SubidError -> Self:
        """Claims `mapping` in `dir`, which is made (`0700`) when it is not
        there. Raises `CLAIMED` when another agent holds an overlapping
        mapping and `CLAIM` when the directory or a file in it cannot be
        used."""
        _make_dir(dir)
        var made = _stat(dir)
        if (
            not made
            or made.value().kind != FileKind.DIRECTORY
            or made.value().uid != geteuid()
            or (made.value().mode & 0o777) != 0o700
        ):
            raise _claim_error(dir + ": not a directory (not a link) of the agent's user with mode 0700")
        var name = mapping.claim_name()
        var held = _open_regular(dir + "/" + name, True)
        if _held(held):
            raise SubidError(
                SubidErrorKind.CLAIMED,
                "the id range " + name + " is claimed by another agent on this host (or its claim cannot be locked)",
            )
        for other in _names(dir):
            var theirs = _of_claim(other)
            if other == name or not theirs or not theirs.value().overlaps(mapping):
                continue
            var file = _open_regular(dir + "/" + other, False)
            if _held(file):
                raise SubidError(
                    SubidErrorKind.CLAIMED,
                    "the id range " + other + " is claimed by another agent on this host (or its claim cannot be"
                    " locked)",
                )
        return Self(held^)
