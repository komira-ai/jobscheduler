# =============================================================================
# profile.mojo: the Seatbelt profile of a policy: its text, its parameters and the command line that applies it.
#
# The port of crates/js-mac-pool/src/seatbelt/profile.rs; the documentation of its constants is the Rust crate's.
#
# What differs from the Rust crate:
#   - `BuildError` is one struct (the only case, `allow_without_grants`).
#   - `params()` is a `List[Param]`; `argv` takes the program and its arguments as `String`s and answers a
#     `List[String]` (Rust: `OsString`s).
#   - `Profile.render` is `Profile.for_policy` without the allow-grants check, named `render` here too; both are
#     public (Mojo has no crate-private visibility).
# =============================================================================

from .allow import allow_reads
from .apply import InitError, SandboxInit
from .net import Net
from .param import Param
from .policy import Policy, ReadModel

comptime SANDBOX_EXEC = "/usr/bin/sandbox-exec"
"""The program that applies a profile."""

comptime LINK_OPS = "file-link file-clone"
"""The two operations that give a file a second name or a copy without reading it through its own path: a hard link
and an APFS clone. A read deny matches paths, so every read-denied place also denies these two."""

comptime MOUNT_DENY = "(deny file-mount)"
"""Denied for every policy, emitted right before the process-info rules and after the network rules."""

comptime RESOLVER = '(allow network-outbound (literal "/private/var/run/mDNSResponder"))'
"""Name lookups: the resolver's socket by path. `mach-lookup` is not denied, so the resolver's Mach service needs no
rule."""


def _head() -> List[String]:
    """Lines before every grant: allow everything, then take away what a run gets back only narrowly."""
    var out = List[String]()
    out.append("(version 1)")
    out.append("(allow default)")
    out.append("(deny file-write*)")
    out.append("(deny job-creation)")
    out.append("(deny lsopen)")
    out.append("(deny user-preference-write)")
    return out^


def _process_info() -> List[String]:
    """Process visibility: these lines do not hide other users' processes; the user boundary does that work."""
    var out = List[String]()
    out.append("(deny process-info* (target others))")
    out.append("(allow process-info* (target self) (target same-sandbox))")
    return out^


def _off_rules() -> List[String]:
    """Only the system log by path, never the unix-socket class: a class-wide allow reaches the agent's own sockets."""
    var out = List[String]()
    out.append("(deny network*)")
    out.append('(allow network-outbound (literal "/private/var/run/syslog"))')
    return out^


def _loopback_rules() -> List[String]:
    """Any loopback connect, and listeners on loopback only."""
    var out = List[String]()
    out.append('(allow network-inbound (local ip "localhost:*"))')
    out.append('(allow network* (remote ip "localhost:*"))')
    return out^


def _unix_rules() -> List[String]:
    """Unix sockets below the run's own directory (the parameter `RUN`): binding one, accepting on it and connecting
    to one."""
    var out = List[String]()
    out.append('(allow network-bind (local unix-socket (subpath (param "RUN"))))')
    out.append('(allow network-inbound (local unix-socket (subpath (param "RUN"))))')
    out.append('(allow network-outbound (remote unix-socket (subpath (param "RUN"))))')
    return out^


def floor() -> List[String]:
    """The floor, emitted last and not removable: nothing in a policy reaches it. Denied services: registering a mach
    name, creating a POSIX shared memory object, creating a POSIX named semaphore under any name but `/mp-`, creating a
    launchd job, opening an application through Launch Services, the OS-owned protected stores, and what reaches an
    attached device (CoreDevice, `remoted`, the `usbmuxd` socket)."""
    var out = List[String]()
    out.append("(deny mach-register)")
    out.append("(deny ipc-posix-shm-write-create)")
    out.append("(deny ipc-posix-sem-create)")
    out.append('(allow ipc-posix-sem-create (ipc-posix-name-prefix "/mp-"))')
    out.append("(deny job-creation)")
    out.append("(deny lsopen)")
    out.append(
        '(deny file-read* file-write* (subpath "/private/var/protected/sfanalytics") (subpath'
        ' "/private/var/protected/trustd/private"))'
    )
    out.append('(deny mach-lookup (global-name-prefix "com.apple.CoreDevice."))')
    out.append('(deny mach-lookup (global-name-prefix "com.apple.remoted"))')
    out.append('(deny network-outbound (literal "/private/var/run/usbmuxd"))')
    return out^


