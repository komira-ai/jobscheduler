# =============================================================================
# verify.mojo: `js-mdm verify`: read-only checks that the MDM is up and exposed only as intended, and that the installed
# files are what `js_mdm_core` renders for the settings.
#
# The port of crates/js-mdm/src/verify.rs. Each check prints `ok    <check>` or `FAIL  <check>: <why>`. Then one line per
# file the kit installs (the slice, the services, the Caddyfile, and the certificate job's units when the ACME settings
# are given): `same`, `differs` (with the sha256 of the installed and of the rendered text), `missing`, `wrong` (not a
# regular file, or not the mode and owner the install plan gives it: a link is never followed) and `unreadable` for a file
# this user may not read. The comparison leaves out comment lines, so a host installed by a tool whose templates are
# worded differently compares equal when the settings are the same. Each `--ignore LINE` leaves out of both texts the
# lines equal to LINE, whole (a line that holds LINE and more is kept), and every line left out is printed under its file;
# a LINE that is empty or holds a line break is refused. A summary line ends the output. The verb exits 0 when everything
# passes and 1 otherwise. It changes nothing, and needs no root for world-readable files; the checks of the 0700 state and
# the 0600 secrets fail for another user, since they cannot be seen.
#
# The checks:
# - the SCEP server, NanoHUB, depserver and the proxy are active, and so are the certificate renewal timer and the
#   proxy's reload on renewal;
# - NanoHUB, SCEP and depserver listen on `127.0.0.1` at their ports only, the proxy on `MDM_BIND:443` only, and nothing
#   on port 80;
# - the TLS certificate in `MDM_STATE/lego/certificates/` exists and is valid for 21 more days;
# - `MDM_STATE` is a 0700 directory of `MDM_USER`'s; `MDM_ETC` a 0750 directory of root's; `nanohub.env`, `nanodep.env`,
#   `scep.env` and `dns.env` under it are 0600 files of root's.
# =============================================================================

from js_host_step import Account, Cmd, Host, Kind, Meta, SYSTEMCTL, ids, octal4
from js_mdm_core import (
    Acme,
    CADDYFILE_NAME,
    MdmConfig,
    Rendered,
    Unit,
    UnitNames,
    debug_quote,
    lines_of,
    render,
    render_tls,
    strip_comments,
)

from ._host import say
from ._text import joined, lossy, sha_hex, words
from .env import Download, Env, Output, RandomSource, text_bytes
from .error import MdmError
from .install import SS_PATH, UNITS_DIR

comptime VALID_FOR_DAYS: Int = 21
"""How long the certificate must stay valid."""
comptime _OPENSSL: String = "/usr/bin/openssl"
comptime _NOT_ROOT: String = "NOTE: not root: the checks of root-only files fail; run it as root"
comptime _NO_ACME: String = "skipped  the certificate job's units: the settings have no ACME keys"
comptime _NO_ID: Int = 4294967295


def secret_files() -> List[String]:
    """The secret files, all 0600 and root's."""
    return ["nanohub.env", "nanodep.env", "scep.env", "dns.env"]


struct Verify(Copyable, Movable):
    """What `verify` checks against."""

    var config: MdmConfig
    """The settings."""
    var acme: Optional[Acme]
    """The ACME settings, when the file has them: the certificate job's units are compared."""
    var ignore: List[String]
    """Whole lines left out of both texts of every file before they are compared."""

    def __init__(out self, var config: MdmConfig, var acme: Optional[Acme], var ignore: List[String]):
        """A verification of `config`, with the units of the certificate job when `acme` is set, leaving out the lines
        `ignore`."""
        self.config = config^
        self.acme = acme^
        self.ignore = ignore^


struct Check(Copyable, Movable):
    """One check and how it went."""

    var name: String
    """What was checked."""
    var passed: Bool
    """Whether it passed."""
    var detail: String
    """What it saw when it passed, or why it failed."""

    def __init__(out self, name: String, passed: Bool, detail: String):
        """A check named `name`."""
        self.name = name
        self.passed = passed
        self.detail = detail

    def line(self) -> String:
        """The line it prints: `ok    <name>`, `ok    <name>: <seen>` or `FAIL  <name>: <why>`."""
        if not self.passed:
            return "FAIL  " + self.name + ": " + self.detail
        if self.detail.byte_length() == 0:
            return "ok    " + self.name
        return "ok    " + self.name + ": " + self.detail


struct _Outcome(Copyable, Movable):
    """The result of one check: what it saw, or why it failed."""

    var ok: Bool
    var text: String

    def __init__(out self, ok: Bool, text: String):
        self.ok = ok
        self.text = text


def _pass() -> _Outcome:
    return _Outcome(True, String())


def _fail(why: String) -> _Outcome:
    return _Outcome(False, why)


