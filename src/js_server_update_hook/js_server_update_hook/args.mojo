# =============================================================================
# args.mojo: the command line of the hook:
# `js-lease-server update-hook [--name=value ...] <step> [<artifact>] --params <file>`.
#
# Ports crates/js-lease-server/src/update_hook/args.rs. The updater runs
# `<executable> <hook_args> <step> [args]`; this parses what follows the verb:
# the flags the declaration's `hook_args` put before the step (`Flags`), the
# step, the staged release directory (`prepare` only) and the file of the
# `[hook.params]` table, which every step needs. Flags only: no value comes from
# the environment. The flags carry the text values the hook needs, because the
# host updater refuses a string in the `[hook.params]` of a hook that runs as
# root: `--release-link`, `--unit`, `--store` and `--healthz-url` (only plain
# HTTP to a loopback address and port).
#
# Differences from the Rust code:
# - `ArgsError` is one struct with a `kind` and the word it carries; its text
#   is the Rust error's `Display`, with a word quoted as Rust's `{:?}` quotes it;
# - a word is a `String`, which is text, so there is no word that is not UTF-8
#   to refuse (the Rust code refuses a flag word that is not UTF-8 and keeps the
#   bytes of the paths);
# - the address of `--healthz-url` is kept as the text after `http://`
#   (`127.0.0.1:7878`, `[::1]:80`), which is what a socket address prints as;
#   it is checked with komira's `parse_sock_addr`, which takes the grammar of
#   Rust's `SocketAddr` parser.
# =============================================================================

from hostkeeper_hook import Step, UnknownStep
from net.dns import IpAddr
from net.tcp import parse_sock_addr

from .paths import is_absolute

comptime RELEASE_LINK_FLAG = "--release-link"
"""`--release-link`."""
comptime UNIT_FLAG = "--unit"
"""`--unit`."""
comptime STORE_FLAG = "--store"
"""`--store`."""
comptime HEALTHZ_URL_FLAG = "--healthz-url"
"""`--healthz-url`."""
comptime DEFAULT_UNIT = "js-lease-server.service"
"""The unit `--unit` names when it is absent."""


def quoted(word: String) -> String:
    """`word` in double quotes as Rust's `{:?}` writes a string."""
    var line = String(UnknownStep(word.copy()))
    return String(line[byte = String("unknown step ").byte_length() :])