struct BuildError(Copyable, Equatable, Movable, Writable):
    """Why a policy has no profile: it asks for the allow read model and has no grants (`Policy.allowing`), so no macOS
    version's base set; it is refused rather than run under the open model."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    @staticmethod
    def allow_without_grants() -> Self:
        """The allow-model policy was not given its grants."""
        return Self(_v=0)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the allow read model needs its grants (Policy::allowing)")


def _param(kind: String, name: String) -> String:
    return "(" + kind + ' (param "' + name + '"))'


def _push_all(mut lines: List[String], rules: List[String]):
    for i in range(len(rules)):
        lines.append(rules[i])


def _home_rules(policy: Policy, mut lines: List[String], mut params: List[Param]):
    var homes = policy.homes()
    if len(homes) == 0:
        return
    for i in range(len(homes)):
        params.append(Param("HM_" + String(i), homes[i].as_str()))
        lines.append("(deny file-read* " + '(subpath (param "HM_' + String(i) + '")))')
    params.append(Param("OWN", policy.own_home()))
    lines.append('(allow file-read* (subpath (param "OWN")))')
    lines.append('(allow file-read-metadata (path-ancestors (param "OWN")))')


def _home_link_rules(policy: Policy, mut lines: List[String]):
    var homes = policy.homes()
    if len(homes) == 0:
        return
    for i in range(len(homes)):
        lines.append("(deny " + LINK_OPS + ' (subpath (param "HM_' + String(i) + '")))')
    lines.append("(allow " + LINK_OPS + ' (subpath (param "OWN")))')


def _tree_rules(policy: Policy, mut lines: List[String], mut params: List[Param]):
    var found = policy.trees()
    if not found:
        return
    var trees = found.value().copy()
    params.append(Param("MOUNT", trees.root().as_str()))
    lines.append('(deny process-exec* (subpath (param "MOUNT")))')
    lines.append('(deny file-map-executable (subpath (param "MOUNT")))')
    lines.append('(deny file-read* (subpath (param "MOUNT")))')
    var list = trees.trees()
    for i in range(len(list)):
        var name = "MT_" + String(i)
        params.append(Param(name, list[i].as_str()))
        lines.append('(allow file-read* (subpath (param "' + name + '")))')
        lines.append('(allow file-read-metadata (path-ancestors (param "' + name + '")))')


def _mount_rules(policy: Policy, mut lines: List[String], mut params: List[Param]):
    var mounts = policy.mounts()
    for i in range(len(mounts)):
        var name = "GR_" + String(i)
        params.append(Param(name, mounts[i].path.as_str()))
        lines.append('(allow file-read* (subpath (param "' + name + '")))')
        lines.append('(allow file-read-metadata (path-ancestors (param "' + name + '")))')
        if mounts[i].write:
            lines.append('(allow file-write* (subpath (param "' + name + '")))')
        lines.append("(allow " + LINK_OPS + ' (subpath (param "' + name + '")))')
    for i in range(len(mounts)):
        if mounts[i].no_exec:
            var name = "GR_" + String(i)
            lines.append('(deny process-exec* (subpath (param "' + name + '")))')
            lines.append('(deny file-map-executable (subpath (param "' + name + '")))')


def _loopback_ports(ports: List[UInt16], mut lines: List[String]):
    """One rule for each distinct port, lowest first."""
    var set = List[UInt16]()
    for i in range(len(ports)):
        var at = len(set)
        var dup = False
        for k in range(len(set)):
            if set[k] == ports[i]:
                dup = True
                break
            if ports[i] < set[k]:
                at = k
                break
        if not dup:
            set.insert(at, ports[i])
    for i in range(len(set)):
        lines.append('(allow network* (remote ip "localhost:' + String(set[i]) + '"))')


def _net_rules(policy: Policy, mut lines: List[String]):
    var host_ports = List[UInt16]()
    var held = policy.host_ports()
    if held:
        host_ports = held.value().list()
    var net = policy.net()
    var level = net.level()
    if level == 5:
        return
    _push_all(lines, _off_rules())
    if level == 0:
        _loopback_ports(host_ports, lines)
    elif level == 1:
        var listed = net.ports().value().list()
        for i in range(len(host_ports)):
            listed.append(host_ports[i])
        _loopback_ports(listed, lines)
    else:
        _push_all(lines, _loopback_rules())
        if level >= 3:
            _push_all(lines, _unix_rules())
        if level == 4:
            var ports = net.ports().value().list()
            for i in range(len(ports)):
                lines.append('(allow network-outbound (remote tcp "*:' + String(ports[i]) + '"))')
            lines.append(RESOLVER)


def _local_mount_rules(policy: Policy, mut lines: List[String]):
    lines.append('(allow file-mount (subpath (param "RUN")))')
    lines.append('(deny file-mount (literal (param "RUN")))')
    for i in range(len(policy.read_denies())):
        lines.append('(deny file-mount (subpath (param "RD_' + String(i) + '")))')
    for i in range(len(policy.inputs())):
        lines.append('(deny file-mount (subpath (param "IN_' + String(i) + '")))')


struct Profile(Copyable, Equatable, Movable):
    """A profile and the `-D` parameters it refers to. Every path of the policy is a parameter, named by the builder and
    referenced as `(param "NAME")`; no path text is part of the profile."""

    var _text: String
    var _params: List[Param]

    def __init__(out self, *, _text: String, _params: List[Param]):
        self._text = _text
        self._params = _params.copy()

    @staticmethod
    def for_policy(policy: Policy) raises BuildError -> Self:
        """The profile of `policy`, in a fixed order: version and `(allow default)`; the write denies; the write
        grants (the run directory, the user's folder entry, `/dev/null` and `/dev/fd`); when the policy has homes roots,
        a read deny of each root, then a read grant of the run's own home and a metadata grant on it and its
        ancestors; under the allow model the read section; the trees on a mount; when the policy has homes roots, a
        deny of hard links and clones from each root and a grant of both in the run's own home; the read denies, each
        with a write deny and a hard-link and clone deny of the same path; the write protection of inputs; the mount
        grants, then the exec denies of the mounts that are `no_exec`; the network; a deny of unix-socket connect and
        bind under each read-denied path; the mount deny, and for a policy with local mounts the mount grant below the
        run directory followed by the mount denies at the run directory itself, at each read deny and at each input;
        process info; the floor. A later rule wins, so the floor beats everything before it.

        Raises `BuildError.allow_without_grants` for an allow-model policy that was not given its grants."""
        if policy.read_model() == ReadModel.Allow and not policy.allow():
            raise BuildError.allow_without_grants()
        return Self.render(policy)

    @staticmethod
    def render(policy: Policy) -> Self:
        """The profile of `policy`, which the caller has checked: a policy of the allow model has its grants."""
        var lines = List[String]()
        var params = List[Param]()
        _push_all(lines, _head())

        var grant = String('(allow file-write* (subpath (param "RUN"))')
        params.append(Param("RUN", policy.run().as_str()))
        var entry = policy.uid_entry()
        if entry:
            grant += ' (subpath (param "UENTRY"))'
            params.append(Param("UENTRY", entry.value().as_str()))
        grant += ' (literal "/dev/null") (subpath "/dev/fd"))'
        lines.append(grant)
        _home_rules(policy, lines, params)
        var allow = policy.allow()
        if allow:
            allow_reads(allow.value(), policy.uid_entry(), lines, params)
        _tree_rules(policy, lines, params)
        _home_link_rules(policy, lines)

        var denies = policy.read_denies()
        for i in range(len(denies)):
            var name = "RD_" + String(i)
            lines.append('(deny file-read* (subpath (param "' + name + '")))')
            lines.append('(deny file-write* (subpath (param "' + name + '")))')
            lines.append("(deny " + LINK_OPS + ' (subpath (param "' + name + '")))')
            params.append(Param(name, denies[i].as_str()))
        var inputs = policy.inputs()
        for i in range(len(inputs)):
            var name = "IN_" + String(i)
            lines.append('(deny file-write* (subpath (param "' + name + '")))')
            params.append(Param(name, inputs[i].as_str()))

        _mount_rules(policy, lines, params)

        _net_rules(policy, lines)
        for i in range(len(denies)):
            var name = "RD_" + String(i)
            lines.append('(deny network-outbound (remote unix-socket (subpath (param "' + name + '"))))')
            lines.append('(deny network-bind (local unix-socket (subpath (param "' + name + '"))))')
        lines.append(MOUNT_DENY)
        if policy.local_mounts():
            _local_mount_rules(policy, lines)
        _push_all(lines, _process_info())
        _push_all(lines, floor())

        var text = String()
        for i in range(len(lines)):
            text += lines[i]
            text += "\n"
        return Self(_text=text, _params=params)

    def text(self) -> String:
        """The profile text."""
        return self._text

    def params(self) -> List[Param]:
        """The `-D` parameters, in the order the text refers to them."""
        return self._params.copy()

    def sandbox_init(self) raises InitError -> SandboxInit:
        """The profile as the strings `sandbox_init_with_parameters` takes."""
        return SandboxInit.new(self._text, self._params)

    def argv(self, program: String, args: List[String]) -> List[String]:
        """The command line that runs `program` with `args` under this profile: `sandbox-exec`, each parameter as
        `-D NAME=VALUE`, `-p` and the text, then the program and its arguments."""
        var out = List[String]()
        out.append(SANDBOX_EXEC)
        for i in range(len(self._params)):
            out.append("-D")
            out.append(self._params[i].name + "=" + self._params[i].value)
        out.append("-p")
        out.append(self._text)
        out.append(program)
        for i in range(len(args)):
            out.append(args[i])
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text and self._params == other._params

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