def _active[H: Host & Deinitable](mut host: H, unit: String) -> _Outcome:
    """Whether `systemctl is-active <unit>` says so."""
    try:
        var out = host.run(Cmd(SYSTEMCTL).arg("is-active").arg(unit))
        if out.code == 0:
            return _pass()
        return _fail("is " + String(out.stdout.strip()))
    except e:
        return _fail(e.text())


def _listeners(ss: String, port: Int) -> List[String]:
    """The local addresses (`addr:port`) of the listeners on `port` in `ss -Hltn` output."""
    var tail = ":" + String(port)
    var out = List[String]()
    var lines = ss.split("\n")
    for i in range(len(lines)):
        var ws = words(String(lines[i]))
        if len(ws) > 3 and ws[3].endswith(tail):
            out.append(ws[3])
    return out^


def _listens_only(ss: String, port: Int, addr: String) -> _Outcome:
    """Whether `addr:port` is the one listener on `port`."""
    var want = addr + ":" + String(port)
    var found = _listeners(ss, port)
    if len(found) == 1 and found[0] == want:
        return _pass()
    if len(found) == 0:
        return _fail("nothing listens there")
    return _fail("listening on " + joined(found, ", "))


def _certificate[H: Host & Deinitable](mut host: H, crt: String) -> _Outcome:
    """Whether the certificate at `crt` exists and stays valid for `VALID_FOR_DAYS` more days."""
    try:
        if not host.stat(crt):
            return _fail(crt + " is not there")
        var secs = VALID_FOR_DAYS * 24 * 3600
        var cmd = Cmd(_OPENSSL).add_args(["x509", "-noout", "-checkend", String(secs), "-in", crt])
        if host.run(cmd).code == 0:
            return _pass()
        return _fail("expires sooner, or is not a certificate")
    except e:
        return _fail(e.text())


def _mode_is[H: Host & Deinitable](host: H, path: String, kind: Kind, mode: Int, uid: Int) -> _Outcome:
    """Whether `path` is a `kind` of `mode` and owner `uid`."""
    try:
        var meta = host.stat(path)
        if not meta:
            return _fail(path + " is not there")
        var m = meta.value()
        if m.kind == kind and m.mode == mode and m.uid == uid:
            return _pass()
        return _fail(
            "is "
            + String(m.kind)
            + " "
            + octal4(m.mode)
            + " uid "
            + String(m.uid)
            + ", not "
            + String(kind)
            + " "
            + octal4(mode)
            + " uid "
            + String(uid)
        )
    except e:
        return _fail(e.text())


def _state_dir[H: Host & Deinitable](mut host: H, c: MdmConfig) -> _Outcome:
    """Whether the state directory is a 0700 directory of the service user."""
    try:
        var known = ids(host, Account(c.user, c.user))
        if not known:
            return _fail("no user " + c.user)
        return _mode_is(host, c.state.as_str(), Kind.DIR, 0o700, known.value().uid)
    except e:
        return _fail(e.text())


def checks[H: Host & Deinitable](mut host: H, v: Verify) -> List[Check]:
    """Every health check, in the order they print."""
    ref c = v.config
    var n = UnitNames.new(c)
    var rows = List[Check]()
    var active: List[String] = [n.scep, n.nanohub, n.depserver, n.proxy, n.cert_timer, n.reload_path]
    for i in range(len(active)):
        var r = _active(host, active[i])
        rows.append(Check(active[i] + " is active", r.ok, r.text))
    var listening = _Outcome(True, String())
    try:
        var ss = host.run(Cmd(SS_PATH).arg("-Hltn"))
        if ss.code == 0:
            listening = _Outcome(True, ss.stdout)
        else:
            listening = _fail("ss exited with status " + String(ss.code))
    except e:
        listening = _fail(e.text())
    var bind = String(c.bind)
    var whats: List[String] = ["NanoHUB", "SCEP", "depserver", "the proxy"]
    var ports = [Int(c.nanohub_port), Int(c.scep_port), Int(c.dep_port), 443]
    var addrs: List[String] = ["127.0.0.1", "127.0.0.1", "127.0.0.1", bind]
    for i in range(4):
        var only = _fail(listening.text)
        if listening.ok:
            only = _listens_only(listening.text, ports[i], addrs[i])
        rows.append(Check(whats[i] + " listens on " + addrs[i] + ":" + String(ports[i]) + " only", only.ok, only.text))
    var none = _fail(listening.text)
    if listening.ok:
        var on_80 = _listeners(listening.text, 80)
        if len(on_80) == 0:
            none = _pass()
        else:
            none = _fail("listening on " + joined(on_80, ", "))
    rows.append(Check("nothing listens on port 80", none.ok, none.text))
    var crt = c.state.as_str() + "/lego/certificates/" + c.dns_name + ".crt"
    var cert = _certificate(host, crt)
    rows.append(Check("the certificate is valid for " + String(VALID_FOR_DAYS) + " more days", cert.ok, cert.text))
    var state = _state_dir(host, c)
    rows.append(Check(c.state.as_str() + " is a 0700 directory of " + c.user, state.ok, state.text))
    var etc = _mode_is(host, c.etc.as_str(), Kind.DIR, 0o750, 0)
    rows.append(Check(c.etc.as_str() + " is a 0750 directory of root", etc.ok, etc.text))
    var secrets = secret_files()
    for i in range(len(secrets)):
        var path = c.etc.as_str() + "/" + secrets[i]
        var r = _mode_is(host, path, Kind.FILE, 0o600, 0)
        rows.append(Check(path + " is a 0600 file of root", r.ok, r.text))
    return rows^


