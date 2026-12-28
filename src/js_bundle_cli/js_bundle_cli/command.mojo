# =============================================================================
# command.mojo: the command line of `js-bundle`: the flags of each verb, read as clap reads them.
#
# The port of crates/js-bundle-cli/src/cli.rs. Komira's `cli_flags` has no positional argument and one help layout, so
# the command line is read here: the verb, then its flags and the one `<LAYOUT>`, which may stand anywhere among them
# or after `--`. A flag is `--name value` or `--name=value`; `-h` and `--help` print the verb's page wherever they
# stand; a command line the parser refuses is an `Early` with clap's text and status 2, and a help page or the version
# is an `Early` too, with status 0 on standard output. What clap prints for each refusal is held by
# tests/test_help_goldens.mojo, line for line.
# =============================================================================

from js_bundle import EnvOp, NetworkLevel, ReadGrantKind

from ._pages import PAGE_INSPECT, PAGE_PACK, PAGE_PUSH, PAGE_TOP, PAGE_TOP_SHORT, PAGE_VERIFY
from .version import VERSION

comptime _TRY_HELP = "For more information, try '--help'.\n"
comptime _TOP_USAGE = "Usage: js-bundle <COMMAND>"

comptime _PACK_USAGE = "Usage: js-bundle pack [OPTIONS] --out <OUT> --name <NAME> --bundle-version <BUNDLE_VERSION> --os-version <OS_VERSION>"
comptime _PACK_MISSING_USAGE = "Usage: js-bundle pack --out <OUT> --name <NAME> --bundle-version <BUNDLE_VERSION> --os-version <OS_VERSION>"
comptime _INSPECT_USAGE = "Usage: js-bundle inspect [OPTIONS] <LAYOUT>"
comptime _VERIFY_USAGE = "Usage: js-bundle verify [OPTIONS] --scratch <SCRATCH> <LAYOUT>"
comptime _PUSH_USAGE = "Usage: js-bundle push [OPTIONS] --to <TO> <LAYOUT>"

comptime PACK = 0
"""The verb `pack`."""
comptime INSPECT = 1
"""The verb `inspect`."""
comptime VERIFY = 2
"""The verb `verify`."""
comptime PUSH = 3
"""The verb `push`."""


struct Early(Copyable, Movable, Writable):
    """A command line that ends the program before any command runs: a help page or the version (status 0, on standard
    output) or a command line the parser refuses (status 2, on standard error)."""

    var text: String
    """What is printed."""
    var status: Int
    """The exit status."""
    var to_stdout: Bool
    """Whether `text` goes to standard output (else to standard error)."""

    def __init__(out self, text: String, status: Int, to_stdout: Bool):
        """An early end with `text`."""
        self.text = text.copy()
        self.status = status
        self.to_stdout = to_stdout

    @staticmethod
    def page(text: String) -> Self:
        """A page printed on standard output, status 0."""
        return Self(text, 0, True)

    @staticmethod
    def refused(message: String, usage: String) -> Self:
        """Clap's refusal: `error: <message>`, the usage when there is one, and the pointer to `--help`."""
        var text = "error: " + message + "\n\n"
        if usage.byte_length() > 0:
            text += usage + "\n\n"
        return Self(text + _TRY_HELP, 2, False)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text."""
        writer.write(self.text)


@fieldwise_init
struct Pair(Copyable, Movable):
    """A `NAME=VALUE` flag."""

    var key: String
    """The text before the first `=`."""
    var value: String
    """The text after it."""


@fieldwise_init
struct EnvFlag(Copyable, Movable):
    """An `--env OP:NAME=VALUE` flag."""

    var op: EnvOp
    """How the rule combines (`set`, `prepend`, `append`, `default`)."""
    var name: String
    """The variable."""
    var value: String
    """One value, a placeholder string."""


struct LayoutArgs(Copyable, Movable):
    """A layout directory and the manifest in it."""

    var layout: String
    """The layout directory."""
    var digest: Optional[String]
    """The manifest digest; without it the layout must list exactly one manifest."""

    def __init__(out self, layout: String, digest: Optional[String]):
        """The layout `layout` and the manifest `digest` names."""
        self.layout = layout.copy()
        self.digest = digest.copy()


struct PackArgs(Copyable, Movable):
    """The flags of `pack`."""

    var out_dir: String
    """The layout directory to make."""
    var name: String
    """The bundle's name."""
    var bundle_version: String
    """The bundle's version."""
    var os_version: String
    """The lowest macOS version the bundle runs on."""
    var trees: List[Pair]
    """`--tree NAME=DIR`, in the order of the flags."""
    var licenses: List[Pair]
    """`--license NAME=SPDX`."""
    var source_urls: List[Pair]
    """`--source-url NAME=URL`."""
    var annotations: List[Pair]
    """`--annotation KEY=VALUE`."""
    var entrypoints: List[Pair]
    """`--entrypoint NAME=PATH`."""
    var env: List[EnvFlag]
    """`--env OP:NAME=VALUE`."""
    var locked_env: List[String]
    """`--lock-env NAME`."""
    var system_path: Bool
    """`--system-path`."""
    var writable_trees: List[String]
    """`--writable-tree NAME`."""
    var reads: List[ReadGrantKind]
    """`--read KIND`."""
    var network: NetworkLevel
    """`--network LEVEL`, `off` by default."""

    def __init__(out self):
        """The flags of a pack that was given none."""
        self.out_dir = String()
        self.name = String()
        self.bundle_version = String()
        self.os_version = String()
        self.trees = List[Pair]()
        self.licenses = List[Pair]()
        self.source_urls = List[Pair]()
        self.annotations = List[Pair]()
        self.entrypoints = List[Pair]()
        self.env = List[EnvFlag]()
        self.locked_env = List[String]()
        self.system_path = False
        self.writable_trees = List[String]()
        self.reads = List[ReadGrantKind]()
        self.network = NetworkLevel.Off


