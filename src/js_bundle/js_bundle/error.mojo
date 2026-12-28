# =============================================================================
# error.mojo: the errors of the config document and of resolving a bundle.
#
# The port of crates/js-bundle/src/error.rs: `TemplateError`, `EnvNameError`,
# `Defect`, `ConfigError`, `ExpandError` and `MaterialiseError`, each writing
# the message of its Rust `#[error]`, and `bounded_json_message`.
#
# What differs from the Rust crate:
#   - Each enum is a struct with a `kind` (a `comptime` value), the fields the
#     kinds use (the others are empty or 0) and a constructor per variant in
#     lower snake case. Equality compares the kind and every field.
#   - The `{0:?}` of a `TreeName` is the quoted name, where the derived `Debug`
#     of the Rust tuple struct writes `TreeName("name")`; the paths of
#     `BadPath` are `String`s, quoted the same way.
# =============================================================================

from ._debug import debug_quoted
from ._text import decode_width, code_at, escape_default, hex_text, is_forbidden_code
from .limits import MAX_JSON_ERROR_BYTES
from .names import TreeName


def bounded_json_message(message: String) -> String:
    """`message` with its control characters escaped and its length cut to
    `MAX_JSON_ERROR_BYTES` (the cut is marked with `...`). A parser echoes
    keys and values of the document, which a writer controls: unescaped they
    would split a log line, and unbounded they would bloat it."""
    var out = List[UInt8]()
    var bytes = message.as_bytes()
    var i = 0
    while i < len(bytes):
        var width = decode_width(bytes[i])
        if i + width > len(bytes):
            width = 1
        var code = code_at(bytes, i, width)
        if is_forbidden_code(code):
            escape_default(code, out)
        else:
            for k in range(width):
                out.append(bytes[i + k])
        i += width
        if len(out) > MAX_JSON_ERROR_BYTES:
            while len(out) > MAX_JSON_ERROR_BYTES - 3:
                # drop one character: its continuation bytes, then its lead
                while len(out) > 0 and (out[len(out) - 1] & 0xC0) == 0x80:
                    _ = out.pop()
                if len(out) > 0:
                    _ = out.pop()
            out.extend(Span("...".as_bytes()))
            break
    return String(unsafe_from_utf8=Span(out))


