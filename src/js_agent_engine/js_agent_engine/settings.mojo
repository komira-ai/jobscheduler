# =============================================================================
# settings.mojo: the flags that configure containers, checked when the agent
# starts.
#
# The port of crates/js-agent/src/cli_runtime/settings.rs: `--container-bin`,
# `--container-user`, `--container-host`, `--container-pull`,
# `--container-tmp-size`, `--container-add-host`, `--actions-cgroup` and
# `--container-subuid`, and the user of every slot. Each setter checks its
# flag and raises `SettingsError` with the text of the flag.
#
# Not ported: `CrunPlan` and every `for_crun`/`with_*` builder of the crun
# runtime (step J17), and the CPU ceiling (`--cpu-ceiling`: the agent passes
# it to `limits_to_args`). A copy of the settings shares the cell the runtime
# resolves the mapped range into.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind

from js_agent_core.slots import SLOTS
from js_agent_host.text import parse_u64, split_on

from .subid import JobUsers, Mapping, RANGE_LEN

comptime DEFAULT_USER: StaticString = "1000:1000"
"""The base user and group of the slots when `--container-user` is not given:
the user of slot `k` is this plus `k`, for the uid and the gid."""

comptime DEFAULT_TMP_SIZE: StaticString = "64m"
"""The size of a container's `/tmp` when `--container-tmp-size` is not given."""

comptime CGROUP_ROOT: StaticString = "/sys/fs/cgroup"
"""Where the cgroup version 2 file system is mounted."""

comptime ADD_HOST_MAX: Int = 16
"""The most `--container-add-host` entries accepted."""

comptime _CGROUP_MAX = 256
comptime _DNS_NAME_MAX = 253
comptime _DNS_LABEL_MAX = 63
comptime _HOST_MAX = 256
comptime _HOST_SCHEME: StaticString = "unix:///"
comptime _DEFAULT_ID: UInt32 = 1000


struct SettingsError(Copyable, Movable, Writable):
    """Why a container flag is wrong. The text names the flag."""

    var message: String
    """The text, Rust's."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


@fieldwise_init
struct UidGid(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A user id and a group id."""

    var uid: UInt32
    """The user id."""
    var gid: UInt32
    """The group id."""

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid and self.gid == other.gid