struct PushArgs(Copyable, Movable):
    """The flags of `push`."""

    var source: LayoutArgs
    """The layout and manifest to push."""
    var to: String
    """Where: `REGISTRY/REPOSITORY:TAG`."""
    var user: Optional[String]
    """The user the registry's token realm is asked for a push token as."""
    var password_file: Optional[String]
    """A file that holds the password or token of `user`."""
    var plain_http: Bool
    """Push over plain http (a registry on this machine)."""

    def __init__(out self, source: LayoutArgs, to: String, user: Optional[String], password_file: Optional[String], plain_http: Bool):
        """The flags of a push."""
        self.source = source.copy()
        self.to = to.copy()
        self.user = user.copy()
        self.password_file = password_file.copy()
        self.plain_http = plain_http


struct VerifyArgs(Copyable, Movable):
    """The flags of `verify`."""

    var source: LayoutArgs
    """The layout and manifest to check."""
    var scratch: String
    """A directory to make and extract the layers into."""

    def __init__(out self, source: LayoutArgs, scratch: String):
        """The flags of a verify."""
        self.source = source.copy()
        self.scratch = scratch.copy()


struct Command(Movable):
    """The command a command line names: `verb` is `PACK`, `INSPECT`, `VERIFY` or `PUSH`, and the field of that verb
    is the one that holds its flags."""

    var verb: Int
    """Which command."""
    var pack: PackArgs
    """The flags of `pack` (empty for another verb)."""
    var layout: LayoutArgs
    """The flags of `inspect` (and the layout of the other verbs that read one)."""
    var verify: Optional[VerifyArgs]
    """The flags of `verify`."""
    var push: Optional[PushArgs]
    """The flags of `push`."""

    def __init__(out self, verb: Int):
        """A command of `verb` with no flags."""
        self.verb = verb
        self.pack = PackArgs()
        self.layout = LayoutArgs(String(), None)
        self.verify = None
        self.push = None


# --- the scanner -----------------------------------------------------------------

comptime _FLAG = 0
comptime _TEXT = 1
comptime _PAIR = 2
comptime _ENV = 3
comptime _READ = 4
comptime _NETWORK = 5


@fieldwise_init
struct _Spec(Copyable, Movable):
    """One flag of a verb: its long name, the name of its value (empty for a switch), what its value is, and whether
    it may be given more than once."""

    var long: String
    var value: String
    var kind: Int
    var multi: Bool

    def shown(self) -> String:
        """The flag as clap names it in a refusal: `--out <OUT>`."""
        if self.value.byte_length() == 0:
            return "--" + self.long
        return "--" + self.long + " <" + self.value + ">"


