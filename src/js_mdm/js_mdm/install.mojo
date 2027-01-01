# =============================================================================
# install.mojo: `js-mdm install`: NanoHUB, the SCEP server, NanoDEP and the HTTPS proxy as capped system services, as
# root.
#
# The port of crates/js-mdm/src/install.rs. It checks the host first, read only, and refuses before anything changes:
# the effective uid is not 0 (the plan reads root-only files, so a dry run needs root too); `MDM_STATE`, `MDM_ETC` or
# `MDM_BIN` is a symbolic link; no interface carries `MDM_BIND`; a port it uses is held by another process (one held by
# the kit's own active unit is a rerun); an archive in `--bin-dir` is missing or its sha256 is not its pin; a secret file
# is not mode 0600 or not root's.
#
# The plan has each of these only when the host differs:
# 1. the user `MDM_USER` (a system user and group of its name, no login);
# 2. `MDM_STATE` and its subdirectories, `MDM_USER`'s, 0700; `MDM_ETC`, root and `MDM_USER`'s group, 0750; `MDM_BIN`,
#    root's, 0755;
# 3. each binary unpacked from its checked archive into `MDM_BIN`, root's, 0755, the one it replaces kept as
#    `<name>.previous`;
# 4. the secrets, each made once from 32 random bytes as hex and never printed: `NANOHUB_API_KEY` (`nanohub.env`),
#    `NANODEP_API` (`nanodep.env`) and `SCEP_CHALLENGE_PASSWORD` (`scep.env`), in 0600 root files under `MDM_ETC`;
# 5. the SCEP CA (`scepserver ca -init`, as `MDM_USER`), unless `ca.pem` is there: an existing CA is kept, since
#    replacing it re-enrolls every Mac;
# 6. the slice and the service units under `/etc/systemd/system` (root's, 0644) and the Caddyfile (root and `MDM_USER`'s
#    group, 0640), exactly as `js_mdm_core` renders them;
# 7. `daemon-reload` when a unit changed; the SCEP server, NanoHUB and depserver enabled, and restarted when their unit,
#    the slice, their binary or their secret changed, else started when not active; the proxy likewise, but only once the
#    TLS certificate is there; depsyncer is left alone (it is enabled once an Apple token exists).
#
# `--uninstall` stops and disables every unit of the kit that is installed and moves the unit files to
# `MDM_STATE/removed/<unix seconds>/` (a 0700 directory of `MDM_USER`'s). The state (database, SCEP CA, DEP token, TLS key
# and certificate), the secrets, the binaries and the user stay.
# =============================================================================

from crypto import hex_lower
from js_host_step import Account, Cmd, Host, HostErrorKind, Kind, Mode, Plan, Planner, SYSTEMCTL, UnitVerb
from js_mdm_core import CADDYFILE_NAME, MdmConfig, Pins, Rendered, UnitNames, render, scep_ca_init_args

from ._host import (
    checked,
    execute_plan,
    plan_absent,
    plan_dir,
    plan_file,
    plan_service,
    plan_user,
    read_of,
    run_of,
    say,
    stat_of,
)
from ._text import contains, sha_hex, words
from .archive import member
from .env import Download, Env, Output, RandomSource, text_bytes
from .error import MdmError
from .secret import secret_check_mode, secret_has_value, secret_holds_other_lines

comptime UNITS_DIR: String = "/etc/systemd/system"
"""Where systemd reads local units from."""
comptime SS_PATH: String = "/usr/bin/ss"
"""The socket lister."""
comptime _IP: String = "/usr/bin/ip"


struct Install(Copyable, Movable):
    """What `install` was asked for."""

    var config: MdmConfig
    """The settings."""
    var bin_dir: String
    """Where `fetch` put the archives."""
    var max_archive: Int
    """The largest archive read, in bytes."""

    def __init__(out self, var config: MdmConfig, bin_dir: String, max_archive: Int):
        """A request to install `config` from the archives in `bin_dir`, none larger than `max_archive` bytes."""
        self.config = config^
        self.bin_dir = bin_dir
        self.max_archive = max_archive


