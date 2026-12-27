# =============================================================================
# provision.mojo: install, check and remove: what the host step does with the rendered anchor.
#
# The port of `crates/js-mac-provision/src/provision.rs`. The anchor is loaded under its own anchor point with
# `pfctl -a <anchor> -f <file>`; no other ruleset is touched, and `remove` flushes only the rules of this anchor.
#
# State lives in one directory the host step owns (root, mode 0700), every file written through a temporary file
# and a rename so a reader sees the old file or the new one, never half of one: the rendered rules the anchor was
# loaded from (`pool.pf`), what `pfctl -a <anchor> -sr` printed right after the load (`anchor.sr`), the pf enable
# token (`pf-token`) and two markers (below).
#
# check is read-only: `Provisioner.check` and `enforced` change nothing, so any number may run at once beside each
# other and beside `install`'s own check: they read `pfctl -s info`, the main ruleset (`-sr`) and the anchor
# (`-a <anchor> -sr`), and two files. pf prints a rule in its own spelling, so the rendered text is not compared
# with pf's; instead `install` stores pf's own readback, and `check` compares the live anchor with that. The stored
# rendered text is compared with what the policy renders now, so a changed policy is `Drift` until `install` runs.
# Reading the rules of an anchor opens `/dev/pf`, so `pfctl` needs root: a caller that is not root gets a `Failed`
# error, which is a refusal.
#
# The enable token: `pfctl -E` turns pf on and takes a reference on it, printing a token; `pfctl -X <token>` gives
# the reference back, and pf turns off only when the last reference goes. `install` takes a reference only when pf
# is off, or when pf is on and the run holds neither a stored token nor the record `pf-token.none` ("`-E` printed
# no token and pf was on"), so an install that runs every half minute takes nothing. After a reboot pf is off, so a
# stale token or record is replaced (releasing the old token fails and is ignored). The marker `pf-token.pending`
# is written before `-E` and removed once the token (or the record) is stored; if the next `install` finds it, a
# run died between the two, a reference may be held that no file names and only a reboot clears it: it says so on
# standard error and removes the marker. If the token cannot be stored, it is released at once. `-E` printing no
# token line while pf is Enabled is accepted: unverified on a Mac. `remove` releases the stored token and leaves
# pf on if anything else holds it.
#
# Enforcement: `enforced` (and `Provisioner.check`, which it is) is the question a caller asks before it lets a
# `Net::On` job run: is pf enabled, does the main ruleset evaluate the anchor, does the anchor hold what `install`
# read back, and is that what the policy renders now? Any error means refuse.
#
# Differences from the Rust code:
# - the runner is an argument of each call (`mut pf`), and the program it runs is a field of `Provisioner` and of
#   `Config` (see pfctl.mojo);
# - the temporary file of a state file is `<name>.tmp`, not `<name>.<pid>.tmp` (komira's libc has no `getpid`, and
#   the host step is the only writer of the directory: launchd does not overlap the runs of one job);
# - the files are written through komira's `libc.at_calls` (`mkdirat` with mode 0700, `openat` with mode 0600,
#   `renameat`).
# =============================================================================

from std.io import FileDescriptor
from std.pathlib import Path

from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat, renameat, unlinkat
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.sys_error import Errno, SysError

from ._text import all_digits, find_byte, join, lines_of, slice_of, split_on, trim, trim_start
from .io_error import IoError
from .pfctl import Output, Pfctl, SYSTEM_PFCTL
from .policy import AnchorName, Endpoint, UidRange
from .render import render

# The file the anchor is loaded from.
comptime RULES_FILE = "pool.pf"
# The file holding what `pfctl -a <anchor> -sr` printed after the load.
comptime READBACK_FILE = "anchor.sr"
# The file holding the pf enable token.
comptime TOKEN_FILE = "pf-token"
# The marker written before `pfctl -E` and removed once its token is stored.
comptime PENDING_FILE = "pf-token.pending"
# The record that `-E` printed no token while pf was on: there is none to keep, and `-E` is not run again while pf
# stays on.
comptime NO_TOKEN_FILE = "pf-token.none"


