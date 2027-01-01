# =============================================================================
# _spec.mojo: the command tree of `js` as data: the program, its groups and
# its commands, each with its words, its text and its flags in the order the
# help lists them. Built from the command table of js_job_surface (the
# generated commands) and the commands written by hand (`job wait`,
# `job follow`, `job run`, `call`), exactly as crates/js-cli/src/cli.rs and
# src/jobs/{mod,call,wait,follow,run}.rs build the clap tree. The help and the
# parser both read this tree. Internal to the package.
# =============================================================================

from js_job_surface import Command, Flag, Kind

from ._texts import (
    _CALL_ABOUT,
    _CALL_LONG,
    _CALL_REQUEST_HELP,
    _FOLLOW_ABOUT,
    _FOLLOW_LONG,
    _GLOBAL_CA_CERT_HELP,
    _GLOBAL_JSON_HELP,
    _GLOBAL_SERVER_HELP,
    _GLOBAL_TOKEN_FILE_HELP,
    _KEYED_REQUEST_HELP,
    _METHOD_HELP,
    _REQUEST_HELP,
    _ROOT_ABOUT,
    _RUN_ABOUT,
    _RUN_ID_HELP,
    _RUN_LONG,
    _WAIT_ABOUT,
    _WAIT_LONG,
)


struct FlagSpec(Copyable, Movable):
    """One flag of a command as the help and the parser see it."""

    # The name without its dashes.
    var name: String
    # The placeholder of the value: `URL`, `TEXT`, `N`; empty for a switch.
    var value_name: String
    # The help text, as clap prints it under the flag.
    var help: String
    # What the flag takes, for the check of a value; a switch and the flags
    # written by hand hold a text.
    var kind: Kind
    # The flag takes no value.
    var switch: Bool
    # The usage line names the flag as required.
    var required: Bool
    # The flag may be given more than once.
    var repeated: Bool
    # A value that starts with a dash is still the value (a text).
    var hyphen: Bool
    # A negative number is a value (a signed integer or a float).
    var negative: Bool
    # The check of the value text by `kind` applies (a flag of the table).
    var checked: Bool
    # What the flag is when it is not given.
    var default_value: Optional[String]
    # The words the flag accepts, for an enum; empty for any text.
    var choices: List[String]
    # The `oneof` the flag belongs to: at most one flag of it may be given.
    var oneof: Optional[String]
    # The flag is its command's retry key (`--id`), which `--request` allows.
    var retry_key: Bool

    def __init__(
        out self,
        name: String,
        value_name: String,
        help: String,
        var kind: Kind,
        switch: Bool = False,
        required: Bool = False,
        repeated: Bool = False,
    ):
        """A flag with no default, no choices, no `oneof` and no dash
        rules."""
        self.name = name.copy()
        self.value_name = value_name.copy()
        self.help = help.copy()
        self.kind = kind^
        self.switch = switch
        self.required = required
        self.repeated = repeated
        self.hyphen = False
        self.negative = False
        self.checked = False
        self.default_value = None
        self.choices = List[String]()
        self.oneof = None
        self.retry_key = False

    def spec(self) -> String:
        """How the usage and the help name the flag: `--server <URL>`, or
        `--json` for a switch."""
        if self.switch:
            return String("--", self.name)
        return String("--", self.name, " <", self.value_name, ">")


struct NodeSpec(Copyable, Movable):
    """A node of the tree: the program, a group of commands or a command."""

    # The words after `js`; empty for the program.
    var words: List[String]
    # The one line the parent lists the node by (the program's own line).
    var about: String
    # The line the node's help starts with when it is a command.
    var long_about: String
    # The text after the options in the help of a command, or empty.
    var after_help: String
    # The indices of the subcommands in the tree, in the order listed.
    var children: List[Int]
    # The node's own flags, after the four global ones, in the order the help
    # lists them.
    var flags: List[FlagSpec]
    # The names of the flags in the order the table gives them, which is the
    # order a parsed command line reports them in.
    var order: List[String]
    # The command takes the positional `<METHOD>`.
    var method: Bool

    def __init__(out self, words: List[String], about: String):
        """A node with no children, no flags and no long text."""
        self.words = words.copy()
        self.about = about.copy()
        self.long_about = String()
        self.after_help = String()
        self.children = List[Int]()
        self.flags = List[FlagSpec]()
        self.order = List[String]()
        self.method = False


def global_flags() -> List[FlagSpec]:
    """The four flags every node of the tree takes, before or after the
    subcommand."""
    var flags = List[FlagSpec]()
    flags.append(FlagSpec("server", "URL", _GLOBAL_SERVER_HELP, Kind.scalar(Kind.TEXT)))
    flags.append(FlagSpec("token-file", "PATH", _GLOBAL_TOKEN_FILE_HELP, Kind.scalar(Kind.TEXT)))
    flags.append(FlagSpec("ca-cert", "PATH", _GLOBAL_CA_CERT_HELP, Kind.scalar(Kind.TEXT)))
    flags.append(FlagSpec("json", "", _GLOBAL_JSON_HELP, Kind.scalar(Kind.TEXT), switch=True))
    return flags^


