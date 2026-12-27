# =============================================================================
# help.mojo: the text `js <words> --help` prints, in clap's layout.
#
# A group (and the program) lists its subcommands and its options in two
# aligned columns, every option on one line. A command is shown in clap's long
# form: its long text, `Usage:`, `Arguments:` for a positional, `Options:`
# with each flag on a line of its own and its text on the next, the notes of a
# flag (`[default: ..]`, `[possible values: ..]`) after a line of ten spaces,
# `-h, --help`, and the text that follows the options. No line is wrapped.
# =============================================================================

from js_job_surface import Command, commands

from ._spec import FlagSpec, NodeSpec, build_nodes, find_node, global_flags
from ._texts import _HELP_ABOUT, _METHOD_HELP
from .version import VERSION


def help_text(words: List[String]) -> String:
    """The text `js <words> --help` prints on stdout: `words` name the
    program (none), a group or a command. Empty when `words` name none of
    them."""
    return help_text_of(commands(), words)


def help_text_of(table: List[Command], words: List[String]) -> String:
    """`help_text` for the command table `table`."""
    var nodes = build_nodes(table)
    var at = find_node(nodes, words)
    if at < 0:
        return String()
    return render_help(nodes, at)


def render_help(nodes: List[NodeSpec], at: Int) -> String:
    """The help of `nodes[at]`: the compact form for the program and a
    group, the long form for a command."""
    if len(nodes[at].children) > 0:
        return _group_help(nodes, at)
    return _command_help(nodes, at)


def _path(node: NodeSpec) -> String:
    var out = String("js")
    for i in range(len(node.words)):
        out += " "
        out += node.words[i]
    return out^


def _columns(lefts: List[String], rights: List[String]) -> String:
    """One line per row: the left text padded to two spaces past the widest,
    then the right text."""
    var width = 0
    for i in range(len(lefts)):
        width = max(width, lefts[i].byte_length())
    var out = String()
    for i in range(len(lefts)):
        out += lefts[i]
        for _ in range(width - lefts[i].byte_length() + 2):
            out += " "
        out += rights[i]
        out += "\n"
    return out^


def _group_help(nodes: List[NodeSpec], at: Int) -> String:
    ref node = nodes[at]
    var out = String(node.about, "\n\nUsage: ", _path(node), " [OPTIONS] <COMMAND>\n\nCommands:\n")
    var names = List[String]()
    var abouts = List[String]()
    for c in range(len(node.children)):
        ref child = nodes[node.children[c]]
        names.append(String("  ", child.words[len(child.words) - 1]))
        abouts.append(child.about.copy())
    names.append("  help")
    abouts.append(String(_HELP_ABOUT))
    out += _columns(names, abouts)
    var specs = List[String]()
    var helps = List[String]()
    var globals = global_flags()
    for i in range(len(globals)):
        specs.append(String("      ", globals[i].spec()))
        helps.append(globals[i].help.copy())
    specs.append("  -h, --help")
    helps.append("Print help")
    if at == 0:
        specs.append("  -V, --version")
        helps.append("Print version")
    out += "\nOptions:\n"
    out += _columns(specs, helps)
    return out^


def _flag_block(flag: FlagSpec) -> String:
    """A flag in the long form: its name, its text, and its notes after a
    line of ten spaces."""
    var out = String("      ", flag.spec(), "\n          ", flag.help, "\n")
    var notes = List[String]()
    if flag.default_value:
        notes.append(String("[default: ", flag.default_value.value(), "]"))
    if len(flag.choices) > 0:
        var listed = String()
        for i in range(len(flag.choices)):
            if i > 0:
                listed += ", "
            listed += flag.choices[i]
        notes.append(String("[possible values: ", listed, "]"))
    if len(notes) > 0:
        out += "          \n"
        for i in range(len(notes)):
            out += String("          ", notes[i], "\n")
    return out^


def _command_help(nodes: List[NodeSpec], at: Int) -> String:
    ref node = nodes[at]
    var flags = global_flags()
    for i in range(len(node.flags)):
        flags.append(node.flags[i].copy())
    var usage = String(_path(node), " [OPTIONS]")
    for i in range(len(flags)):
        if flags[i].required:
            usage += String(" ", flags[i].spec())
    if node.method:
        usage += " <METHOD>"
    var out = String(node.long_about, "\n\nUsage: ", usage, "\n\n")
    if node.method:
        out += String("Arguments:\n  <METHOD>\n          ", _METHOD_HELP, "\n\n")
    out += "Options:\n"
    for i in range(len(flags)):
        out += _flag_block(flags[i])
        out += "\n"
    out += "  -h, --help\n          Print help (see a summary with '-h')\n"
    if node.after_help.byte_length() > 0:
        out += "\n"
        out += node.after_help
    return out^
