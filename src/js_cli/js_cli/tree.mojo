# =============================================================================
# tree.mojo: the command line of `js`, read into a `CommandLine`.
#
# The tree is komira's `cli_flags.Command`, built from the command table of
# js_job_surface (the generated commands) and the four commands written by
# hand, with what clap does and `cli_flags` does not added around it:
#
#   * the four global flags stand before or after the subcommand, at any
#     depth: every node declares them, and the deepest one given wins;
#   * a text takes a value that starts with a dash, and a signed integer or a
#     float a negative number (`--spec.args --fast`, `--spec.priority -3`);
#   * `call` takes its `<METHOD>` as a word;
#   * a required flag is not required when `--request` is given;
#   * `--request` conflicts with every flag of its command but the retry key,
#     and the flags of one `oneof` with each other;
#   * a value is held to its flag's kind when it is read;
#   * `js` and a group with nothing after them print their help on stderr, and
#     exit 2.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command as ParserCommand, EXIT_USAGE, Flag as ParserFlag, Parsed
from js_job_surface import Command, commands

from ._scan import Refusal, Scan, scan_args
from ._spec import FlagSpec, NodeSpec, build_nodes, find_child, global_flags
from .help import render_help
from .version import VERSION

comptime _MISSING = "error: the following required arguments were not provided:"
comptime _TRY_HELP = "\n\nFor more information, try '--help'.\n"
comptime _CALL_USAGE = "Usage: js call [OPTIONS] --request <PATH>\n"


@fieldwise_init
struct Given(Copyable, Movable):
    """A flag of a command given on the command line, with its values."""

    # The flag's name without its dashes.
    var name: String
    # The values, in the order given; a flag with a default that was not
    # given holds the default.
    var values: List[String]


struct CommandLine(Copyable, Movable):
    """A command line that was read: the command it names and the flags it
    gives."""

    # The words of the command after `js`: `job get`, `usage`, `call`.
    var words: List[String]
    # `--server`, `--token-file` and `--ca-cert`, where the line gives them.
    var server: Optional[String]
    var token_file: Optional[String]
    var ca_cert: Optional[String]
    # `--json` is given, at any level.
    var json: Bool
    # `--request`, where the command takes it and the line gives it.
    var request: Optional[String]
    # The call `call` names.
    var method: Optional[String]
    # The command's own flags that the line gives, in the order of the
    # command table (of the command's own declaration for the commands
    # written by hand).
    var given: List[Given]

    def __init__(out self):
        """A command line that names nothing and gives nothing."""
        self.words = List[String]()
        self.server = None
        self.token_file = None
        self.ca_cert = None
        self.json = False
        self.request = None
        self.method = None
        self.given = List[Given]()


def _parser_flag(spec: FlagSpec, waived: Bool) -> ParserFlag:
    var flag: ParserFlag
    if spec.switch:
        flag = ParserFlag.switch(spec.name, spec.help)
    elif len(spec.choices) > 0:
        flag = ParserFlag.choice(spec.name, spec.help, spec.choices.copy())
    else:
        flag = ParserFlag.string(spec.name, spec.help)
    if not spec.switch:
        flag.value_name = spec.value_name.copy()
    flag.is_required = spec.required and not waived
    flag.is_repeatable = spec.repeated
    flag.default_value = spec.default_value.copy()
    return flag^


def _parser(nodes: List[NodeSpec], at: Int, waived: Bool) -> ParserCommand:
    """The parser of the node `at` and, inside it, of its subcommands."""
    ref node = nodes[at]
    var name = String("js")
    if len(node.words) > 0:
        name = node.words[len(node.words) - 1].copy()
    var command = ParserCommand(name, node.about)
    if at == 0:
        command.version = String(VERSION)
    var globals = global_flags()
    for i in range(len(globals)):
        command.flags.append(_parser_flag(globals[i], False))
    for i in range(len(node.flags)):
        var flag = _parser_flag(node.flags[i], waived)
        if node.flags[i].name == "request" and not node.flags[i].required:
            for j in range(len(node.flags)):
                if node.flags[j].name != "request" and not node.flags[j].retry_key:
                    flag.conflicting.append(node.flags[j].name.copy())
        var oneof = node.flags[i].oneof.copy()
        if Bool(oneof):
            for j in range(len(node.flags)):
                var other = node.flags[j].oneof.copy()
                if j != i and Bool(other) and other.value() == oneof.value():
                    flag.conflicting.append(node.flags[j].name.copy())
        command.flags.append(flag^)
    for i in range(len(node.children)):
        command.subcommands.append(_parser(nodes, node.children[i], waived))
    command.subcommand_required = len(node.children) > 0
    return command^


