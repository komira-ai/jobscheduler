# =============================================================================
# run.mojo: what runs from a job's image, on either platform (`RunSpec`), and
# the legacy native body (`NativeSpec`), and the one set of checks of both.
#
# The port of crates/js-agent-wire/src/run.rs and the structs and
# `NativeSpec::validate` of native.rs. The body holds the fields of the legacy
# `NativeSpec` with the same bounds; both are checked by the one
# implementation here (`RunSpec.check`), and only the field names a refusal
# reports differ (`RUN` for `run.*`, `NATIVE` for `native.*`).
#
# Differs from Rust:
#   - the two `From` impls are `RunSpec.from_native(n)` and
#     `NativeSpec.from_run(r)`;
#   - `RunSpec.validate` is `self.check(RUN)`, `NativeSpec.validate` is
#     `RunSpec.from_native(self).check(NATIVE)` and then the declared ports;
#   - `native::check_job` needs `JobSpec` and is ported with it.
# =============================================================================

from json import JsonValue
from js_types import PortMap, TextMap
from js_types.path import absolute, disjoint, relative

from .check import At, count, ident_byte, path_rule, token_of
from .check import args as check_args
from .codec import (
    DecodeError,
    Sep,
    begin_array,
    begin_object,
    def_bool,
    def_items,
    def_string,
    def_strings,
    def_text_map,
    def_value,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    put_bool,
    put_string,
    put_strings,
    put_text_map,
    req_string,
)
from .env import check_env
from .error import Rule, ValidationError
from .limits import MAX_INPUTS, MAX_OUTPUTS
from .native import (
    BUNDLE_ENTRYPOINT_MAX,
    BUNDLE_PROGRAM_PREFIX,
    INPUT_STAGE,
    INPUT_TREE,
    InputRef,
    NetworkLevel,
    OutputSpec,
    Placement,
)
from .network import NATIVE_PORTS, check_ports, read_port_maps, write_port_maps
from .refusal import INVALID_JOB, INVALID_PROGRAM

from .vocab import Mount


@fieldwise_init
struct Names(ImplicitlyCopyable, Copyable, Movable):
    """The field names the checks of a body report under."""

    var program: StaticString
    var args: StaticString
    var env: StaticString
    var cwd: StaticString
    var inputs: StaticString
    var outputs: StaticString


# The names of a `RunSpec`'s fields.
comptime RUN = Names("run.program", "run.args", "run.env", "run.cwd", "run.inputs", "run.outputs")

# The names of a `NativeSpec`'s fields.
comptime NATIVE = Names(
    "native.program", "native.args", "native.env", "native.cwd", "native.inputs", "native.outputs"
)


def _put_inputs(mut buf: List[UInt8], mut sep: Sep, inputs: List[InputRef]):
    """The member `inputs`: an array of input objects."""
    member(buf, sep, "inputs")
    var inner = begin_array(buf)
    for input in inputs:
        item(buf, inner)
        input.write_json(buf)
    end_array(buf)


def _put_outputs(mut buf: List[UInt8], mut sep: Sep, outputs: List[OutputSpec]):
    """The member `outputs`: an array of output objects."""
    member(buf, sep, "outputs")
    var inner = begin_array(buf)
    for output in outputs:
        item(buf, inner)
        output.write_json(buf)
    end_array(buf)