struct ArgsError(Copyable, Equatable, Movable, Writable):
    """Why a command line was refused. `kind` is one of the constants of this
    struct, `word` what the kind carries (the unknown step, the unexpected
    argument, the flag's name or the value refused)."""

    comptime MISSING_STEP: UInt8 = 0
    """Nothing follows the verb."""
    comptime UNKNOWN_STEP: UInt8 = 1
    """The first word is not one of the five steps."""
    comptime MISSING_ARTIFACT: UInt8 = 2
    """`prepare` without the staged release directory."""
    comptime UNEXPECTED: UInt8 = 3
    """An argument the step does not take."""
    comptime MISSING_PARAMS_FILE: UInt8 = 4
    """`--params` is the last word."""
    comptime DUPLICATE_PARAMS: UInt8 = 5
    """`--params` twice."""
    comptime MISSING_PARAMS: UInt8 = 6
    """No `--params`."""
    comptime UNKNOWN_FLAG: UInt8 = 7
    """A word before the step that is not one of the flags."""
    comptime FLAG_VALUE: UInt8 = 8
    """A flag before the step without `=value`, or with an empty value."""
    comptime DUPLICATE_FLAG: UInt8 = 9
    """A flag before the step given twice."""
    comptime RELATIVE_FLAG: UInt8 = 10
    """A flag that names a path was given one that is not absolute."""
    comptime BAD_UNIT: UInt8 = 11
    """`--unit` is not a unit name: it holds a `/` or starts with `-`."""
    comptime BAD_HEALTHZ_URL: UInt8 = 12
    """`--healthz-url` is not `http://` and a loopback address with a port."""

    var kind: UInt8
    """Which refusal."""
    var word: String
    """What the kind carries; empty for the kinds that carry nothing."""

    def __init__(out self, kind: UInt8, var word: String):
        self.kind = kind
        self.word = word^

    @staticmethod
    def missing_step() -> ArgsError:
        """Nothing follows the verb."""
        return ArgsError(Self.MISSING_STEP, String())

    @staticmethod
    def unknown_step(var word: String) -> ArgsError:
        """The first word `word` is not a step."""
        return ArgsError(Self.UNKNOWN_STEP, word^)

    @staticmethod
    def missing_artifact() -> ArgsError:
        """`prepare` without its directory."""
        return ArgsError(Self.MISSING_ARTIFACT, String())

    @staticmethod
    def unexpected(var word: String) -> ArgsError:
        """The argument `word` is not taken by the step."""
        return ArgsError(Self.UNEXPECTED, word^)

    @staticmethod
    def missing_params_file() -> ArgsError:
        """`--params` is the last word."""
        return ArgsError(Self.MISSING_PARAMS_FILE, String())

    @staticmethod
    def duplicate_params() -> ArgsError:
        """`--params` twice."""
        return ArgsError(Self.DUPLICATE_PARAMS, String())

    @staticmethod
    def missing_params() -> ArgsError:
        """No `--params`."""
        return ArgsError(Self.MISSING_PARAMS, String())

    @staticmethod
    def unknown_flag(var word: String) -> ArgsError:
        """The word `word` before the step is not a flag."""
        return ArgsError(Self.UNKNOWN_FLAG, word^)

    @staticmethod
    def flag_value(var name: String) -> ArgsError:
        """The flag `name` has no value."""
        return ArgsError(Self.FLAG_VALUE, name^)

    @staticmethod
    def duplicate_flag(var name: String) -> ArgsError:
        """The flag `name` was given twice."""
        return ArgsError(Self.DUPLICATE_FLAG, name^)

    @staticmethod
    def relative_flag(var name: String) -> ArgsError:
        """The path flag `name` was given a relative path."""
        return ArgsError(Self.RELATIVE_FLAG, name^)

    @staticmethod
    def bad_unit(var value: String) -> ArgsError:
        """`--unit` was given `value`, which is not a unit name."""
        return ArgsError(Self.BAD_UNIT, value^)

    @staticmethod
    def bad_healthz_url(var value: String) -> ArgsError:
        """`--healthz-url` was given `value`."""
        return ArgsError(Self.BAD_HEALTHZ_URL, value^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.word == other.word

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust error's `Display`."""
        var k = self.kind
        if k == Self.MISSING_STEP:
            writer.write("no step given")
        elif k == Self.UNKNOWN_STEP:
            writer.write("unknown step ", quoted(self.word))
        elif k == Self.MISSING_ARTIFACT:
            writer.write("prepare needs the staged release directory")
        elif k == Self.UNEXPECTED:
            writer.write("unexpected argument ", quoted(self.word))
        elif k == Self.MISSING_PARAMS_FILE:
            writer.write("--params needs a file")
        elif k == Self.DUPLICATE_PARAMS:
            writer.write("--params given twice")
        elif k == Self.MISSING_PARAMS:
            writer.write("--params <file> is required")
        elif k == Self.UNKNOWN_FLAG:
            writer.write("unknown flag ", quoted(self.word), " before the step")
        elif k == Self.FLAG_VALUE:
            writer.write(
                self.word, " needs a value, written ", self.word, "=<value>"
            )
        elif k == Self.DUPLICATE_FLAG:
            writer.write(self.word, " given twice")
        elif k == Self.RELATIVE_FLAG:
            writer.write(self.word, " must be an absolute path")
        elif k == Self.BAD_UNIT:
            writer.write("--unit ", quoted(self.word), " is not a unit name")
        else:
            writer.write(
                "--healthz-url ",
                quoted(self.word),
                " must be http:// and a loopback address and port, such as"
                " http://127.0.0.1:7878",
            )


def _is_loopback(ip: IpAddr) -> Bool:
    """Whether `ip` is 127.0.0.0/8 or `::1`."""
    if ip.is_ipv4():
        # The address is in network byte order: its first octet is the first
        # byte in memory, which is the low byte of the word on this host.
        return (ip.v4_be & 0xFF) == 127
    for i in range(15):
        if ip.v6[i] != 0:
            return False
    return ip.v6[15] == 1


def healthz_address(value: String) raises ArgsError -> String:
    """`value` as `http://` and a loopback address with a port that is not 0,
    nothing after it. The address, as the text after `http://`.

    Raises `ArgsError.BAD_HEALTHZ_URL` for anything else."""
    if value.startswith("http://"):
        var rest = String(value[byte = String("http://").byte_length() :])
        try:
            var addr = parse_sock_addr(rest)
            if _is_loopback(addr.ip) and addr.port != 0:
                return rest^
        except:
            pass
    raise ArgsError.bad_healthz_url(value.copy())


def _fill(
    mut slot: Optional[String], name: String, var value: String
) raises ArgsError:
    """Puts `value` in `slot`, which must be empty."""
    if slot:
        raise ArgsError.duplicate_flag(name)
    slot = Optional[String](value^)


def _absolute(name: String, value: String) raises ArgsError -> String:
    """`value` as an absolute path."""
    if not is_absolute(value):
        raise ArgsError.relative_flag(name)
    return value.copy()


def _unit(value: String) raises ArgsError -> String:
    """`value` as a unit name: no `/`, and not read as an option."""
    if "/" in value or value.startswith("-"):
        raise ArgsError.bad_unit(value.copy())
    return value.copy()


struct Flags(Copyable, Movable):
    """The values given as flags before the step. Each is none when its flag
    is absent."""

    var release_link: Optional[String]
    """`--release-link`, an absolute path."""
    var unit: Optional[String]
    """`--unit`."""
    var store: Optional[String]
    """`--store`, an absolute path."""
    var healthz: Optional[String]
    """`--healthz-url`: the loopback address it names, as `host:port`."""

    def __init__(out self):
        self.release_link = None
        self.unit = None
        self.store = None
        self.healthz = None

    def take(mut self, word: String) raises ArgsError:
        """Takes one word that comes before the step: `--name=value`, a name
        above and a value that is not empty.

        Raises `UNKNOWN_FLAG` for another name, `FLAG_VALUE` for a flag with no
        `=value` or an empty one, `DUPLICATE_FLAG` for a flag given twice, and
        the refusal of the value's own shape."""
        var name = word.copy()
        var value = String()
        var at = word.find("=").or_else(-1)
        if at >= 0:
            name = String(word[byte=0:at])
            value = String(word[byte = at + 1 :])
        if (
            name != RELEASE_LINK_FLAG
            and name != UNIT_FLAG
            and name != STORE_FLAG
            and name != HEALTHZ_URL_FLAG
        ):
            raise ArgsError.unknown_flag(word.copy())
        if value.byte_length() == 0:
            raise ArgsError.flag_value(name^)
        if name == RELEASE_LINK_FLAG:
            _fill(self.release_link, name, _absolute(name, value))
        elif name == UNIT_FLAG:
            _fill(self.unit, name, _unit(value))
        elif name == STORE_FLAG:
            _fill(self.store, name, _absolute(name, value))
        else:
            _fill(self.healthz, name, healthz_address(value))

    def unit_or_default(self) -> String:
        """The unit: `--unit`, or `DEFAULT_UNIT`."""
        if self.unit:
            return self.unit.value()
        return String(DEFAULT_UNIT)


struct Invocation(Copyable, Movable):
    """The step a hook was asked to run, with its arguments."""

    var flags: Flags
    """The flags before the step."""
    var step: Step
    """The step."""
    var artifact: Optional[String]
    """The staged release directory: given to `prepare` and to no other step."""
    var params: String
    """The file of the `[hook.params]` table."""

    def __init__(
        out self,
        var flags: Flags,
        step: Step,
        var artifact: Optional[String],
        var params: String,
    ):
        self.flags = flags^
        self.step = step
        self.artifact = artifact^
        self.params = params^

    @staticmethod
    def parse(args: List[String]) raises ArgsError -> Invocation:
        """Parses the arguments that follow the verb: the flags, then the
        step.

        Raises `ArgsError` for a flag that is unknown, repeated or without a
        value, an unknown step, a missing or extra argument, or a missing
        `--params`."""
        var flags = Flags()
        var at = 0
        while True:
            if at >= len(args):
                raise ArgsError.missing_step()
            if not args[at].startswith("--"):
                break
            flags.take(args[at])
            at += 1
        var step: Step
        try:
            step = Step.parse(args[at])
        except e:
            raise ArgsError.unknown_step(e.word.copy())
        at += 1
        var artifact = Optional[String]()
        var params = Optional[String]()
        while at < len(args):
            var arg = args[at]
            at += 1
            if arg == "--params":
                if at >= len(args):
                    raise ArgsError.missing_params_file()
                if params:
                    raise ArgsError.duplicate_params()
                params = Optional[String](args[at])
                at += 1
            elif step == Step.PREPARE and not artifact:
                artifact = Optional[String](arg^)
            else:
                raise ArgsError.unexpected(arg^)
        if step == Step.PREPARE and not artifact:
            raise ArgsError.missing_artifact()
        if not params:
            raise ArgsError.missing_params()
        return Invocation(flags^, step, artifact^, params.take())