struct _Collected(Movable):
    """What a scan took from the command line: by the index of the flag in the verb's table."""

    var seen: List[Int]
    var texts: List[String]
    var text_spec: List[Int]
    var pairs: List[Pair]
    var pair_spec: List[Int]
    var envs: List[EnvFlag]
    var reads: List[ReadGrantKind]
    var networks: List[NetworkLevel]
    var layouts: List[String]

    def __init__(out self):
        self.seen = List[Int]()
        self.texts = List[String]()
        self.text_spec = List[Int]()
        self.pairs = List[Pair]()
        self.pair_spec = List[Int]()
        self.envs = List[EnvFlag]()
        self.reads = List[ReadGrantKind]()
        self.networks = List[NetworkLevel]()
        self.layouts = List[String]()

    def given(self, spec: Int) -> Bool:
        """Whether the flag was given."""
        for s in self.seen:
            if s == spec:
                return True
        return False

    def text(self, spec: Int) -> Optional[String]:
        """The value of a flag given once."""
        for i in range(len(self.texts)):
            if self.text_spec[i] == spec:
                return Optional[String](self.texts[i].copy())
        return None

    def required_text(self, spec: Int) -> String:
        """The value of a flag that must have been given (empty if it was not)."""
        return self.text(spec).or_else(String())

    def texts_of(self, spec: Int) -> List[String]:
        """The values of a flag given any number of times, in order."""
        var out = List[String]()
        for i in range(len(self.texts)):
            if self.text_spec[i] == spec:
                out.append(self.texts[i].copy())
        return out^

    def pairs_of(self, spec: Int) -> List[Pair]:
        """The `NAME=VALUE` values of a flag, in order."""
        var out = List[Pair]()
        for i in range(len(self.pairs)):
            if self.pair_spec[i] == spec:
                out.append(self.pairs[i].copy())
        return out^


def _pair(text: String, mut reason: String) -> Optional[Pair]:
    """`NAME=VALUE` split at its first `=`; clap's reason when there is none."""
    var parts = text.split("=", 1)
    if len(parts) < 2:
        reason = "expected NAME=VALUE"
        return None
    return Optional[Pair](Pair(String(parts[0]), String(parts[1])))


def _names_of(names: List[String]) -> String:
    """`` `a`, `b`, `c` ``: the names serde lists for an enum."""
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += "`" + names[i] + "`"
    return out^


def _env_flag(text: String, mut reason: String) -> Optional[EnvFlag]:
    """`OP:NAME=VALUE`; the reason when it is not that or the op is no op."""
    var shape = "expected OP:NAME=VALUE"
    var halves = text.split("=", 1)
    if len(halves) < 2:
        reason = shape
        return None
    var op_and_name = String(halves[0]).split(":", 1)
    if len(op_and_name) < 2:
        reason = shape
        return None
    var op = EnvOp.Set
    try:
        op = EnvOp.parse(String(op_and_name[0]))
    except:
        var names = List[String]()
        for each in EnvOp.all():
            names.append(String(each.as_str()))
        reason = "unknown variant `" + String(op_and_name[0]) + "`, expected one of " + _names_of(names)
        return None
    return Optional[EnvFlag](EnvFlag(op, String(op_and_name[1]), String(halves[1])))


def _read_kind(text: String, mut reason: String) -> Optional[ReadGrantKind]:
    try:
        return Optional[ReadGrantKind](ReadGrantKind.parse(text))
    except:
        var names = List[String]()
        for each in ReadGrantKind.all():
            names.append(String(each.as_str()))
        reason = "unknown variant `" + text + "`, expected one of " + _names_of(names)
        return None


def _network_level(text: String, mut reason: String) -> Optional[NetworkLevel]:
    try:
        return Optional[NetworkLevel](NetworkLevel.parse(text))
    except:
        var names = List[String]()
        for each in NetworkLevel.all():
            names.append(String(each.as_str()))
        reason = "unknown variant `" + text + "`, expected one of " + _names_of(names)
        return None