def _refused(refusal: Refusal) -> CliError:
    return CliError(
        CliErrorKind.INVALID_VALUE,
        refusal.argument.copy(),
        String("error: invalid value '", refusal.value, "' for '", refusal.flag, "': ", refusal.reason, _TRY_HELP),
        EXIT_USAGE,
    )


def _missing_method(request_given: Bool) -> CliError:
    var rows = String()
    if not request_given:
        rows += "\n  --request <PATH>"
    rows += "\n  <METHOD>"
    return CliError(
        CliErrorKind.MISSING_REQUIRED,
        String("--request") if not request_given else String("<METHOD>"),
        String(_MISSING, rows, "\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>", _TRY_HELP),
        EXIT_USAGE,
    )


def _translate(e: CliError, nodes: List[NodeSpec], scan: Scan) -> CliError:
    """What `js` says in place of the error the flag parser raised: the help
    of the node asked for or reached bare, the positional in the usage and in
    the missing arguments of `call`."""
    # A value read before the end of the line is refused before anything the
    # end of the line is checked for.
    if Bool(scan.refusal) and (
        e.kind == CliErrorKind.HELP
        or e.kind == CliErrorKind.VERSION
        or e.kind == CliErrorKind.CONFLICT
        or e.kind == CliErrorKind.MISSING_REQUIRED
        or e.kind == CliErrorKind.MISSING_SUBCOMMAND
    ):
        return _refused(scan.refusal.value())
    if e.kind == CliErrorKind.HELP:
        return CliError(CliErrorKind.HELP, String(), render_help(nodes, scan.help_at), 0)
    if e.kind == CliErrorKind.MISSING_SUBCOMMAND and scan.explicit == 0 and not scan.ended:
        return CliError(CliErrorKind.HELP, String(), render_help(nodes, scan.node), EXIT_USAGE)
    if len(nodes[scan.node].words) == 1 and nodes[scan.node].words[0] == "call":
        var text = e.text.replace(_CALL_USAGE, "Usage: js call [OPTIONS] --request <PATH> <METHOD>\n")
        if e.kind == CliErrorKind.MISSING_REQUIRED and not Bool(scan.method):
            var at = text.find("\n\nUsage:").or_else(-1)
            var head = String(text[byte=0:at])
            var tail = String(text[byte=at : text.byte_length()])
            text = String(head, "\n  <METHOD>", tail)
        return CliError(e.kind, e.argument.copy(), text, e.exit_status)
    return e.copy()


def _read_flags(
    parsed: Parsed, nodes: List[NodeSpec], at: Int, mut line: CommandLine
) raises CliError:
    """Fill `line` from `parsed`, the node `at`'s and its subcommand's."""
    if parsed.given("server"):
        line.server = Optional[String](parsed.string("server"))
    if parsed.given("token-file"):
        line.token_file = Optional[String](parsed.string("token-file"))
    if parsed.given("ca-cert"):
        line.ca_cert = Optional[String](parsed.string("ca-cert"))
    if parsed.switch("json"):
        line.json = True
    ref node = nodes[at]
    if len(node.children) > 0:
        var child = find_child(nodes, at, parsed.subcommand_name())
        _read_flags(parsed.subcommand(), nodes, child, line)
        return
    line.words = node.words.copy()
    for i in range(len(node.flags)):
        if node.flags[i].name == "request" and parsed.given("request"):
            line.request = Optional[String](parsed.string("request"))
    for i in range(len(node.order)):
        if parsed.has(node.order[i]):
            line.given.append(Given(node.order[i].copy(), parsed.strings(node.order[i])))


def _read(nodes: List[NodeSpec], args: List[String]) raises CliError -> CommandLine:
    var scan = scan_args(nodes, args)
    var parser = _parser(nodes, 0, scan.request)
    var parsed: Parsed
    try:
        parsed = parser.parse(scan.args)
    except e:
        raise _translate(e, nodes, scan)
    if Bool(scan.refusal):
        raise _refused(scan.refusal.value())
    if nodes[scan.node].method and not Bool(scan.method):
        raise _missing_method(parsed.subcommand().given("request"))
    var line = CommandLine()
    _read_flags(parsed, nodes, 0, line)
    line.method = scan.method.copy()
    return line^


def parse_command_line(args: List[String]) raises CliError -> CommandLine:
    """Read `args`, the arguments after the program's name, as the command
    line of `js`. Raises a `CliError` for what clap raises: the help (kind
    HELP, exit status 0, on stdout: `--help`, `-h` or `help <words>`; exit
    status 2, on stderr: `js` or a group with nothing after it), the version
    (kind VERSION, exit status 0) and every refused line (exit status 2)."""
    return parse_command_line_of(commands(), args)


def parse_command_line_of(table: List[Command], args: List[String]) raises CliError -> CommandLine:
    """`parse_command_line` for the command table `table`."""
    return _read(build_nodes(table), args)
