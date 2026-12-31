# =============================================================================
# _scan.mojo: the first reading of a command line, which finds what the flag
# parser cannot: the command the line reaches, the place of `--help` and
# `help`, the positional `<METHOD>` of `call`, whether `--request` is given
# to a command that takes it in place of its flags, and the first value that
# is not what its flag takes. It also writes the arguments in the form the
# parser reads: a value that starts with a dash, which clap allows for a text
# and a negative number, is joined to its flag (`--flag=-3`). Internal to the
# package.
# =============================================================================

from .request import is_number, value_refusal
from ._spec import FlagSpec, NodeSpec, find_child, find_flag


struct Refusal(Copyable, Movable):
    """A value that is not what its flag takes."""

    # The flag as the messages name it: `--page-size <N>`.
    var flag: String
    # The flag's name with its dashes, as the error names the argument.
    var argument: String
    # The text given.
    var value: String
    # Why it is not a value of the flag.
    var reason: String

    def __init__(out self, flag: String, argument: String, value: String, reason: String):
        """The refusal of `value` for `flag`."""
        self.flag = flag.copy()
        self.argument = argument.copy()
        self.value = value.copy()
        self.reason = reason.copy()


struct Scan(Copyable, Movable):
    """What the first reading of a command line found."""

    # The arguments for the flag parser.
    var args: List[String]
    # The node the line reaches: the last word that names one.
    var node: Int
    # The reading stopped before the end of the line: at `--help`, at `help`
    # or at a word that names nothing.
    var ended: Bool
    # The node whose help is asked for, or -1.
    var help_at: Int
    # How many flags were given to `node`.
    var explicit: Int
    # The word that names the call of `call`.
    var method: Optional[String]
    # `--request` was given to a command that takes it in place of its flags.
    var request: Bool
    # The first value that is not what its flag takes.
    var refusal: Optional[Refusal]

    def __init__(out self):
        """A reading of nothing yet, at the program."""
        self.args = List[String]()
        self.node = 0
        self.ended = False
        self.help_at = -1
        self.explicit = 0
        self.method = None
        self.request = False
        self.refusal = None


def _rest(mut scan: Scan, args: List[String], start: Int):
    for i in range(start, len(args)):
        scan.args.append(args[i].copy())
    scan.ended = True


def _check(mut scan: Scan, nodes: List[NodeSpec], flag: FlagSpec, value: String):
    """Keep the first value of a flag of the table's that its kind refuses."""
    if Bool(scan.refusal) or not flag.checked or len(nodes[scan.node].children) > 0:
        return
    var reason = value_refusal(flag.kind, value)
    if reason:
        scan.refusal = Optional[Refusal](Refusal(flag.spec(), String("--", flag.name), value, reason.value()))


def _read_flag(
    nodes: List[NodeSpec], mut scan: Scan, args: List[String], at: Int
) -> Int:
    """Read the flag `args[at]`; the index of the next argument."""
    var arg = args[at].copy()
    var eq = arg.find("=").or_else(-1)
    var name = String(arg[byte=2:]) if eq < 0 else String(arg[byte=2:eq])
    var found = find_flag(nodes, scan.node, name)
    if not found:
        scan.args.append(arg^)
        return at + 1
    ref flag = found.value()
    scan.explicit += 1
    if flag.name == "request" and not flag.required and len(nodes[scan.node].children) == 0:
        scan.request = True
    if flag.switch or eq >= 0:
        if eq >= 0 and not flag.switch:
            _check(scan, nodes, flag, String(arg[byte = eq + 1 :]))
        scan.args.append(arg^)
        return at + 1
    if at + 1 >= len(args):
        scan.args.append(arg^)
        return at + 1
    var value = args[at + 1].copy()
    if value.startswith("-") and value.byte_length() > 1:
        if flag.hyphen or (flag.negative and is_number(value)):
            _check(scan, nodes, flag, value)
            scan.args.append(String(arg, "=", value))
            return at + 2
        scan.args.append(arg^)
        return at + 1
    _check(scan, nodes, flag, value)
    scan.args.append(arg^)
    scan.args.append(value^)
    return at + 2


def scan_args(nodes: List[NodeSpec], args: List[String]) -> Scan:
    """Read the arguments after the program's name."""
    var scan = Scan()
    var i = 0
    while i < len(args):
        var arg = args[i].copy()
        if arg == "--help" or arg == "-h":
            scan.help_at = scan.node
            _rest(scan, args, i)
            return scan^
        if arg.startswith("--") and arg.byte_length() > 2:
            i = _read_flag(nodes, scan, args, i)
            continue
        if arg.startswith("-"):
            scan.args.append(arg^)
            i += 1
            continue
        if len(nodes[scan.node].children) == 0:
            if nodes[scan.node].method and not Bool(scan.method):
                scan.method = Optional[String](arg^)
                i += 1
                continue
            _rest(scan, args, i)
            return scan^
        if arg == "help":
            var at = scan.node
            var j = i + 1
            while j < len(args):
                var child = find_child(nodes, at, args[j])
                if child < 0:
                    break
                at = child
                j += 1
            scan.help_at = at
            _rest(scan, args, i)
            return scan^
        var child = find_child(nodes, scan.node, arg)
        if child < 0:
            _rest(scan, args, i)
            return scan^
        scan.node = child
        scan.explicit = 0
        scan.args.append(arg^)
        i += 1
    return scan^