struct RunSpec(Copyable, Movable, Equatable):
    """The program a job's image runs, and what it is given: the fields of
    `NativeSpec` beside a non-empty image. Everything but `program` may be
    left out on the wire."""

    # The program: an absolute path with no empty, `.` or `..` part, at most
    # `MAX_PROGRAM_LEN` bytes. Or `@bundle/<entrypoint>`, the name of an
    # entrypoint (`[A-Za-z0-9._+-]`, the first a letter or digit, at most
    # `BUNDLE_ENTRYPOINT_MAX` bytes) of the bundle the job's image resolves
    # to; no `bundle` field names it.
    var program: String
    # The arguments after the program: at most `MAX_ARGS` entries, no NUL,
    # bounded as the `args` of a container job are.
    var args: List[String]
    # The environment, literal and not secret: at most `MAX_ENV` entries, a
    # name `[A-Za-z_][A-Za-z0-9_]*` that is not reserved, a value with no NUL.
    var env: TextMap
    # The working directory: relative to the exec root, as a mount's `rel`,
    # or empty for the exec root itself.
    var cwd: String
    # What appears in the run directory: at most `MAX_INPUTS`, no two at one
    # `dest` and none below another's `dest`, compared without regard to
    # case.
    var inputs: List[InputRef]
    # What to collect at the end: at most `MAX_OUTPUTS`, none twice, none
    # below or above another output or an input `dest`, compared without
    # regard to case.
    var outputs: List[OutputSpec]
    # The most network the job may use. Absent means none.
    var network: NetworkLevel
    # Whether the job may mount a file system at a directory strictly below
    # its own run directory. Absent and left out when false; a server sends
    # it only to a host that reports `LOCAL_MOUNTS`.
    var local_mounts: Bool

    def __init__(
        out self,
        var program: String,
        var args: List[String] = List[String](),
        var env: TextMap = TextMap(),
        var cwd: String = String(),
        var inputs: List[InputRef] = List[InputRef](),
        var outputs: List[OutputSpec] = List[OutputSpec](),
        network: NetworkLevel = NetworkLevel.Off,
        local_mounts: Bool = False,
    ):
        self.program = program^
        self.args = args^
        self.env = env^
        self.cwd = cwd^
        self.inputs = inputs^
        self.outputs = outputs^
        self.network = network
        self.local_mounts = local_mounts

    @staticmethod
    def from_native(native: NativeSpec) -> Self:
        """The run of a native body. Its declared ports are not kept: a run
        has no field for them, and `NativeSpec.validate` checks them on its
        own. (Rust `From<NativeSpec> for RunSpec`.)"""
        return Self(
            native.program.copy(),
            native.args.copy(),
            native.env.copy(),
            native.cwd.copy(),
            native.inputs.copy(),
            native.outputs.copy(),
            native.network,
            native.local_mounts,
        )

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `program` is required, every other member takes
        its default when absent; an unknown member is ignored."""
        expect_object(v, "RunSpec")
        var inputs = List[InputRef]()
        var input_items = def_items(v, "inputs")
        for x in input_items:
            inputs.append(InputRef.from_json(x))
        var outputs = List[OutputSpec]()
        var output_items = def_items(v, "outputs")
        for x in output_items:
            outputs.append(OutputSpec.from_json(x))
        var network = NetworkLevel.Off
        var given = def_value(v, "network")
        if given:
            network = NetworkLevel.from_json(given.value())
        return Self(
            req_string(v, "program"),
            def_strings(v, "args"),
            def_text_map(v, "env"),
            def_string(v, "cwd"),
            inputs^,
            outputs^,
            network,
            def_bool(v, "local_mounts"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object: the members in declaration order, `local_mounts`
        only when true."""
        var sep = begin_object(buf)
        self._write_members(buf, sep)
        end_object(buf)

    def _write_members(self, mut buf: List[UInt8], mut sep: Sep):
        """The members of the body, as `NativeSpec` writes them too."""
        put_string(buf, sep, "program", self.program)
        put_strings(buf, sep, "args", self.args)
        put_text_map(buf, sep, "env", self.env)
        put_string(buf, sep, "cwd", self.cwd)
        _put_inputs(buf, sep, self.inputs)
        _put_outputs(buf, sep, self.outputs)
        put_string(buf, sep, "network", String(self.network.name()))
        if self.local_mounts:
            put_bool(buf, sep, "local_mounts", True)

    def validate(self) raises ValidationError:
        """Checks the body alone, without the job around it."""
        self.check(RUN)

    def check(self, names: Names) raises ValidationError:
        """The checks of a body, reporting under `names`: those of a run, and
        of the legacy native body (`NativeSpec.validate`)."""
        self._check_program(At(names.program, INVALID_PROGRAM))
        check_args(At(names.args, INVALID_JOB), self.args)
        check_env(names.env, self.env)
        _rel_path(At(names.cwd, INVALID_JOB), self.cwd, True)
        self._check_inputs(At(names.inputs, INVALID_JOB))
        self._check_outputs(At(names.outputs, INVALID_JOB))

    def _check_program(self, at: At) raises ValidationError:
        """`@bundle/<entrypoint>` as a token of `[A-Za-z0-9._+-]`, or an
        absolute path in normal form."""
        if self.program.startswith(BUNDLE_PROGRAM_PREFIX):
            var entrypoint = String(self.program[byte = BUNDLE_PROGRAM_PREFIX.byte_length() :])
            token_of(at, entrypoint, BUNDLE_ENTRYPOINT_MAX, _entrypoint_all(entrypoint))
            return
        try:
            absolute(self.program)
        except fault:
            raise at.fail(path_rule(fault))

    def _check_inputs(self, at: At) raises ValidationError:
        """At most `MAX_INPUTS`, each input's `dest` and source, and no two
        `dest` equal or nested."""
        count(at, len(self.inputs), MAX_INPUTS)
        for input in self.inputs:
            _check_input(at, input)
        var dests = List[String]()
        for input in self.inputs:
            dests.append(input.dest.copy())
        _disjoint(at, dests)

    def _check_outputs(self, at: At) raises ValidationError:
        """At most `MAX_OUTPUTS`, each path relative, and no output equal to,
        nested in or containing another output or an input `dest`: the job
        would write into a staged input, or two collection rules would claim
        one path."""
        count(at, len(self.outputs), MAX_OUTPUTS)
        for output in self.outputs:
            _rel_path(at, output.path, False)
        var paths = List[String]()
        for input in self.inputs:
            paths.append(input.dest.copy())
        for output in self.outputs:
            paths.append(output.path.copy())
        _disjoint(at, paths)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.program == other.program
            and self.args == other.args
            and self.env == other.env
            and self.cwd == other.cwd
            and self.inputs == other.inputs
            and self.outputs == other.outputs
            and self.network == other.network
            and self.local_mounts == other.local_mounts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct NativeSpec(Copyable, Movable, Equatable):
    """The body of a native start: a program run on the host as an
    unprivileged user, in a run directory the agent makes. Everything but
    `program` may be left out on the wire. The fields beside `ports` are
    those of `RunSpec` (see there for their bounds)."""

    # The program: an absolute path, or `@bundle/<entrypoint>`, which the
    # agent resolves from the job's bundle (the job then has a `bundle`, or
    # it is refused).
    var program: String
    # The arguments after the program.
    var args: List[String]
    # The environment, literal and not secret. A value may hold a newline or
    # other control characters, so whatever logs the environment must escape
    # them.
    var env: TextMap
    # The working directory: relative to the exec root, or empty.
    var cwd: String
    # What appears in the run directory.
    var inputs: List[InputRef]
    # What to collect at the end.
    var outputs: List[OutputSpec]
    # The most network the job may use. Absent means none.
    var network: NetworkLevel
    # Whether the job may mount a file system below its own run directory.
    # Left out when false; absent means false.
    var local_mounts: Bool
    # The ports the job declares, bounded and checked as the `ports` of a
    # container job are (refused `invalid-job` under `native.ports`). Left
    # out when there are none. A Mac agent refuses a start that declares any
    # (`ports-not-supported`).
    var ports: List[PortMap]

    def __init__(
        out self,
        var program: String,
        var args: List[String] = List[String](),
        var env: TextMap = TextMap(),
        var cwd: String = String(),
        var inputs: List[InputRef] = List[InputRef](),
        var outputs: List[OutputSpec] = List[OutputSpec](),
        network: NetworkLevel = NetworkLevel.Off,
        local_mounts: Bool = False,
        var ports: List[PortMap] = List[PortMap](),
    ):
        self.program = program^
        self.args = args^
        self.env = env^
        self.cwd = cwd^
        self.inputs = inputs^
        self.outputs = outputs^
        self.network = network
        self.local_mounts = local_mounts
        self.ports = ports^

    @staticmethod
    def from_run(run: RunSpec) -> Self:
        """The native body of a run. A run declares no ports: the one job
        definition has no field for them yet. (Rust `From<RunSpec> for
        NativeSpec`.)"""
        return Self(
            run.program.copy(),
            run.args.copy(),
            run.env.copy(),
            run.cwd.copy(),
            run.inputs.copy(),
            run.outputs.copy(),
            run.network,
            run.local_mounts,
            List[PortMap](),
        )

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object as `RunSpec` does, and `ports` (a list of port
        objects, empty when absent)."""
        expect_object(v, "NativeSpec")
        var run = RunSpec.from_json(v)
        var ports = List[PortMap]()
        var given = def_value(v, "ports")
        if given:
            ports = read_port_maps(given.value())
        var native = Self.from_run(run)
        native.ports = ports^
        return native^

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object as `RunSpec` does, then `ports` when there are
        any."""
        var sep = begin_object(buf)
        RunSpec.from_native(self)._write_members(buf, sep)
        if len(self.ports) > 0:
            member(buf, sep, "ports")
            write_port_maps(buf, self.ports)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the body alone, without the job around it: the checks of
        `RunSpec`, with the field names `native.*`, then its declared
        ports."""
        RunSpec.from_native(self).check(NATIVE)
        check_ports(NATIVE_PORTS, self.ports)

    def __eq__(self, other: Self) -> Bool:
        return RunSpec.from_native(self) == RunSpec.from_native(other) and self.ports == other.ports

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _entrypoint_all(entrypoint: String) -> Bool:
    """Whether every byte of an entrypoint name is in `[A-Za-z0-9._+-]`."""
    for b in entrypoint.as_bytes():
        if not (ident_byte(b) or b == 0x2B):
            return False
    return True


def _rel_path(at: At, value: String, allow_empty: Bool) raises ValidationError:
    """A relative path as a mount's `rel` is, or the empty path when
    `allow_empty`, and ASCII only: `js-types`' rule (`path.relative`). A `..`
    that reaches outside through a symlink is not visible here: refusing it
    is the staging code's duty."""
    try:
        relative(value, allow_empty)
    except fault:
        raise at.fail(path_rule(fault))