struct _Binary(Copyable, Movable):
    """A binary unpacked from a checked archive: the name it is installed under and its bytes."""

    var name: String
    var bytes: List[UInt8]

    def __init__(out self, name: String, var bytes: List[UInt8]):
        self.name = name
        self.bytes = bytes^


def _secret_files() -> List[String]:
    """The secret files `install` makes, under `MDM_ETC`."""
    return ["nanohub.env", "nanodep.env", "scep.env"]


def _secret_keys() -> List[String]:
    """The key each of `_secret_files` holds."""
    return ["NANOHUB_API_KEY", "NANODEP_API", "SCEP_CHALLENGE_PASSWORD"]


def _state_dirs() -> List[String]:
    """The subdirectories of `MDM_STATE`."""
    return ["nanohub", "scep", "scep/depot", "dep", "lego", "caddy", "www"]


def install_run[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], a: Install, pins: Pins, mode: Mode, mut out: O) raises MdmError:
    """`plan`, then print or carry the plan out."""
    var p = plan(env, a, pins, out)
    execute_plan(p, mode, env.host, out)


def install_run_uninstall[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], c: MdmConfig, mode: Mode, mut out: O) raises MdmError:
    """`plan_uninstall`, then print or carry the plan out."""
    var p = plan_uninstall(env, c, out)
    execute_plan(p, mode, env.host, out)


def _root_only[H: Host & Deinitable](host: H, verb: String) raises MdmError:
    """Refuse `verb` unless the effective user is root."""
    if host.euid() != 0:
        raise MdmError.needs_root(verb, host.euid())


def plan[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], a: Install, pins: Pins, mut out: O) raises MdmError -> Plan:
    """Check the host, then plan the user, directories, binaries, secrets, CA, units and services."""
    ref c = a.config
    _preflight(env.host, c, out)
    var binaries = _binaries(env.host, a.bin_dir, pins, a.max_archive)
    say(out, "archives: every one matches its pin")

    var state = c.state.as_str()
    var etc = c.etc.as_str()
    var bin = c.bin.as_str()
    var root = Account.root()
    var mine = Account(c.user, c.user)
    var etc_owner = Account("root", c.user)
    var p = Planner()
    _ = plan_user(p, env.host, c.user, state)
    _ = plan_dir(p, env.host, state, 0o700, mine)
    var subdirs = _state_dirs()
    for i in range(len(subdirs)):
        _ = plan_dir(p, env.host, state + "/" + subdirs[i], 0o700, mine)
    _ = plan_dir(p, env.host, etc, 0o750, etc_owner)
    _ = plan_dir(p, env.host, bin, 0o755, root)

    var changed = List[String]()
    for i in range(len(binaries)):
        var path = bin + "/" + binaries[i].name
        # The binary a new one replaces is kept beside it.
        var old = read_of(env.host, path)
        if old and old.value() != binaries[i].bytes:
            _ = plan_file(p, env.host, path + ".previous", 0o755, root, old.value())
        if plan_file(p, env.host, path, 0o755, root, binaries[i].bytes):
            changed.append(binaries[i].name)
    var files = _secret_files()
    var keys = _secret_keys()
    for i in range(len(files)):
        if _secret_file(env, p, etc + "/" + files[i], keys[i], out):
            changed.append(files[i])
    var ca = state + "/scep/depot/ca.pem"
    if stat_of(env.host, ca):
        say(out, "SCEP CA: kept (" + ca + ")")
    else:
        var init = Cmd(bin + "/scepserver").add_args(scep_ca_init_args(c))
        p.run(init.as_user(c.user))

    var rendered: Rendered
    try:
        rendered = render(c)
    except e:
        raise MdmError.template(e)
    var units_changed = False
    for i in range(len(rendered.units)):
        var path = UNITS_DIR + "/" + rendered.units[i].name
        if plan_file(p, env.host, path, 0o644, root, text_bytes(rendered.units[i].text)):
            units_changed = True
            changed.append(rendered.units[i].name)
    var caddyfile = etc + "/" + CADDYFILE_NAME
    if plan_file(p, env.host, caddyfile, 0o640, etc_owner, text_bytes(rendered.caddyfile)):
        changed.append(CADDYFILE_NAME)

    if units_changed:
        p.unit(UnitVerb.DAEMON_RELOAD, List[String]())
    var n = UnitNames.new(c)
    var units: List[String] = [n.scep, n.nanohub, n.depserver]
    var binary_names: List[String] = ["scepserver", "nanohub", "depserver"]
    var env_files: List[String] = ["scep.env", "nanohub.env", "nanodep.env"]
    for i in range(3):
        var again = (
            contains(changed, n.slice)
            or contains(changed, units[i])
            or contains(changed, binary_names[i])
            or contains(changed, env_files[i])
        )
        _ = plan_service(p, env.host, units[i], again)
    var cert = state + "/lego/certificates/" + c.dns_name + ".crt"
    if stat_of(env.host, cert):
        var again = (
            contains(changed, n.slice)
            or contains(changed, n.proxy)
            or contains(changed, "caddy")
            or contains(changed, CADDYFILE_NAME)
        )
        _ = plan_service(p, env.host, n.proxy, again)
    else:
        say(out, "proxy: not started; it waits for the TLS certificate " + cert)
    return p.finish()