def _scan(
    specs: List[_Spec],
    takes_layout: Bool,
    args: List[String],
    page: String,
    usage: String,
) raises Early -> _Collected:
    """Reads the flags and the layout of `args` (the words after the verb) against the verb's table `specs`."""
    var got = _Collected()
    var after_dashes = False
    var i = 0
    while i < len(args):
        var arg = args[i].copy()
        i += 1
        if after_dashes or not arg.startswith("-") or arg == "-":
            if not takes_layout or len(got.layouts) == 1:
                raise Early.refused("unexpected argument '" + arg + "' found", usage)
            got.layouts.append(arg^)
            continue
        if arg == "--":
            after_dashes = True
            continue
        if arg == "-h" or arg == "--help":
            raise Early.page(page)
        if not arg.startswith("--"):
            raise Early.refused("unexpected argument '" + arg + "' found", usage)
        var body = String(arg[byte=2 : arg.byte_length()])
        var halves = body.split("=", 1)
        var name = String(halves[0])
        var found = -1
        for k in range(len(specs)):
            if specs[k].long == name:
                found = k
        if found < 0:
            raise Early.refused("unexpected argument '" + arg + "' found", usage)
        var spec = specs[found].copy()
        if got.given(found) and not spec.multi:
            raise Early.refused("the argument '" + spec.shown() + "' cannot be used multiple times", usage)
        if spec.kind == _FLAG:
            if len(halves) > 1:
                raise Early.refused(
                    "unexpected value '" + String(halves[1]) + "' for '" + spec.shown() + "' found; no more were expected",
                    usage,
                )
            got.seen.append(found)
            continue
        var value = String()
        if len(halves) > 1:
            value = String(halves[1])
        elif i < len(args) and (not args[i].startswith("-") or args[i] == "-"):
            value = args[i].copy()
            i += 1
        else:
            raise Early.refused("a value is required for '" + spec.shown() + "' but none was supplied", String())
        var reason = String()
        if spec.kind == _TEXT:
            got.texts.append(value.copy())
            got.text_spec.append(found)
        elif spec.kind == _PAIR:
            var pair = _pair(value, reason)
            if pair:
                got.pairs.append(pair.take())
                got.pair_spec.append(found)
        elif spec.kind == _ENV:
            var env = _env_flag(value, reason)
            if env:
                got.envs.append(env.take())
        elif spec.kind == _READ:
            var kind = _read_kind(value, reason)
            if kind:
                got.reads.append(kind.value())
        else:
            var level = _network_level(value, reason)
            if level:
                got.networks.append(level.value())
        if reason.byte_length() > 0:
            raise Early.refused("invalid value '" + value + "' for '" + spec.shown() + "': " + reason, String())
        got.seen.append(found)
    return got^


def _required(lines: List[String], usage: String) raises Early:
    """Refuses the command line that lacks `lines` (each `  --flag <VALUE>` or `  <LAYOUT>`)."""
    if len(lines) > 0:
        var text = "the following required arguments were not provided:"
        for line in lines:
            text += "\n  " + line
        raise Early.refused(text, usage)


def _layout_args(got: _Collected, digest: Optional[String]) -> LayoutArgs:
    return LayoutArgs(got.layouts[0], digest)


def _parse_pack(args: List[String]) raises Early -> Command:
    var specs = List[_Spec]()
    specs.append(_Spec("out", "OUT", _TEXT, False))
    specs.append(_Spec("name", "NAME", _TEXT, False))
    specs.append(_Spec("bundle-version", "BUNDLE_VERSION", _TEXT, False))
    specs.append(_Spec("os-version", "OS_VERSION", _TEXT, False))
    specs.append(_Spec("tree", "NAME=DIR", _PAIR, True))
    specs.append(_Spec("license", "NAME=SPDX", _PAIR, True))
    specs.append(_Spec("source-url", "NAME=URL", _PAIR, True))
    specs.append(_Spec("annotation", "KEY=VALUE", _PAIR, True))
    specs.append(_Spec("entrypoint", "NAME=PATH", _PAIR, True))
    specs.append(_Spec("env", "OP:NAME=VALUE", _ENV, True))
    specs.append(_Spec("lock-env", "NAME", _TEXT, True))
    specs.append(_Spec("system-path", "", _FLAG, False))
    specs.append(_Spec("writable-tree", "NAME", _TEXT, True))
    specs.append(_Spec("read", "KIND", _READ, True))
    specs.append(_Spec("network", "NETWORK", _NETWORK, False))
    var got = _scan(specs, False, args, String(PAGE_PACK), _PACK_USAGE)
    var missing = List[String]()
    for k in range(4):
        if not got.given(k):
            missing.append(specs[k].shown())
    _required(missing, _PACK_MISSING_USAGE)
    var command = Command(PACK)
    command.pack.out_dir = got.required_text(0)
    command.pack.name = got.required_text(1)
    command.pack.bundle_version = got.required_text(2)
    command.pack.os_version = got.required_text(3)
    command.pack.trees = got.pairs_of(4)
    command.pack.licenses = got.pairs_of(5)
    command.pack.source_urls = got.pairs_of(6)
    command.pack.annotations = got.pairs_of(7)
    command.pack.entrypoints = got.pairs_of(8)
    command.pack.env = got.envs.copy()
    command.pack.locked_env = got.texts_of(10)
    command.pack.system_path = got.given(11)
    command.pack.writable_trees = got.texts_of(12)
    command.pack.reads = got.reads.copy()
    if len(got.networks) > 0:
        command.pack.network = got.networks[0]
    return command^