struct TemplateError(Copyable, Equatable, Movable, Writable):
    """Why a placeholder string is refused."""

    # The text is over the length limit.
    comptime TOO_LONG: UInt8 = 0
    # The text holds a NUL byte.
    comptime NUL: UInt8 = 1
    # The text holds a line break.
    comptime NEWLINE: UInt8 = 2
    # The text holds another control character.
    comptime CONTROL: UInt8 = 3
    # A `${` with no closing brace.
    comptime UNTERMINATED: UInt8 = 4
    # A placeholder other than `${tree:NAME}` and `${developer_dir}`.
    comptime UNKNOWN: UInt8 = 5
    # A `${tree:NAME}` whose name is not a tree name.
    comptime BAD_TREE_NAME: UInt8 = 6
    # Text glued to a placeholder other than through a `/`.
    comptime ATTACHED: UInt8 = 7
    # A path with an empty component.
    comptime EMPTY_COMPONENT: UInt8 = 8
    # A path with a `.` component.
    comptime CURRENT_DIR: UInt8 = 9
    # A path with a `..` component.
    comptime PARENT_DIR: UInt8 = 10

    var kind: UInt8
    """Which refusal."""
    var limit: Int
    """`TOO_LONG`: the limit."""
    var code: UInt32
    """`CONTROL`: the character's code point."""
    var text: String
    """`UNKNOWN`: the placeholder's body. `BAD_TREE_NAME`: the name."""

    def __init__(out self, kind: UInt8, limit: Int = 0, code: UInt32 = 0, text: String = ""):
        self.kind = kind
        self.limit = limit
        self.code = code
        self.text = text

    @staticmethod
    def too_long(limit: Int) -> Self:
        """The text is over `limit` bytes."""
        return Self(Self.TOO_LONG, limit=limit)

    @staticmethod
    def nul() -> Self:
        """The text holds a NUL byte."""
        return Self(Self.NUL)

    @staticmethod
    def newline() -> Self:
        """The text holds a line break."""
        return Self(Self.NEWLINE)

    @staticmethod
    def control(code: UInt32) -> Self:
        """The text holds the control character `code`."""
        return Self(Self.CONTROL, code=code)

    @staticmethod
    def unterminated() -> Self:
        """A `${` has no closing brace."""
        return Self(Self.UNTERMINATED)

    @staticmethod
    def unknown(body: String) -> Self:
        """`${body}` is not a placeholder."""
        return Self(Self.UNKNOWN, text=body)

    @staticmethod
    def bad_tree_name(name: String) -> Self:
        """`${tree:name}` names no valid tree."""
        return Self(Self.BAD_TREE_NAME, text=name)

    @staticmethod
    def attached() -> Self:
        """Text is attached to a placeholder without a `/`."""
        return Self(Self.ATTACHED)

    @staticmethod
    def empty_component() -> Self:
        """A path has an empty component."""
        return Self(Self.EMPTY_COMPONENT)

    @staticmethod
    def current_dir() -> Self:
        """A path has a `.` component."""
        return Self(Self.CURRENT_DIR)

    @staticmethod
    def parent_dir() -> Self:
        """A path has a `..` component."""
        return Self(Self.PARENT_DIR)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.limit == other.limit
            and self.code == other.code
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.TOO_LONG:
            writer.write("value is longer than ", self.limit, " bytes")
        elif k == Self.NUL:
            writer.write("value holds a NUL byte")
        elif k == Self.NEWLINE:
            writer.write("value holds a newline")
        elif k == Self.CONTROL:
            writer.write("value holds the control character U+", hex_text(self.code, True, 4))
        elif k == Self.UNTERMINATED:
            writer.write("placeholder is not closed")
        elif k == Self.UNKNOWN:
            writer.write("unknown placeholder ${", self.text, "}")
        elif k == Self.BAD_TREE_NAME:
            writer.write("placeholder names no valid tree: ", debug_quoted(self.text))
        elif k == Self.ATTACHED:
            writer.write("text is attached to a placeholder without a '/'")
        elif k == Self.EMPTY_COMPONENT:
            writer.write("path has an empty component")
        elif k == Self.CURRENT_DIR:
            writer.write("path has a '.' component")
        else:
            writer.write("path has a '..' component")


struct EnvNameError(Copyable, Equatable, Movable, Writable):
    """Why an environment name is refused."""

    # Not `[A-Za-z_][A-Za-z0-9_]*`.
    comptime MALFORMED: UInt8 = 0
    # A name the agent owns or the loader or sandbox reads.
    comptime FORBIDDEN: UInt8 = 1
    # Longer than `MAX_ENV_NAME_LEN` bytes.
    comptime TOO_LONG: UInt8 = 2

    var kind: UInt8
    """Which refusal."""
    var limit: Int
    """`TOO_LONG`: the limit."""

    def __init__(out self, kind: UInt8, limit: Int = 0):
        self.kind = kind
        self.limit = limit

    @staticmethod
    def malformed() -> Self:
        """Not a valid environment name."""
        return Self(Self.MALFORMED)

    @staticmethod
    def forbidden() -> Self:
        """The name is reserved."""
        return Self(Self.FORBIDDEN)

    @staticmethod
    def too_long(limit: Int) -> Self:
        """The name is longer than `limit` bytes."""
        return Self(Self.TOO_LONG, limit)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.limit == other.limit

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MALFORMED:
            writer.write("not a valid environment name")
        elif self.kind == Self.FORBIDDEN:
            writer.write("the name is reserved")
        else:
            writer.write("the name is longer than ", self.limit, " bytes")