struct Pull(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """When a container's image is pulled."""

    var _v: Int

    comptime NEVER = Pull(0)
    """Never: the image must be on the host already."""
    comptime MISSING = Pull(1)
    """When the host does not have the image yet."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def as_str(self) -> StaticString:
        """The value of the engine's `--pull`."""
        if self._v == 0:
            return "never"
        return "missing"


struct Flags(Copyable, Movable):
    """The container flags as the command line gave them, before they are
    checked."""

    var bin: Optional[String]
    """`--container-bin`."""
    var user: Optional[String]
    """`--container-user`."""
    var host: Optional[String]
    """`--container-host`."""
    var pull: Optional[String]
    """`--container-pull`."""
    var tmp_size: Optional[String]
    """`--container-tmp-size`."""
    var add_hosts: List[String]
    """`--container-add-host`, each `<name>:<ip>`."""
    var actions_cgroup: Optional[String]
    """`--actions-cgroup`."""
    var subuid: Optional[String]
    """`--container-subuid`."""

    def __init__(out self):
        """No flag given."""
        self.bin = None
        self.user = None
        self.host = None
        self.pull = None
        self.tmp_size = None
        self.add_hosts = List[String]()
        self.actions_cgroup = None
        self.subuid = None


def _is_executable_file(path: String) -> Bool:
    """Whether `path`, links followed, is a regular file with an execute bit."""
    try:
        var fd = openat(at_cwd(), path, OpenFlags.PATH)
        var seen = fstat(fd.raw())
        _ = fd^
        return seen.kind == FileKind.REGULAR and (seen.mode & 0o111) != 0
    except:
        return False


def _non_root(text: String) raises SettingsError -> UidGid:
    """`<uid>:<gid>` of numbers above zero."""
    var parts = split_on(text, UInt8(ord(":")))
    if len(parts) == 2:
        var uid = parse_u64(parts[0])
        var gid = parse_u64(parts[1])
        if uid and gid and uid.value() > 0 and gid.value() > 0:
            if uid.value() <= UInt64(UInt32.MAX) and gid.value() <= UInt64(UInt32.MAX):
                return UidGid(UInt32(uid.value()), UInt32(gid.value()))
    raise SettingsError("--container-user: not <uid>:<gid> of a user that is not root")


def _is_graphic(byte: UInt8) -> Bool:
    return byte > 32 and byte < 127


def _engine_host(text: String) raises SettingsError -> String:
    """`text` when it is a socket on this machine as the engine's client takes
    it: printable ASCII without a space, `unix:///` and something after it."""
    var shaped = text.byte_length() <= _HOST_MAX and text.startswith(_HOST_SCHEME) and text.byte_length() > _HOST_SCHEME.byte_length()
    for byte in text.as_bytes():
        if not _is_graphic(byte):
            shaped = False
    if not shaped:
        raise SettingsError(
            "--container-host: only a unix:///<path> socket on this host is accepted: the post-job checks read"
            " this host, and a job on another one would pass them all"
        )
    return text.copy()


def _tmp_size(text: String) raises SettingsError -> String:
    """`text` when it is a size the tmpfs option takes: one to nine digits,
    the first not zero, and `k`, `m` or `g`."""
    var digits = String()
    if text.endswith("k") or text.endswith("m") or text.endswith("g"):
        digits = String(text[byte = 0 : text.byte_length() - 1])
    var shaped = digits.byte_length() >= 1 and digits.byte_length() <= 9 and not digits.startswith("0")
    for byte in digits.as_bytes():
        if byte < 48 or byte > 57:
            shaped = False
    if not shaped:
        raise SettingsError("--container-tmp-size: not a size such as 64m")
    return text.copy()


def _hex_value(byte: UInt8) -> Int:
    if byte >= 48 and byte <= 57:
        return Int(byte) - 48
    if byte >= 97 and byte <= 102:
        return Int(byte) - 87
    if byte >= 65 and byte <= 70:
        return Int(byte) - 55
    return -1


def _groups(text: String) -> Optional[List[Int]]:
    """The 16-bit groups of a colon-separated run of hexadecimal groups of one
    to four digits; none when a group is not one. An empty text has none."""
    var out = List[Int]()
    if text == "":
        return Optional[List[Int]](out^)
    for part in split_on(text, UInt8(ord(":"))):
        var value = 0
        var bytes = part.as_bytes()
        if len(bytes) < 1 or len(bytes) > 4:
            return None
        for byte in bytes:
            var digit = _hex_value(byte)
            if digit < 0:
                return None
            value = value * 16 + digit
        out.append(value)
    return Optional[List[Int]](out^)


def _hex_text(value: Int) -> String:
    """`value` in lower-case hexadecimal, no leading zeros."""
    var digits = String("0123456789abcdef")
    var out = String()
    var rest = value
    while rest > 0:
        var joined = String(digits[byte = rest % 16 : rest % 16 + 1]) + out
        out = joined^
        rest //= 16
    if out == "":
        return "0"
    return out^


def _ipv4(text: String) -> Optional[String]:
    """The address of a dotted quad (no leading zeros), written back as is."""
    var parts = split_on(text, UInt8(ord(".")))
    if len(parts) != 4:
        return None
    for part in parts:
        var n = parse_u64(part)
        if not n or n.value() > 255 or part.startswith("+") or (part.byte_length() > 1 and part.startswith("0")):
            return None
    return Optional[String](text.copy())


def _ipv6(text: String) -> Optional[String]:
    """The address of an IPv6 literal (no embedded IPv4), written back in its
    canonical form: lower-case hex without leading zeros and the first
    longest run of two or more zero groups as `::`."""
    var halves = text.split("::")
    if len(halves) > 2:
        return None
    var head = _groups(String(halves[0]))
    var tail = Optional[List[Int]](List[Int]())
    if len(halves) == 2:
        tail = _groups(String(halves[1]))
    if not head or not tail:
        return None
    var groups = head.value().copy()
    var room = len(groups) + len(tail.value())
    if len(halves) == 2 and room > 7:
        return None
    if len(halves) == 1 and room != 8:
        return None
    if len(halves) == 2:
        for _ in range(8 - room):
            groups.append(0)
        groups.extend(tail.value().copy())
    var best = 0
    var best_at = -1
    var i = 0
    while i < 8:
        var j = i
        while j < 8 and groups[j] == 0:
            j += 1
        if j - i > best and j - i > 1:
            best = j - i
            best_at = i
        i = max(j, i + 1)
    var out = String()
    i = 0
    while i < 8:
        if i == best_at:
            out += "::"
            i += best
            continue
        if i > 0 and i != best_at + best:
            out += ":"
        out += _hex_text(groups[i])
        i += 1
    return Optional[String](out^)


def _add_host(text: String) raises SettingsError -> String:
    """`<name>:<ip>` with a DNS name (labels of letters, digits and inner
    hyphens) and an IPv4 or IPv6 address; the name is lower-cased and the
    address written back in its canonical form. `host-gateway` is refused
    because it is not an address."""
    var refused = SettingsError(
        "--container-add-host: not <dns-name>:<ip> (an IPv4 or IPv6 address), or a name given twice"
    )
    var at = text.find(":").or_else(-1)
    if at < 0:
        raise refused^
    var name = String(text[byte=0:at])
    var rest = String(text[byte = at + 1 :])
    var ip = _ipv4(rest)
    if not ip:
        ip = _ipv6(rest)
    var sound = name.byte_length() <= _DNS_NAME_MAX and name.lower() != "host-gateway"
    for label in split_on(name, UInt8(ord("."))):
        var bytes = label.as_bytes()
        sound = sound and len(bytes) >= 1 and len(bytes) <= _DNS_LABEL_MAX
        sound = sound and not label.startswith("-") and not label.endswith("-")
        for byte in bytes:
            sound = sound and (byte == 45 or (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
    if not ip or not sound:
        raise refused^
    return name.lower() + ":" + ip.value()


@fieldwise_init
struct _Cgroup(Copyable, Movable):
    """The checked `--actions-cgroup`: the directory, and the
    `--cgroup-parent` that puts a container in it."""

    var dir: String
    var parent: String


def _actions_cgroup(path: String) raises SettingsError -> _Cgroup:
    """`path` when it is a control group directory the agent will use:
    strictly below `CGROUP_ROOT`, with components of letters, digits and
    `. _ - @` only (no `..`, no empty component, none that starts with `-`)."""
    var prefix = String(CGROUP_ROOT) + "/"
    var shaped = path.byte_length() <= _CGROUP_MAX and path.startswith(prefix)
    var below = String()
    if shaped:
        below = String(path[byte = prefix.byte_length() :])
        for part in split_on(below, UInt8(ord("/"))):
            shaped = shaped and part != "" and part != "." and part != ".." and not part.startswith("-")
            for byte in part.as_bytes():
                shaped = shaped and (
                    (byte >= 48 and byte <= 57)
                    or (byte >= 65 and byte <= 90)
                    or (byte >= 97 and byte <= 122)
                    or byte == 46
                    or byte == 95
                    or byte == 45
                    or byte == 64
                )
    if not shaped:
        raise SettingsError(
            "--actions-cgroup: not an absolute path of letters, digits, '.', '_', '-' and '@' components below"
            " /sys/fs/cgroup"
        )
    var parent = "/" + below
    if "/" not in below and below.endswith(".slice"):
        parent = below
    return _Cgroup(path.copy(), parent^)


struct Settings(Copyable, Movable):
    """The checked container flags: where the runtime is, which user jobs run
    as, which engine host the agent talks to, when images are pulled and how
    big `/tmp` is. The network is not a setting: every container of the
    engines gets none."""

    var _bin: String
    var _user: String
    var _ids: UidGid
    var _host: Optional[String]
    var _pull: Pull
    var _tmp_size: String
    var _add_hosts: List[String]
    var _actions: Optional[_Cgroup]
    var _subuid: Optional[String]
    var _users: JobUsers
    var _chown: Optional[UidGid]

    def __init__(out self, var bin: String, ids: UidGid):
        self._bin = bin^
        self._user = String(ids.uid) + ":" + String(ids.gid)
        self._ids = ids
        self._host = None
        self._pull = Pull.NEVER
        self._tmp_size = String(DEFAULT_TMP_SIZE)
        self._add_hosts = List[String]()
        self._actions = None
        self._subuid = None
        self._users = JobUsers.of_uid(ids.uid)
        self._chown = None

    @staticmethod
    def from_flags(
        flags: Flags, agent_uid: UInt32, agent_gid: UInt32
    ) raises SettingsError -> Optional[Self]:
        """Checks the flags. No `--container-bin` means containers are not
        enabled, and then no other container flag may be given. The agent's
        own ids are for `with_agent`."""
        if not flags.bin:
            var given = (
                Bool(flags.user)
                or Bool(flags.host)
                or Bool(flags.pull)
                or Bool(flags.tmp_size)
                or Bool(flags.subuid)
                or len(flags.add_hosts) > 0
                or Bool(flags.actions_cgroup)
            )
            if given:
                raise SettingsError("the container flags need --container-bin")
            return None
        var set = Self.new(flags.bin.value(), flags.user)
        set = set.with_host(flags.host)
        set = set.with_pull(flags.pull)
        set = set.with_tmp_size(flags.tmp_size)
        set = set.with_add_hosts(flags.add_hosts)
        set = set.with_actions_cgroup(flags.actions_cgroup)
        if not flags.subuid:
            raise SettingsError(
                "--container-subuid: required with --container-bin: every job runs in a user namespace mapped onto"
                " that user's subordinate ids"
            )
        set = set.with_subuid(flags.subuid.value())
        return Optional[Self](set.with_agent(agent_uid, agent_gid))

    @staticmethod
    def new(bin: String, user: Optional[String]) raises SettingsError -> Self:
        """Checks `bin` (an absolute path to an executable file) and the
        optional `user`. The other settings take their defaults."""
        if not bin.startswith("/"):
            raise SettingsError("--container-bin: not an absolute UTF-8 path")
        if not _is_executable_file(bin):
            raise SettingsError("--container-bin: not an executable file")
        var ids = UidGid(_DEFAULT_ID, _DEFAULT_ID)
        if user:
            ids = _non_root(user.value())
        return Self(bin.copy(), ids)

    def with_host(self, host: Optional[String]) raises SettingsError -> Self:
        """The engine host the runtime is told to use, when one is given."""
        var out = self.copy()
        if host:
            out._host = Optional[String](_engine_host(host.value()))
        return out^

    def with_pull(self, pull: Optional[String]) raises SettingsError -> Self:
        """The pull policy, when one is given: `never` or `missing`."""
        var out = self.copy()
        if pull:
            if pull.value() == "never":
                out._pull = Pull.NEVER
            elif pull.value() == "missing":
                out._pull = Pull.MISSING
            else:
                raise SettingsError("--container-pull: not never or missing")
        return out^

    def with_tmp_size(self, size: Optional[String]) raises SettingsError -> Self:
        """The size of `/tmp`, when one is given."""
        var out = self.copy()
        if size:
            out._tmp_size = _tmp_size(size.value())
        return out^

    def with_add_hosts(self, entries: List[String]) raises SettingsError -> Self:
        """The static name-to-address entries every container gets
        (`--add-host`), each `<name>:<ip>`: at most `ADD_HOST_MAX`, each a DNS
        name and an address, no name twice."""
        if len(entries) > ADD_HOST_MAX:
            raise SettingsError("--container-add-host: at most 16 entries")
        var out = self.copy()
        out._add_hosts = List[String]()
        for entry in entries:
            var checked = _add_host(entry)
            var name = String(checked[byte = 0 : checked.find(":").or_else(-1)])
            for kept in out._add_hosts:
                if String(kept[byte = 0 : kept.find(":").or_else(-1)]) == name:
                    raise SettingsError(
                        "--container-add-host: not <dns-name>:<ip> (an IPv4 or IPv6 address), or a name given"
                        " twice"
                    )
            out._add_hosts.append(checked^)
        return out^

    def with_actions_cgroup(self, dir: Optional[String]) raises SettingsError -> Self:
        """The control group that holds the containers, when one is given. It
        is checked as text only."""
        var out = self.copy()
        if dir:
            out._actions = Optional[_Cgroup](_actions_cgroup(dir.value()))
        return out^

    def with_subuid(self, user: String) raises SettingsError -> Self:
        """Runs every job in a user namespace mapped onto the subordinate ids
        of `user` (`--container-subuid`). The range itself is read when the
        runtime opens."""
        var named = user.byte_length() > 0
        for byte in user.as_bytes():
            if not _is_graphic(byte) or byte == 58:
                named = False
        if not named:
            raise SettingsError("--container-subuid: not a user name")
        var room = RANGE_LEN - SLOTS
        if self._ids.uid > room or self._ids.gid > room:
            raise SettingsError(
                "--container-user: the uid and the gid are the first slot's ids, and each of the "
                + String(SLOTS)
                + " slots takes the next ids, so both must be at most "
                + String(room)
                + " to stay below "
                + String(RANGE_LEN)
                + ", the ids of a job's user namespace"
            )
        var out = self.copy()
        out._subuid = Optional[String](user.copy())
        out._users = JobUsers.unresolved()
        return out^

    def with_agent(self, uid: UInt32, gid: UInt32) raises SettingsError -> Self:
        """Settles who owns the run's scratch directory. An agent that runs
        as root hands the directory to the container's user when it starts a
        job; any other agent cannot give a file away, so the container's user
        must be the agent's own."""
        var out = self.copy()
        if uid == 0:
            out._chown = Optional[UidGid](self._ids)
        elif UidGid(uid, gid) == self._ids:
            out._chown = None
        else:
            raise SettingsError(
                "--container-user: must be "
                + String(uid)
                + ":"
                + String(gid)
                + " (the agent's own uid:gid) unless the agent runs as root"
            )
        return out^

    def bin(self) -> String:
        """The runtime's absolute path."""
        return self._bin.copy()

    def user(self) -> String:
        """The `<uid>:<gid>` of the first slot, the base of
        `--container-user`."""
        return self._user.copy()

    def slot_ids(self, slot: UInt32) -> UidGid:
        """The container ids of slot `slot`: the base ids plus the slot
        number, so the ids of two slots never meet."""
        var most = UInt64(UInt32.MAX)
        return UidGid(
            UInt32(min(UInt64(self._ids.uid) + UInt64(slot), most)),
            UInt32(min(UInt64(self._ids.gid) + UInt64(slot), most)),
        )

    def slot_user(self, slot: UInt32) -> String:
        """The `<uid>:<gid>` containers of slot `slot` run as."""
        var ids = self.slot_ids(slot)
        return String(ids.uid) + ":" + String(ids.gid)

    def uid(self) -> JobUsers:
        """Who the processes of the containers are on the host: the range the
        runtime resolved from `--container-subuid` when it opened, or the one
        uid of the first slot."""
        return self._users.copy()

    def resolve(self, mapping: Mapping):
        """Records the mapping the runtime resolved; the settings and their
        copies share it."""
        self._users.resolve(mapping)

    def subuid(self) -> Optional[String]:
        """The user whose subordinate ids the jobs are mapped onto, if the
        settings map them."""
        return self._subuid.copy()

    def host(self) -> Optional[String]:
        """The engine host (`unix:///<path>`) the runtime is told to use."""
        return self._host.copy()

    def pull(self) -> Pull:
        """When images are pulled."""
        return self._pull

    def tmp_size(self) -> String:
        """The size limit of the containers' `/tmp`, as the tmpfs option takes
        it."""
        return self._tmp_size.copy()

    def add_hosts(self) -> List[String]:
        """The `<name>:<ip>` entries of `--container-add-host`, names
        lower-cased."""
        return self._add_hosts.copy()

    def actions_cgroup(self) -> Optional[String]:
        """The control group directory that holds the containers
        (`--actions-cgroup`), when one is given."""
        if self._actions:
            return Optional[String](self._actions.value().dir.copy())
        return None

    def cgroup_parent(self) -> Optional[String]:
        """The value of `--cgroup-parent` that puts a container in the actions
        control group: the slice name when the path is one slice directly
        below `/sys/fs/cgroup`, the path below it with a leading `/`
        otherwise. None without `--actions-cgroup`."""
        if self._actions:
            return Optional[String](self._actions.value().parent.copy())
        return None

    def chown_scratch(self) -> Optional[UidGid]:
        """Whether, and with which base ids, the scratch directory of a run is
        given before its container is created: set when the agent runs as
        root, none when the container's user is the agent's own."""
        return self._chown