def _carries(addrs: String, bind: String) -> Bool:
    """Whether `ip -o -4 addr show` output has an `inet <addr>/<bits>` of `bind`: one interface per line."""
    var lines = addrs.split("\n")
    for i in range(len(lines)):
        var ws = words(String(lines[i]))
        for j in range(len(ws)):
            if ws[j] == "inet":
                if j + 1 < len(ws):
                    var addr = ws[j + 1]
                    var slash = addr.find("/").or_else(-1)
                    if slash >= 0:
                        var bare = String(addr[byte=0:slash])
                        addr = bare
                    if addr == bind:
                        return True
                break
    return False


def _holds(listening: String, port: Int) -> Bool:
    """Whether `ss -Hltn` output has a listener whose local address ends in `:<port>`."""
    var tail = ":" + String(port)
    var lines = listening.split("\n")
    for i in range(len(lines)):
        var ws = words(String(lines[i]))
        if len(ws) > 3 and ws[3].endswith(tail):
            return True
    return False


def _preflight[H: Host & Deinitable, O: Output](mut host: H, c: MdmConfig, mut out: O) raises MdmError:
    """The host checks, read only."""
    _root_only(host, "install")
    var paths = [c.state.as_str(), c.etc.as_str(), c.bin.as_str()]
    for i in range(len(paths)):
        var meta = stat_of(host, paths[i])
        if meta and meta.value().kind == Kind.OTHER:
            raise MdmError.is_link(paths[i])
    # `ip -o -4 addr show`: `<n>: <if>    inet <addr>/<bits> brd ...`, one per line.
    var addrs = checked(host, Cmd(_IP).add_args(["-o", "-4", "addr", "show"]))
    var bind = String(c.bind)
    if not _carries(addrs, bind):
        raise MdmError.not_carried(bind)
    # `ss -Hltn`: `<state> <recv-q> <send-q> <local address:port> <peer>`.
    var listening = checked(host, Cmd(SS_PATH).arg("-Hltn"))
    var n = UnitNames.new(c)
    var ports = [Int(c.nanohub_port), Int(c.scep_port), Int(c.dep_port), 443]
    var units = [n.nanohub, n.scep, n.depserver, n.proxy]
    for i in range(len(ports)):
        if _holds(listening, ports[i]):
            var active = run_of(host, Cmd(SYSTEMCTL).arg("is-active").arg(units[i]))
            if active.code != 0:
                raise MdmError.port_held(ports[i])
            say(out, "port " + String(ports[i]) + ": held by " + units[i] + " (a rerun)")