struct Defect(Copyable, Equatable, Movable, Writable):
    """What is wrong with one field of a config."""

    # Absent or empty where a value is required.
    comptime EMPTY: UInt8 = 0
    # Longer than the limit.
    comptime TOO_LONG: UInt8 = 1
    # More entries than the limit.
    comptime TOO_MANY: UInt8 = 2
    # Outside the grammar of the field.
    comptime MALFORMED: UInt8 = 3
    # Not the one value this format version allows.
    comptime UNSUPPORTED: UInt8 = 4
    # Appears twice.
    comptime DUPLICATE: UInt8 = 5
    # Over a ceiling the format sets on a number.
    comptime OVER_LIMIT: UInt8 = 6
    # Zero where at least one is required.
    comptime ZERO: UInt8 = 7
    # Names a tree the config does not declare.
    comptime UNDECLARED: UInt8 = 8
    # The wrong number of values for the operation.
    comptime ARITY: UInt8 = 9
    # A bad environment name.
    comptime ENV_NAME: UInt8 = 10

    var kind: UInt8
    """Which defect."""
    var limit: UInt64
    """`TOO_LONG`, `TOO_MANY`, `OVER_LIMIT`: the limit."""
    var text: String
    """`MALFORMED`, `UNSUPPORTED`: the grammar or the one allowed value, in
    words. `UNDECLARED`: the tree."""
    var why: EnvNameError
    """`ENV_NAME`: why the name is refused."""

    def __init__(
        out self, kind: UInt8, limit: UInt64 = 0, text: String = "", why: EnvNameError = EnvNameError.malformed()
    ):
        self.kind = kind
        self.limit = limit
        self.text = text
        self.why = why.copy()

    @staticmethod
    def empty() -> Self:
        """Must not be empty."""
        return Self(Self.EMPTY)

    @staticmethod
    def too_long(limit: Int) -> Self:
        """Longer than `limit`."""
        return Self(Self.TOO_LONG, limit=UInt64(limit))

    @staticmethod
    def too_many(limit: Int) -> Self:
        """More than `limit` entries."""
        return Self(Self.TOO_MANY, limit=UInt64(limit))

    @staticmethod
    def malformed(want: String) -> Self:
        """Must be `want`."""
        return Self(Self.MALFORMED, text=want)

    @staticmethod
    def unsupported(want: String) -> Self:
        """Must be `want`, the one value this version allows."""
        return Self(Self.UNSUPPORTED, text=want)

    @staticmethod
    def duplicate() -> Self:
        """Appears twice."""
        return Self(Self.DUPLICATE)

    @staticmethod
    def over_limit(limit: UInt64) -> Self:
        """Over the limit of `limit`."""
        return Self(Self.OVER_LIMIT, limit=limit)

    @staticmethod
    def zero() -> Self:
        """Must be at least 1."""
        return Self(Self.ZERO)

    @staticmethod
    def undeclared(tree: String) -> Self:
        """Names the undeclared tree `tree`."""
        return Self(Self.UNDECLARED, text=tree)

    @staticmethod
    def arity() -> Self:
        """The wrong number of values for the operation."""
        return Self(Self.ARITY)

    @staticmethod
    def env_name(why: EnvNameError) -> Self:
        """A bad environment name."""
        return Self(Self.ENV_NAME, why=why)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.limit == other.limit
            and self.text == other.text
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.EMPTY:
            writer.write("must not be empty")
        elif k == Self.TOO_LONG:
            writer.write("longer than ", self.limit)
        elif k == Self.TOO_MANY:
            writer.write("more than ", self.limit, " entries")
        elif k == Self.MALFORMED or k == Self.UNSUPPORTED:
            writer.write("must be ", self.text)
        elif k == Self.DUPLICATE:
            writer.write("appears twice")
        elif k == Self.OVER_LIMIT:
            writer.write("over the limit of ", self.limit)
        elif k == Self.ZERO:
            writer.write("must be at least 1")
        elif k == Self.UNDECLARED:
            writer.write("names the undeclared tree ", self.text)
        elif k == Self.ARITY:
            writer.write("wrong number of values for the operation")
        else:
            writer.write(self.why)