struct ProvisionError(Copyable, Movable, Writable):
    """Why a step failed. `kind` names the variant (the constants below); the other fields hold what that variant
    carries and read as empty for the others. It writes the message of the Rust `ProvisionError`."""

    # `pfctl` could not be started (`args`, `source`).
    comptime RUN: UInt8 = 0
    # `pfctl` ran and refused (`args`, `code`, `stderr`).
    comptime FAILED: UInt8 = 1
    # A state file could not be read or written (`path`, `source`).
    comptime STATE: UInt8 = 2
    # `pfctl -E` printed no token (`text`: what it printed).
    comptime NO_TOKEN: UInt8 = 3
    # pf is not enabled, so no rule is enforced.
    comptime PF_DISABLED: UInt8 = 4
    # The anchor reads back with fewer rules than the policy renders (`got`, `want`).
    comptime BAD_READBACK: UInt8 = 5
    # The main ruleset does not evaluate the anchor (`text`: the anchor).
    comptime NOT_REFERENCED: UInt8 = 6
    # The loaded rules are not the rendered ones (`expected`, `loaded`).
    comptime DRIFT: UInt8 = 7

    var kind: UInt8
    var args: String
    var source: IoError
    var code: String
    var stderr: String
    var path: String
    var text: String
    var got: Int
    var want: Int
    var expected: String
    var loaded: String

    def __init__(out self, kind: UInt8):
        """Internal: a value of `kind` with every field empty. Use the constructors named for the variants."""
        self.kind = kind
        self.args = String()
        self.source = IoError(IoError.OTHER, String())
        self.code = String()
        self.stderr = String()
        self.path = String()
        self.text = String()
        self.got = 0
        self.want = 0
        self.expected = String()
        self.loaded = String()

    @staticmethod
    def run(var args: String, var source: IoError) -> Self:
        """`pfctl` with `args` could not be started."""
        var e = Self(Self.RUN)
        e.args = args^
        e.source = source^
        return e^

    @staticmethod
    def failed(var args: String, var code: String, var stderr: String) -> Self:
        """`pfctl` with `args` exited with `code` (or "a signal") and printed `stderr`."""
        var e = Self(Self.FAILED)
        e.args = args^
        e.code = code^
        e.stderr = stderr^
        return e^

    @staticmethod
    def state(var path: String, var source: IoError) -> Self:
        """The state file `path` could not be read or written."""
        var e = Self(Self.STATE)
        e.path = path^
        e.source = source^
        return e^

    @staticmethod
    def no_token(var printed: String) -> Self:
        """`pfctl -E` printed no token: `printed` is what it printed."""
        var e = Self(Self.NO_TOKEN)
        e.text = printed^
        return e^

    @staticmethod
    def pf_disabled() -> Self:
        """pf is not enabled."""
        return Self(Self.PF_DISABLED)

    @staticmethod
    def bad_readback(got: Int, want: Int) -> Self:
        """The anchor reads back `got` rules, fewer than the `want` the policy renders."""
        var e = Self(Self.BAD_READBACK)
        e.got = got
        e.want = want
        return e^

    @staticmethod
    def not_referenced(var anchor: String) -> Self:
        """The main ruleset has no anchor rule that reaches `anchor`."""
        var e = Self(Self.NOT_REFERENCED)
        e.text = anchor^
        return e^

    @staticmethod
    def drift(var expected: String, var loaded: String) -> Self:
        """The `loaded` rules differ from the `expected` ones."""
        var e = Self(Self.DRIFT)
        e.expected = expected^
        e.loaded = loaded^
        return e^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the variant."""
        if self.kind == Self.RUN:
            writer.write("could not run pfctl ", self.args, ": ", self.source)
        elif self.kind == Self.FAILED:
            writer.write("pfctl ", self.args, " exited with ", self.code, ": ", self.stderr)
        elif self.kind == Self.STATE:
            writer.write(self.path, ": ", self.source)
        elif self.kind == Self.NO_TOKEN:
            writer.write("pfctl -E printed no token: ", self.text)
        elif self.kind == Self.PF_DISABLED:
            writer.write("pf is not enabled (pfctl -s info does not say Status: Enabled)")
        elif self.kind == Self.BAD_READBACK:
            writer.write("the anchor reads back ", self.got, " rules, fewer than the ", self.want, " the policy renders")
        elif self.kind == Self.NOT_REFERENCED:
            writer.write(
                "the main ruleset has no anchor rule that reaches ",
                self.text,
                ': add `anchor "',
                self.text,
                '"` (or a wildcard of its parent, as `anchor "com.apple/*"`) to /etc/pf.conf and load it',
            )
        else:
            writer.write(
                "the loaded rules differ from the rendered ones\nexpected:\n",
                self.expected,
                "\nloaded:\n",
                self.loaded,
            )


def _args1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _args2(a: String, b: String) -> List[String]:
    var out = _args1(a)
    out.append(b)
    return out^


def _args3(a: String, b: String, c: String) -> List[String]:
    var out = _args2(a, b)
    out.append(c)
    return out^


def _args4(a: String, b: String, c: String, d: String) -> List[String]:
    var out = _args3(a, b, c)
    out.append(d)
    return out^


def _lower(text: String) -> String:
    """`text` with its ASCII capitals made small."""
    var bytes = text.as_bytes()
    var out = String()
    for i in range(len(bytes)):
        var c = bytes[i]
        if c >= 65 and c <= 90:
            c += 32
        out += chr(Int(c))
    return out^


def is_enabled(info: String) -> Bool:
    """Whether the output of `pfctl -s info` says pf is enabled (`Status: Enabled ...`)."""
    var rows = lines_of(info)
    for i in range(len(rows)):
        var row = trim(rows[i])
        if row.startswith("Status:"):
            var rest = trim_start(slice_of(row, 7, row.byte_length()))
            if rest.startswith("Enabled"):
                return True
    return False


def parse_token(output: String) -> Optional[String]:
    """The token in the output of `pfctl -E`: the digits after `Token :`."""
    var rows = lines_of(output)
    for i in range(len(rows)):
        var colon = find_byte(rows[i], 58)
        if colon < 0:
            continue
        var key = trim(slice_of(rows[i], 0, colon))
        var value = trim(slice_of(rows[i], colon + 1, rows[i].byte_length()))
        if _lower(key) == "token" and all_digits(value):
            return Optional[String](value^)
    return None


def references(main_rules: String, anchor: AnchorName) -> Bool:
    """Whether a main ruleset (`pfctl -sr`) evaluates `anchor`: it has an `anchor "<name>"` rule for the anchor
    itself, or `anchor "<parent>/*"` for the anchor's parent (the wildcard reaches the children of `<parent>`, not
    their own children)."""
    var name = anchor.as_str()
    var slash = -1
    var name_bytes = name.as_bytes()
    for i in range(len(name_bytes)):
        if name_bytes[i] == 47:
            slash = i
    var rows = lines_of(main_rules)
    for i in range(len(rows)):
        var row = trim(rows[i])
        if not row.startswith('anchor "'):
            continue
        var rest = slice_of(row, 8, row.byte_length())
        var quote = find_byte(rest, 34)
        var pattern = rest if quote < 0 else slice_of(rest, 0, quote)
        if pattern == name:
            return True
        if slash >= 0 and pattern.endswith("/*") and slice_of(pattern, 0, pattern.byte_length() - 2) == slice_of(name, 0, slash):
            return True
    return False


def _rule_count(text: String) -> Int:
    """The rule lines of `text`: non-blank lines that are not comments."""
    var count = 0
    var rows = lines_of(text)
    for i in range(len(rows)):
        var row = trim(rows[i])
        if row.byte_length() > 0 and not row.startswith("#"):
            count += 1
    return count


def _enough_rules(readback: String, rendered: String) raises ProvisionError:
    """Refuses a readback with fewer rules than the rendered text: an empty `-sr` would otherwise equal an empty
    stored copy and pass for an enforced anchor."""
    var got = _rule_count(readback)
    var want = _rule_count(rendered)
    if got < want:
        raise ProvisionError.bad_readback(got, want)


def _lines(text: String) -> String:
    """The non-blank lines of `text`, trimmed, one per line: pf's printing of a ruleset with whitespace the
    comparison does not care about removed."""
    var kept = List[String]()
    var rows = lines_of(text)
    for i in range(len(rows)):
        var row = trim(rows[i])
        if row.byte_length() > 0:
            kept.append(row^)
    return join(kept, "\n")


def _make_dirs(dir: String) raises SysError:
    """Makes `dir` and the directories above it that are missing, each with mode 0700 (the umask applies)."""
    var parts = split_on(dir, 47)
    var prefix = String()
    for i in range(len(parts)):
        if i == 0:
            prefix = parts[0]
        elif parts[i].byte_length() > 0:
            prefix = prefix + "/" + parts[i]
        if i > 0 and parts[i].byte_length() == 0:
            continue
        if prefix.byte_length() > 0:
            _ = mkdirat(at_cwd(), prefix, 0o700)


def _remove_quietly(path: String):
    """Deletes the file at `path`; a failure is ignored."""
    try:
        unlinkat(at_cwd(), path, False)
    except:
        pass


def _run[P: Pfctl](mut pf: P, program: String, args: List[String], shown: String) raises ProvisionError -> Output:
    """One run of the program; a failure to start is a `ProvisionError.RUN`."""
    try:
        return pf.run(program, args)
    except e:
        raise ProvisionError.run(shown, e^)


struct Provisioner(Copyable, Movable):
    """The host step over one anchor: where it keeps its state, and the `pfctl` program it runs. The runner of the
    program is the argument of each call."""

    var anchor: AnchorName
    var dir: String
    var program: String

    def __init__(out self, anchor: AnchorName, dir: String, program: String = SYSTEM_PFCTL):
        """A provisioner of `anchor` that keeps its state in `dir` and runs the `pfctl` at `program`."""
        self.anchor = anchor.copy()
        self.dir = dir
        self.program = program

    def _pfctl[P: Pfctl](self, mut pf: P, args: List[String]) raises ProvisionError -> Output:
        """Runs `pfctl`; a failure to start and a non-zero exit are errors."""
        var shown = join(args, " ")
        var out = _run(pf, self.program, args, shown)
        if out.success():
            return out^
        var code = String("a signal")
        if out.code:
            code = String(out.code.value())
        raise ProvisionError.failed(shown, code^, trim(out.stderr))

    def _state(self, name: String) -> String:
        """The path of the state file `name`."""
        return self.dir + "/" + name

    def _write(self, name: String, text: String) raises ProvisionError -> String:
        """Writes `text` to a state file (mode 0600) by a temporary file and a rename, making the directory (0700)
        first. Returns the file's path."""
        var path = self._state(name)
        var temp = path + ".tmp"
        var fd: OwnedFd
        try:
            _make_dirs(self.dir)
            fd = openat(at_cwd(), temp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
        except e:
            raise ProvisionError.state(path, IoError(IoError.OTHER, String(e)))
        try:
            _ = write_all_fd(fd.raw(), text.as_bytes(), "state file " + temp)
        except e:
            raise ProvisionError.state(path, IoError(IoError.OTHER, String(e)))
        _ = fd^
        try:
            renameat(at_cwd(), temp, at_cwd(), path)
        except e:
            raise ProvisionError.state(path, IoError(IoError.OTHER, String(e)))
        return path^

    def _read(self, name: String) raises ProvisionError -> String:
        """A state file's text."""
        var path = self._state(name)
        try:
            return Path(path).read_text()
        except e:
            raise ProvisionError.state(path, IoError(IoError.OTHER, String(e)))

    def _discard(self, name: String) raises ProvisionError:
        """Deletes a state file; one that is not there is fine."""
        var path = self._state(name)
        try:
            unlinkat(at_cwd(), path, False)
        except e:
            if e.errno == Errno.ENOENT:
                return
            raise ProvisionError.state(path, IoError.of_sys(e))

    def _stored_token(self) -> Optional[String]:
        """The token the last install stored, if there is one."""
        try:
            var token = trim(Path(self._state(TOKEN_FILE)).read_text())
            if token.byte_length() > 0:
                return Optional[String](token^)
        except:
            pass
        return None

    def install[
        P: Pfctl
    ](self, mut pf: P, uids: UidRange, endpoints: List[Endpoint]) raises ProvisionError:
        """Loads the anchor, takes a pf enable reference if it holds none, stores pf's readback of the anchor and
        runs `check`. Safe to run again: it replaces the anchor's rules whole. Connections already in pf's state
        table are not touched by a reload: one to an endpoint the new rules refuse stays open until it ends.

        Raises `ProvisionError` for any step failing. A failure after the load leaves the anchor loaded; run
        `remove` to undo."""
        var pending = self._state(PENDING_FILE)
        if Path(pending).exists():
            print(
                (
                    "js-mac-provision: an earlier run died while enabling pf; a pf reference may be held that no"
                    " file names, and only a reboot clears it"
                ),
                file=FileDescriptor(2),
            )
            _remove_quietly(pending)
        # The readback goes first: until the load below succeeds and is read back, what `check` would compare (the
        # new rules file, the old readback) says nothing about what is loaded, so a failed load must leave `check`
        # unable to pass.
        self._discard(READBACK_FILE)
        var rendered = render(uids, endpoints, self.anchor)
        var rules = self._write(RULES_FILE, rendered)
        _ = self._pfctl(pf, _args4("-a", self.anchor.as_str(), "-f", rules))
        var enabled = is_enabled(self._pfctl(pf, _args2("-s", "info")).stdout)
        var held = Bool(self._stored_token()) or Path(self._state(NO_TOKEN_FILE)).exists()
        if not (enabled and held):
            self._enable(pf)
        var readback = self._pfctl(pf, _args3("-a", self.anchor.as_str(), "-sr"))
        _enough_rules(readback.stdout, rendered)
        _ = self._write(READBACK_FILE, readback.stdout)
        self.check(pf, uids, endpoints)

    def _enable[P: Pfctl](self, mut pf: P) raises ProvisionError:
        """Takes a pf enable reference and stores its token."""
        var previous = self._stored_token()
        var pending = self._write(PENDING_FILE, "enabling\n")
        var printed = self._pfctl(pf, _args1("-E")).combined()
        var none = self._state(NO_TOKEN_FILE)
        var token = parse_token(printed)
        if token:
            var held = token.value()
            _remove_quietly(none)
            try:
                _ = self._write(TOKEN_FILE, held + "\n")
            except e:
                # The reference would be held with no file naming it.
                self._release(pf, held)
                _remove_quietly(pending)
                raise e^
            if previous:
                # A token from before a reboot is gone; there is nothing to give back.
                self._release(pf, previous.value())
        elif is_enabled(self._pfctl(pf, _args2("-s", "info")).stdout):
            _ = self._write(NO_TOKEN_FILE, "enabled without a token\n")
        else:
            raise ProvisionError.no_token(trim(printed))
        _remove_quietly(pending)

    def _release[P: Pfctl](self, mut pf: P, token: String):
        """Gives a pf enable reference back; a refusal is ignored."""
        try:
            _ = self._pfctl(pf, _args2("-X", token))
        except:
            pass

    def check[
        P: Pfctl
    ](self, mut pf: P, uids: UidRange, endpoints: List[Endpoint]) raises ProvisionError:
        """Whether the policy is enforced now, reading only: pf is enabled, the main ruleset evaluates the anchor,
        the rules `install` stored are what the policy renders now, and the anchor still reads back as `install`
        stored it.

        Raises `PF_DISABLED`, `NOT_REFERENCED`, `DRIFT`, `BAD_READBACK`, or a failed step: pfctl not run (or not
        root), or a state file `install` writes missing, which is "could not tell"."""
        if not is_enabled(self._pfctl(pf, _args2("-s", "info")).stdout):
            raise ProvisionError.pf_disabled()
        var main = self._pfctl(pf, _args1("-sr"))
        if not references(main.stdout, self.anchor):
            raise ProvisionError.not_referenced(String(self.anchor))
        var text = render(uids, endpoints, self.anchor)
        var rendered = _lines(text)
        var installed = _lines(self._read(RULES_FILE))
        if installed != rendered:
            raise ProvisionError.drift(rendered^, installed^)
        var stored = self._read(READBACK_FILE)
        _enough_rules(stored, text)
        var stored_lines = _lines(stored)
        var live = _lines(self._pfctl(pf, _args3("-a", self.anchor.as_str(), "-sr")).stdout)
        if stored_lines == live:
            return
        raise ProvisionError.drift(stored_lines^, live^)

    def remove[P: Pfctl](self, mut pf: P) raises ProvisionError:
        """Flushes the rules of this anchor and of a leftover `<anchor>/check` child (never another anchor, never
        the main ruleset), gives back the enable token and deletes the state files. Raises `ProvisionError` for the
        flush failing, or a state file that cannot be deleted. A token pf no longer knows is ignored."""
        _ = self._pfctl(pf, _args4("-a", self.anchor.as_str(), "-F", "rules"))
        # An earlier version loaded the rendered rules into a child to read them back; a child left behind is
        # flushed too, and its absence is no error.
        var child = String(self.anchor) + "/check"
        try:
            _ = self._pfctl(pf, _args4("-a", child, "-F", "rules"))
        except:
            pass
        var token = self._stored_token()
        if token:
            self._release(pf, token.value())
        self._discard(RULES_FILE)
        self._discard(READBACK_FILE)
        self._discard(TOKEN_FILE)
        self._discard(PENDING_FILE)
        self._discard(NO_TOKEN_FILE)


struct Config(Copyable, Movable):
    """The config of one policy, for `enforced`."""

    # The anchor.
    var anchor: AnchorName
    # The state directory.
    var dir: String
    # The pool's uids.
    var uids: UidRange
    # The endpoints the pool may reach.
    var endpoints: List[Endpoint]
    # The `pfctl` program.
    var program: String

    def __init__(
        out self,
        anchor: AnchorName,
        dir: String,
        uids: UidRange,
        var endpoints: List[Endpoint],
        program: String = SYSTEM_PFCTL,
    ):
        self.anchor = anchor.copy()
        self.dir = dir
        self.uids = uids.copy()
        self.endpoints = endpoints^
        self.program = program


def enforced[P: Pfctl](mut pf: P, config: Config) raises ProvisionError:
    """Whether the policy of `config` is enforced right now. **Call it at agent start and before every `Net::On`
    job, and refuse on any error**: the LaunchDaemon's interval is not the guard, this call is (a reload of the
    main ruleset can drop the anchor between two ticks). The errors that mean "not enforced" are `PF_DISABLED`,
    `NOT_REFERENCED` and `DRIFT`; `RUN`, `FAILED` and `STATE` mean it could not be told, which is a refusal too.

    Raises what `Provisioner.check` raises."""
    Provisioner(config.anchor, config.dir, config.program).check(pf, config.uids, config.endpoints)