def _binaries[H: Host & Deinitable](host: H, dir: String, pins: Pins, max: Int) raises MdmError -> List[_Binary]:
    """Every pinned archive in `dir` checked against its pin, and the binaries unpacked from them."""
    var out = List[_Binary]()
    var all = pins.all()
    for i in range(len(all)):
        var pin = all[i].copy()
        var path = dir + "/" + pin.archive()
        # One bounded read of one open file: a name swapped for a link cannot get past the cap.
        var read: Optional[List[UInt8]]
        try:
            read = host.read_limited(path, max)
        except e:
            if e.kind == HostErrorKind.FILE_TOO_LARGE:
                raise MdmError.archive_too_big(path, max)
            raise MdmError.io(e)
        if not read:
            raise MdmError.no_archive(path)
        var bytes = read.take()
        var got = sha_hex(bytes)
        if got != pin.sha256_hex():
            raise MdmError.archive_differs(path, got, pin.sha256_hex())
        var members = pin.members()
        for j in range(len(members)):
            try:
                out.append(_Binary(members[j].installed, member(pin.archive(), pin.packing, bytes, members[j].path)))
            except e:
                raise MdmError.archive(e)
    return out^


def _secret_file[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], mut p: Planner, path: String, key: String, mut out: O) raises MdmError -> Bool:
    """Plan the secret file `path` holding `key`, unless it holds a value already (then it must be root's, 0600);
    whether one is made. The value is never printed."""
    var existing = read_of(env.host, path)
    var held = List[UInt8]()
    if existing:
        held = existing.take()
    if secret_has_value(held, key):
        var mode = 0
        var uid = 0
        var meta = stat_of(env.host, path)
        if meta:
            mode = meta.value().mode
            uid = meta.value().uid
        secret_check_mode(path, mode, uid)
        say(out, "secret " + key + ": kept (" + path + ")")
        return False
    # A file with the key empty is made again; one that holds anything else would lose it.
    if secret_holds_other_lines(held, key):
        raise MdmError.secret_other(path, key)
    var value = List[UInt8](length=32, fill=UInt8(0))
    try:
        env.random.fill(value)
    except e:
        raise MdmError.io(e)
    var line = key + "=" + hex_lower(Span(value)) + "\n"
    _ = plan_file(p, env.host, path, 0o600, Account.root(), text_bytes(line))
    say(out, "secret " + key + ": makes " + path + " (0600 root; never shown)")
    return True


def plan_uninstall[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], c: MdmConfig, mut out: O) raises MdmError -> Plan:
    """Plan the rollback: units stopped and disabled, their files moved to `MDM_STATE/removed/<now>/`."""
    _root_only(env.host, "install --uninstall")
    var n = UnitNames.new(c)
    var all: List[String] = [
        n.slice,
        n.scep,
        n.nanohub,
        n.depserver,
        n.depsyncer,
        n.proxy,
        n.cert_service,
        n.cert_timer,
        n.reload_path,
        n.reload_service,
    ]
    var there = List[String]()
    for i in range(len(all)):
        if stat_of(env.host, UNITS_DIR + "/" + all[i]):
            there.append(all[i])
    # The slice stops with its services; the two jobs are started by the timer and the path unit, which are stopped.
    var idle: List[String] = [n.slice, n.cert_service, n.reload_service]
    var stop = List[String]()
    for i in range(len(there)):
        if not contains(idle, there[i]):
            stop.append(there[i])
    var p = Planner()
    if len(stop) > 0:
        p.unit(UnitVerb.DISABLE_NOW, stop)
    var to = c.state.as_str() + "/removed/" + String(env.now)
    # The copies are the service user's, in a 0700 directory of its own: every directory on the way is then root's or the
    # service user's, which the host layer insists on.
    var mine = Account(c.user, c.user)
    if len(there) > 0:
        _ = plan_dir(p, env.host, to, 0o700, mine)
    for i in range(len(there)):
        var path = UNITS_DIR + "/" + there[i]
        var bytes = read_of(env.host, path)
        var held = List[UInt8]()
        if bytes:
            held = bytes.take()
        _ = plan_file(p, env.host, to + "/" + there[i], 0o644, mine, held)
        _ = plan_absent(p, env.host, path)
    if len(there) == 0:
        say(out, "no unit of the kit is installed")
    else:
        p.unit(UnitVerb.DAEMON_RELOAD, List[String]())
    say(
        out,
        "kept: "
        + c.state.as_str()
        + " (database, SCEP CA, DEP token, TLS key and certificate), "
        + c.etc.as_str()
        + " (secrets), "
        + c.bin.as_str()
        + ", the user "
        + c.user,
    )
    return p.finish()