def exit_status_rows(more: List[List[String]]) -> String:
    """The table of exit statuses in the help of `job wait` and `job run`:
    the ends of a job, `15`, the rows of `more` (a status and its meaning
    each), and `2`."""
    var rows = List[List[String]]()
    rows.append(["0", "the job succeeded: it exited with code 0"])
    rows.append(["10", "the job failed: it exited with another code, or was stopped for its memory"])
    rows.append(["11", "the job was cancelled"])
    rows.append(["12", "the job timed out: it was stopped at its wall limit"])
    rows.append(["13", "the job was lost: its container is gone and no result exists"])
    rows.append(["14", "the job failed to start"])
    rows.append(
        [
            "15",
            "how the job ended could not be told: a call failed (js does not retry it), or the job is in a state this js does not know",
        ]
    )
    for i in range(len(more)):
        rows.append(more[i].copy())
    rows.append(["2", "a flag is wrong"])
    var out = String("Exit status:\n")
    for i in range(len(rows)):
        out += "  "
        out += rows[i][0]
        for _ in range(13 - rows[i][0].byte_length()):
            out += " "
        out += " "
        out += rows[i][1]
        out += "\n"
    return out^


def first_sentence(doc: String) -> String:
    """The doc up to and including the first `.` that a space follows, or all
    of it, without trailing white space."""
    var at = doc.find(". ").or_else(-1)
    if at < 0:
        return String(doc.rstrip())
    return String(doc[byte=0 : at + 1])