struct ConfigError(Copyable, Equatable, Movable, Writable):
    """A config that is refused."""

    # The document is over the size limit; it was not read.
    comptime TOO_LARGE: UInt8 = 0
    # The document is not JSON of this schema (including an unknown field).
    comptime JSON: UInt8 = 1
    # A field that is refused.
    comptime INVALID: UInt8 = 2

    var kind: UInt8
    """Which refusal."""
    var len: Int
    """`TOO_LARGE`: the document's length."""
    var limit: Int
    """`TOO_LARGE`: the limit."""
    var message: String
    """`JSON`: what the reader said, escaped and bounded."""
    var field: String
    """`INVALID`: the field, in the config's own spelling (`layers[1].license`)."""
    var defect: Defect
    """`INVALID`: what is wrong with it."""

    def __init__(
        out self,
        kind: UInt8,
        len: Int = 0,
        limit: Int = 0,
        message: String = "",
        field: String = "",
        defect: Defect = Defect.empty(),
    ):
        self.kind = kind
        self.len = len
        self.limit = limit
        self.message = message
        self.field = field
        self.defect = defect.copy()

    @staticmethod
    def too_large(len: Int, limit: Int) -> Self:
        """The document is `len` bytes, over the limit of `limit`."""
        return Self(Self.TOO_LARGE, len=len, limit=limit)

    @staticmethod
    def json(message: String) -> Self:
        """The document does not parse: `message`."""
        return Self(Self.JSON, message=message)

    @staticmethod
    def invalid(field: String, defect: Defect) -> Self:
        """The field `field` has the defect `defect`."""
        return Self(Self.INVALID, field=field, defect=defect)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.len == other.len
            and self.limit == other.limit
            and self.message == other.message
            and self.field == other.field
            and self.defect == other.defect
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_LARGE:
            writer.write("config is ", self.len, " bytes, over the limit of ", self.limit)
        elif self.kind == Self.JSON:
            writer.write("config does not parse: ", self.message)
        else:
            writer.write(self.field, ": ", self.defect)


struct ExpandError(Copyable, Equatable, Movable, Writable):
    """Why a placeholder string cannot be expanded."""

    # The text is not a valid placeholder string.
    comptime TEMPLATE: UInt8 = 0
    # A `${tree:NAME}` for a tree the bundle does not have.
    comptime UNKNOWN_TREE: UInt8 = 1
    # A `${developer_dir}` with no Xcode selected.
    comptime NO_DEVELOPER_DIR: UInt8 = 2

    var kind: UInt8
    """Which refusal."""
    var template_error: TemplateError
    """`TEMPLATE`: why the text is not a placeholder string."""
    var tree: TreeName
    """`UNKNOWN_TREE`: the tree."""

    def __init__(
        out self,
        kind: UInt8,
        template_error: TemplateError = TemplateError.nul(),
        tree: TreeName = TreeName(_checked="a"),
    ):
        self.kind = kind
        self.template_error = template_error.copy()
        self.tree = tree.copy()

    @staticmethod
    def template(why: TemplateError) -> Self:
        """The text is not a valid placeholder string."""
        return Self(Self.TEMPLATE, template_error=why)

    @staticmethod
    def unknown_tree(tree: TreeName) -> Self:
        """The bundle has no tree `tree`."""
        return Self(Self.UNKNOWN_TREE, tree=tree)

    @staticmethod
    def no_developer_dir() -> Self:
        """No Xcode is selected for `${developer_dir}`."""
        return Self(Self.NO_DEVELOPER_DIR)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.template_error == other.template_error and self.tree == other.tree

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TEMPLATE:
            writer.write(self.template_error)
        elif self.kind == Self.UNKNOWN_TREE:
            writer.write("the bundle has no tree ", debug_quoted(self.tree.as_str()))
        else:
            writer.write("no Xcode is selected for ${developer_dir}")