struct ComparedKind(Equatable, ImplicitlyCopyable):
    """How an installed file compares with the render: one of the values below."""

    var _v: Int

    comptime SAME = ComparedKind(0)
    """The same, comments aside."""
    comptime DIFFERS = ComparedKind(1)
    """Different: the sha256 of the installed text and of the rendered text."""
    comptime MISSING = ComparedKind(2)
    """Not installed."""
    comptime WRONG = ComparedKind(3)
    """Not a regular file, or not the mode and owner `install` gives it."""
    comptime UNREADABLE = ComparedKind(4)
    """Not readable by this user."""

    def __init__(out self, v: Int):
        """The kind numbered `v`."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        """Whether the kinds are the same."""
        return self._v == other._v


struct Compared(Copyable, Movable):
    """How an installed file compares with the render."""

    var kind: ComparedKind
    """Which of the five."""
    var installed: String
    """The installed text's sha256 (`DIFFERS`)."""
    var rendered: String
    """The rendered text's sha256 (`DIFFERS`)."""
    var why: String
    """What is wrong (`WRONG`, `UNREADABLE`)."""

    def __init__(out self, kind: ComparedKind, installed: String, rendered: String, why: String):
        """A comparison of this kind and these facts."""
        self.kind = kind
        self.installed = installed
        self.rendered = rendered
        self.why = why

    def is_same(self) -> Bool:
        """Whether the file is as rendered."""
        return self.kind == ComparedKind.SAME


struct Want(Copyable, Movable):
    """A file `install` or `tls` makes: where, what text, and the mode and owner it is given."""

    var path: String
    """Where."""
    var text: String
    """The rendered text."""
    var mode: Int
    """The permission bits."""
    var owner: Account
    """The owner."""

    def __init__(out self, path: String, text: String, mode: Int, owner: Account):
        """A wanted file."""
        self.path = path
        self.text = text
        self.mode = mode
        self.owner = owner.copy()


struct Comparison(Copyable, Movable):
    """How a file compares, and the lines left out of the comparison."""

    var how: Compared
    """How the installed file compares."""
    var dropped: List[String]
    """The lines left out, each as `<side>: <line>`."""

    def __init__(out self, var how: Compared, var dropped: List[String]):
        """A comparison."""
        self.how = how^
        self.dropped = dropped^


def _sha_of(text: String) -> String:
    return sha_hex(text_bytes(text))


struct _Plain(Copyable, Movable):
    """A text without its comment lines and ignored lines, and the lines left out."""

    var kept: String
    var dropped: List[String]

    def __init__(out self, var kept: String, var dropped: List[String]):
        self.kept = kept^
        self.dropped = dropped^


def _plain(text: String, side: String, ignore: List[String]) -> _Plain:
    """`text` without comment lines and without the lines equal to one of `ignore`, and the lines left out."""
    var kept = String()
    var dropped = List[String]()
    var all = lines_of(strip_comments(text))
    for i in range(len(all)):
        var left_out = False
        for j in range(len(ignore)):
            if ignore[j] == all[i]:
                left_out = True
        if left_out:
            dropped.append(side + ": " + all[i])
        else:
            kept += all[i] + "\n"
    return _Plain(kept^, dropped^)