def _less(a: String, b: String) -> Bool:
    """Byte order, as Rust orders `str`."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _sorted_by_name(var flags: List[FlagSpec]) -> List[FlagSpec]:
    """`flags` in the order of their names: where clap puts flags that share
    a display order."""
    var out = List[FlagSpec]()
    for i in range(len(flags)):
        var at = len(out)
        while at > 0 and _less(flags[i].name, out[at - 1].name):
            at -= 1
        out.insert(at, flags[i].copy())
    return out^


def _value_name(code: Int) -> String:
    if code == Kind.BOOL:
        return "BOOL"
    if code == Kind.I32 or code == Kind.I64 or code == Kind.U32 or code == Kind.U64:
        return "N"
    if code == Kind.F32 or code == Kind.F64:
        return "X"
    if code == Kind.TEXT:
        return "TEXT"
    if code == Kind.SECONDS:
        return "DURATION"
    if code == Kind.ENUM:
        return "NAME"
    if code == Kind.PAIR:
        return "KEY=VALUE"
    return "PATH"


def _flag_help(flag: Flag) -> String:
    var how = String()
    var code = flag.kind.code
    if code == Kind.SECONDS:
        how = " A duration: 90, 90s, 15m or 2h."
    elif code == Kind.PAIR:
        how = " KEY=VALUE; repeat for more."
    elif code == Kind.FILE:
        how = " Read from a file holding the field's value in proto3 JSON."
    var repeat = String()
    if flag.repeated and code != Kind.PAIR:
        repeat = " Repeat for more."
    return String(String(flag.doc, how, repeat).lstrip())


def _same_path(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _table_flag(flag: Flag, command: Command) -> FlagSpec:
    var code = flag.kind.code
    var spec = FlagSpec(
        flag.name,
        _value_name(code),
        _flag_help(flag),
        flag.kind.copy(),
        required=flag.required,
        repeated=flag.repeated,
    )
    spec.hyphen = code == Kind.TEXT
    spec.negative = code == Kind.I32 or code == Kind.I64 or code == Kind.F32 or code == Kind.F64
    spec.checked = True
    spec.oneof = flag.oneof.copy()
    if code == Kind.ENUM:
        for i in range(len(flag.kind.choices)):
            spec.choices.append(flag.kind.choices[i].short.copy())
    if command.retry_key:
        spec.retry_key = _same_path(flag.field, command.retry_key.value())
    return spec^


def _request_flag(command: Command) -> FlagSpec:
    var help = String(_REQUEST_HELP)
    if command.retry_key:
        help = String(_KEYED_REQUEST_HELP)
    return FlagSpec("request", "PATH", help, Kind.scalar(Kind.TEXT))


def _generated(command: Command, words: List[String]) -> NodeSpec:
    """The command of a call of the table: its summary, its long help, then
    `--request` and one flag for each leaf of the request."""
    var node = NodeSpec(words, first_sentence(command.doc))
    node.long_about = command.doc.copy()
    var own = List[FlagSpec]()
    for i in range(len(command.flags)):
        own.append(_table_flag(command.flags[i], command))
        node.order.append(command.flags[i].name.copy())
    node.flags.append(_request_flag(command))
    var sorted = _sorted_by_name(own^)
    for i in range(len(sorted)):
        node.flags.append(sorted[i].copy())
    return node^


def _job_id(help: String) -> FlagSpec:
    return FlagSpec("job-id", "TEXT", help, Kind.scalar(Kind.TEXT), required=True)


def _wait() -> NodeSpec:
    var node = NodeSpec(["job", "wait"], _WAIT_ABOUT)
    node.long_about = String(_WAIT_LONG)
    node.after_help = exit_status_rows(List[List[String]]())
    node.flags.append(_job_id("The id of the job to wait for."))
    node.order.append("job-id")
    return node^


def _follow() -> NodeSpec:
    var node = NodeSpec(["job", "follow"], _FOLLOW_ABOUT)
    node.long_about = String(_FOLLOW_LONG)
    node.flags.append(_job_id("The id of the job whose output to follow."))
    var stream = FlagSpec("stream", "NAME", "The stream to follow: stdout or stderr.", Kind.scalar(Kind.TEXT))
    stream.choices = ["stdout", "stderr"]
    stream.default_value = Optional[String]("stdout")
    node.flags.append(stream^)
    node.order.append("job-id")
    node.order.append("stream")
    return node^


def _run(submit: Command) -> NodeSpec:
    var node = _generated(submit, ["job", "run"])
    for i in range(len(node.flags)):
        if node.flags[i].name == "id":
            node.flags[i].help = String(_RUN_ID_HELP)
    node.about = String(_RUN_ABOUT)
    node.long_about = String(_RUN_LONG)
    var more: List[List[String]] = [
        [
            "1, 3, 4, 9",
            "the submit failed, as for js job submit; with 9 the job may exist, and the same command with the same --id is safe to run again",
        ],
        [
            "129, 130, 143",
            "a second SIGHUP, SIGINT or SIGTERM ended js before the job ended; the job may still be running",
        ],
    ]
    node.after_help = exit_status_rows(more)
    return node^


def _call() -> NodeSpec:
    var node = NodeSpec(["call"], _CALL_ABOUT)
    node.long_about = String(_CALL_LONG)
    node.method = True
    node.flags.append(
        FlagSpec("request", "PATH", _CALL_REQUEST_HELP, Kind.scalar(Kind.TEXT), required=True)
    )
    return node^


def build_nodes(table: List[Command]) -> List[NodeSpec]:
    """The tree of `js` over `table`: the program first (index 0), then each
    group followed by its commands, then `call`. The groups are the first
    words of the table in the order it names them; a command of one word is
    its own group."""
    var nodes = List[NodeSpec]()
    nodes.append(NodeSpec(List[String](), _ROOT_ABOUT))
    var groups = List[String]()
    for i in range(len(table)):
        var first = table[i].path[0].copy()
        var seen = False
        for g in range(len(groups)):
            if groups[g] == first:
                seen = True
        if not seen:
            groups.append(first^)
    for g in range(len(groups)):
        var group_at = len(nodes)
        nodes[0].children.append(group_at)
        nodes.append(NodeSpec([groups[g]], String("The ", groups[g], " calls of the job service")))
        for i in range(len(table)):
            if table[i].path[0] != groups[g]:
                continue
            if len(table[i].path) == 1:
                var alone = _generated(table[i], [groups[g]])
                nodes[group_at] = alone^
            else:
                var at = len(nodes)
                nodes[group_at].children.append(at)
                nodes.append(_generated(table[i], table[i].path.copy()))
        if groups[g] == "job":
            var wait_at = len(nodes)
            nodes[group_at].children.append(wait_at)
            nodes.append(_wait())
            nodes[group_at].children.append(wait_at + 1)
            nodes.append(_follow())
            for i in range(len(table)):
                if _same_path(table[i].path, ["job", "submit"]):
                    nodes[group_at].children.append(wait_at + 2)
                    nodes.append(_run(table[i]))
    var call_at = len(nodes)
    nodes[0].children.append(call_at)
    nodes.append(_call())
    return nodes^


def find_node(nodes: List[NodeSpec], words: List[String]) -> Int:
    """The index of the node named by `words` below the program, or -1."""
    var at = 0
    for w in range(len(words)):
        var next = -1
        for c in range(len(nodes[at].children)):
            var child = nodes[at].children[c]
            if nodes[child].words[len(nodes[child].words) - 1] == words[w]:
                next = child
        if next < 0:
            return -1
        at = next
    return at


def find_child(nodes: List[NodeSpec], at: Int, word: String) -> Int:
    """The index of the subcommand of `nodes[at]` named `word`, or -1."""
    for c in range(len(nodes[at].children)):
        var child = nodes[at].children[c]
        if nodes[child].words[len(nodes[child].words) - 1] == word:
            return child
    return -1


def find_flag(nodes: List[NodeSpec], at: Int, name: String) -> Optional[FlagSpec]:
    """The flag `--name` of `nodes[at]`: one of the four global flags or one
    of its own."""
    var globals = global_flags()
    for i in range(len(globals)):
        if globals[i].name == name:
            return Optional[FlagSpec](globals[i].copy())
    for i in range(len(nodes[at].flags)):
        if nodes[at].flags[i].name == name:
            return Optional[FlagSpec](nodes[at].flags[i].copy())
    return None