struct MaterialiseError(Copyable, Equatable, Movable, Writable):
    """Why a bundle cannot be materialised for a run."""

    # The config is not valid.
    comptime CONFIG: UInt8 = 0
    # A path the caller gave is not an absolute, normalised path.
    comptime BAD_PATH: UInt8 = 1
    # The config lists a writable tree and the caller gave no clone for it.
    comptime MISSING_WRITABLE: UInt8 = 2
    # The caller gave a clone for a tree the config does not list.
    comptime UNEXPECTED_WRITABLE: UInt8 = 3
    # A placeholder string of the run cannot be expanded.
    comptime EXPAND: UInt8 = 4
    # The job sets an environment name it may not.
    comptime JOB_ENV_NAME: UInt8 = 5
    # The environment is over the limit.
    comptime ENV_TOO_LARGE: UInt8 = 6
    # The job sets a name the bundle locked.
    comptime LOCKED: UInt8 = 7

    var kind: UInt8
    """Which refusal."""
    var config_error: Optional[ConfigError]
    """`CONFIG`: why the config is not valid."""
    var text: String
    """`BAD_PATH`: the path. `EXPAND`: which string (`env NAME`, `arg N` or
    `entrypoint NAME`). `JOB_ENV_NAME`, `LOCKED`: the name."""
    var tree: TreeName
    """`MISSING_WRITABLE`, `UNEXPECTED_WRITABLE`: the tree."""
    var expand_error: Optional[ExpandError]
    """`EXPAND`: why."""
    var why: EnvNameError
    """`JOB_ENV_NAME`: why."""
    var len: Int
    """`ENV_TOO_LARGE`: the size, with the `=` and the terminator of each."""
    var limit: Int
    """`ENV_TOO_LARGE`: the limit."""

    def __init__(
        out self,
        kind: UInt8,
        config_error: Optional[ConfigError] = Optional[ConfigError](None),
        text: String = "",
        tree: TreeName = TreeName(_checked="a"),
        expand_error: Optional[ExpandError] = Optional[ExpandError](None),
        why: EnvNameError = EnvNameError.malformed(),
        len: Int = 0,
        limit: Int = 0,
    ):
        self.kind = kind
        self.config_error = config_error.copy()
        self.text = text
        self.tree = tree.copy()
        self.expand_error = expand_error.copy()
        self.why = why.copy()
        self.len = len
        self.limit = limit

    @staticmethod
    def config(why: ConfigError) -> Self:
        """The config is not valid."""
        return Self(Self.CONFIG, config_error=Optional[ConfigError](why.copy()))

    @staticmethod
    def bad_path(path: String) -> Self:
        """`path` is not an absolute normalised path."""
        return Self(Self.BAD_PATH, text=path)

    @staticmethod
    def missing_writable(tree: TreeName) -> Self:
        """No writable clone was given for `tree`."""
        return Self(Self.MISSING_WRITABLE, tree=tree)

    @staticmethod
    def unexpected_writable(tree: TreeName) -> Self:
        """`tree` is not a writable tree of the bundle."""
        return Self(Self.UNEXPECTED_WRITABLE, tree=tree)

    @staticmethod
    def expand(what: String, source: ExpandError) -> Self:
        """The string `what` cannot be expanded: `source`."""
        return Self(Self.EXPAND, text=what, expand_error=Optional[ExpandError](source.copy()))

    @staticmethod
    def job_env_name(name: String, why: EnvNameError) -> Self:
        """The job may not set `name`: `why`."""
        return Self(Self.JOB_ENV_NAME, text=name, why=why)

    @staticmethod
    def env_too_large(len: Int, limit: Int) -> Self:
        """The environment is `len` bytes, over the limit of `limit`."""
        return Self(Self.ENV_TOO_LARGE, len=len, limit=limit)

    @staticmethod
    def locked(name: String) -> Self:
        """The bundle locked `name`."""
        return Self(Self.LOCKED, text=name)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text or self.tree != other.tree:
            return False
        if self.why != other.why or self.len != other.len or self.limit != other.limit:
            return False
        if Bool(self.config_error) != Bool(other.config_error):
            return False
        if Bool(self.config_error) and self.config_error.value() != other.config_error.value():
            return False
        if Bool(self.expand_error) != Bool(other.expand_error):
            return False
        if Bool(self.expand_error) and self.expand_error.value() != other.expand_error.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.CONFIG:
            writer.write(self.config_error.value())
        elif k == Self.BAD_PATH:
            writer.write("not an absolute normalised path: ", debug_quoted(self.text))
        elif k == Self.MISSING_WRITABLE:
            writer.write("no writable clone for tree ", debug_quoted(self.tree.as_str()))
        elif k == Self.UNEXPECTED_WRITABLE:
            writer.write("tree ", debug_quoted(self.tree.as_str()), " is not a writable tree of the bundle")
        elif k == Self.EXPAND:
            writer.write(self.text, ": ", self.expand_error.value())
        elif k == Self.JOB_ENV_NAME:
            writer.write("job env ", debug_quoted(self.text), ": ", self.why)
        elif k == Self.ENV_TOO_LARGE:
            writer.write("the environment is ", self.len, " bytes, over the limit of ", self.limit)
        else:
            writer.write("job env ", debug_quoted(self.text), " is locked by the bundle")