def compare[H: Host & Deinitable](mut host: H, want: Want, ignore: List[String]) -> Comparison:
    """Compare the file `want` names with what is installed: it must be a regular file with its mode and owner (a link is
    not followed), and its text must equal the rendered text. Comment lines are left out of both, and so is every line
    equal to one of `ignore`; the lines left out are the second part."""
    var none = List[String]()
    var meta = Optional[Meta]()
    try:
        meta = host.stat(want.path)
    except e:
        return Comparison(Compared(ComparedKind.UNREADABLE, "", "", e.text()), none^)
    if not meta:
        return Comparison(Compared(ComparedKind.MISSING, "", "", ""), none^)
    var m = meta.value()
    var uid = _NO_ID
    var gid = _NO_ID
    try:
        var known = ids(host, want.owner)
        if known:
            uid = known.value().uid
            gid = known.value().gid
    except _:
        pass
    if not (m.kind == Kind.FILE and m.mode == want.mode and m.uid == uid and m.gid == gid):
        var why = (
            "is "
            + String(m.kind)
            + " "
            + octal4(m.mode)
            + " owner "
            + String(m.uid)
            + ":"
            + String(m.gid)
            + ", not File "
            + octal4(want.mode)
            + " owner "
            + want.owner.user
            + ":"
            + want.owner.group
        )
        return Comparison(Compared(ComparedKind.WRONG, "", "", why), none^)
    var bytes = Optional[List[UInt8]]()
    try:
        bytes = host.read(want.path)
    except e:
        return Comparison(Compared(ComparedKind.UNREADABLE, "", "", e.text()), none^)
    var text = String()
    if bytes:
        text = lossy(bytes.value())
    var installed = _plain(text, "installed", ignore)
    var rendered = _plain(want.text, "rendered", ignore)
    var dropped = installed.dropped.copy()
    dropped.extend(rendered.dropped.copy())
    var sums = _sha_of(installed.kept)
    var wants = _sha_of(rendered.kept)
    if sums == wants:
        return Comparison(Compared(ComparedKind.SAME, "", "", ""), dropped^)
    return Comparison(Compared(ComparedKind.DIFFERS, sums, wants, ""), dropped^)


struct _File(Copyable, Movable):
    """An installed file and how it compares."""

    var path: String
    var how: Compared
    var dropped: List[String]

    def __init__(out self, path: String, var how: Compared, var dropped: List[String]):
        self.path = path
        self.how = how^
        self.dropped = dropped^


def _files[H: Host & Deinitable](mut host: H, v: Verify) raises MdmError -> List[_File]:
    """Every installed file compared with the render, in install order."""
    ref c = v.config
    var rendered: Rendered
    try:
        rendered = render(c)
    except e:
        raise MdmError.template(e)
    var root = Account.root()
    var wanted = List[Want]()
    for i in range(len(rendered.units)):
        wanted.append(Want(UNITS_DIR + "/" + rendered.units[i].name, rendered.units[i].text, 0o644, root))
    wanted.append(
        Want(c.etc.as_str() + "/" + CADDYFILE_NAME, rendered.caddyfile, 0o640, Account("root", c.user))
    )
    var tls = List[Unit]()
    if v.acme:
        try:
            tls = render_tls(c, v.acme.value())
        except e:
            raise MdmError.template(e)
    for i in range(len(tls)):
        wanted.append(Want(UNITS_DIR + "/" + tls[i].name, tls[i].text, 0o644, root))
    var out = List[_File]()
    for i in range(len(wanted)):
        var found = compare(host, wanted[i], v.ignore)
        out.append(_File(wanted[i].path, found.how.copy(), found.dropped.copy()))
    return out^


def verify_run[
    H: Host & Deinitable, N: Download, R: RandomSource, O: Output
](mut env: Env[H, N, R], v: Verify, mut out: O) raises MdmError -> Bool:
    """Print every check, the file comparison and the summary; whether all passed. Raises an `--ignore` value that is
    empty or holds a line break, or when the output could not be written."""
    for i in range(len(v.ignore)):
        var line = v.ignore[i]
        if line.byte_length() == 0 or "\n" in line or "\r" in line:
            raise MdmError.bad_ignore(line)
        say(out, "ignoring   every line equal to " + debug_quote(line) + ", on both sides")
    if env.host.euid() != 0:
        say(out, _NOT_ROOT)
    var fails = 0
    var rows = checks(env.host, v)
    for i in range(len(rows)):
        if not rows[i].passed:
            fails += 1
        say(out, rows[i].line())
    if not v.acme:
        say(out, _NO_ACME)
    var files = _files(env.host, v)
    for i in range(len(files)):
        var path = files[i].path
        var how = files[i].how.copy()
        if not how.is_same():
            fails += 1
        if how.kind == ComparedKind.SAME:
            say(out, "same       " + path)
        elif how.kind == ComparedKind.DIFFERS:
            say(
                out,
                "differs    " + path + ": installed sha256 " + how.installed + ", rendered sha256 " + how.rendered,
            )
        elif how.kind == ComparedKind.MISSING:
            say(out, "missing    " + path)
        elif how.kind == ComparedKind.WRONG:
            say(out, "wrong      " + path + ": " + how.why)
        else:
            say(out, "unreadable " + path + ": " + how.why)
        for j in range(len(files[i].dropped)):
            say(out, "ignored    " + path + ": " + files[i].dropped[j])
    if fails == 0:
        say(out, "verify: all checks passed")
    else:
        say(out, "verify: " + String(fails) + " check(s) failed")
    return fails == 0