def _digest_spec() -> _Spec:
    return _Spec("digest", "DIGEST", _TEXT, False)


def _parse_inspect(args: List[String]) raises Early -> Command:
    var specs = List[_Spec]()
    specs.append(_digest_spec())
    var got = _scan(specs, True, args, String(PAGE_INSPECT), _INSPECT_USAGE)
    var missing = List[String]()
    if len(got.layouts) == 0:
        missing.append("<LAYOUT>")
    _required(missing, "Usage: js-bundle inspect <LAYOUT>")
    var command = Command(INSPECT)
    command.layout = _layout_args(got, got.text(0))
    return command^


def _parse_verify(args: List[String]) raises Early -> Command:
    var specs = List[_Spec]()
    specs.append(_digest_spec())
    specs.append(_Spec("scratch", "SCRATCH", _TEXT, False))
    var got = _scan(specs, True, args, String(PAGE_VERIFY), _VERIFY_USAGE)
    var missing = List[String]()
    if not got.given(1):
        missing.append(specs[1].shown())
    if len(got.layouts) == 0:
        missing.append("<LAYOUT>")
    _required(missing, "Usage: js-bundle verify --scratch <SCRATCH> <LAYOUT>")
    var command = Command(VERIFY)
    command.verify = Optional[VerifyArgs](VerifyArgs(_layout_args(got, got.text(0)), got.required_text(1)))
    return command^


def _parse_push(args: List[String]) raises Early -> Command:
    var specs = List[_Spec]()
    specs.append(_digest_spec())
    specs.append(_Spec("to", "TO", _TEXT, False))
    specs.append(_Spec("user", "USER", _TEXT, False))
    specs.append(_Spec("password-file", "PASSWORD_FILE", _TEXT, False))
    specs.append(_Spec("plain-http", "", _FLAG, False))
    var got = _scan(specs, True, args, String(PAGE_PUSH), _PUSH_USAGE)
    var missing = List[String]()
    var usage = "Usage: js-bundle push --to <TO>"
    if not got.given(1):
        missing.append(specs[1].shown())
    # `--user` and `--password-file` need each other: the one given comes first in the usage, the one it asks for
    # after it.
    if got.given(2) and not got.given(3):
        missing.append(specs[3].shown())
        usage += " " + specs[2].shown() + " " + specs[3].shown()
    if got.given(3) and not got.given(2):
        missing.append(specs[2].shown())
        usage += " " + specs[3].shown() + " " + specs[2].shown()
    if len(got.layouts) == 0:
        missing.append("<LAYOUT>")
    _required(missing, usage + " <LAYOUT>")
    var command = Command(PUSH)
    command.push = Optional[PushArgs](
        PushArgs(_layout_args(got, got.text(0)), got.required_text(1), got.text(2), got.text(3), got.given(4))
    )
    return command^


def parse_command(args: List[String]) raises Early -> Command:
    """The command the words after the program's name name. Raises an `Early` for the help, the version and every
    command line clap refuses."""
    if len(args) == 0:
        raise Early(String(PAGE_TOP_SHORT), 2, False)
    var first = args[0].copy()
    if first == "-h":
        raise Early.page(String(PAGE_TOP_SHORT))
    if first == "--help":
        raise Early.page(String(PAGE_TOP))
    if first == "-V" or first == "--version":
        raise Early.page("js-bundle " + VERSION + "\n")
    if first.startswith("-"):
        raise Early.refused("unexpected argument '" + first + "' found", _TOP_USAGE)
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(args[i].copy())
    if first == "help":
        if len(rest) == 0:
            raise Early.page(String(PAGE_TOP))
        first = rest[0].copy()
        rest = List[String]()
        rest.append("--help")
    if first == "pack":
        return _parse_pack(rest)
    if first == "inspect":
        return _parse_inspect(rest)
    if first == "verify":
        return _parse_verify(rest)
    if first == "push":
        return _parse_push(rest)
    raise Early.refused("unrecognized subcommand '" + first + "'", _TOP_USAGE)