def _stage_digest(at: At, value: String) raises ValidationError:
    """`sha256:` and 64 lower case hex digits: a stage id, or a tree's
    digest."""
    var shaped = False
    if value.startswith("sha256:"):
        var hex = value.as_bytes()[7:]
        shaped = len(hex) == 64
        for b in hex:
            if not ((b >= 0x30 and b <= 0x39) or (b >= 0x61 and b <= 0x66)):
                shaped = False
    if not shaped:
        raise at.fail(Rule.BadChars)


def _disjoint(at: At, paths: List[String]) raises ValidationError:
    """No two paths are equal, and none is below another, once folded to
    lower case: a repeat is `Duplicate`, a nesting `Inconsistent`."""
    try:
        disjoint(paths)
    except fault:
        raise at.fail(path_rule(fault))


def _check_input(at: At, input: InputRef) raises ValidationError:
    """A `dest` and the input's source. Only a writable tree may have an
    empty `dest`, the exec root itself; `_disjoint` then refuses a second
    empty one as a duplicate."""
    var exec_root = input.kind == INPUT_TREE and input.placement == Placement.Writable
    _rel_path(at, input.dest, exec_root)
    if input.kind == INPUT_STAGE:
        _stage_digest(at, input.stage_id)
    elif input.kind == INPUT_TREE:
        _stage_digest(at, input.digest)
    else:
        Mount(input.root_name.copy(), input.rel.copy(), True).validate()
