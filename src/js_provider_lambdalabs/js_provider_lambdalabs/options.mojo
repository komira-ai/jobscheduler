# =============================================================================
# options.mojo: the `[[option]]` rows of the configuration: the allow list of
# the Lambda instance types the provider may use. Parsing and checking only;
# nothing chooses among the rows here.
#
# The port of `options.rs` of the Rust crate js-provider-lambdalabs. A row
# names an instance type and nothing else. The GPU facts of each type (its
# model, count and memory) come from the package's code (`catalog.mojo`), never
# from configuration. A row written for an earlier release may still carry
# `gpu_class` and `gpus`: they are accepted, not checked and ignored, and each
# such row gives one warning that names its instance type. Any other key in a
# row is refused.
#
# What differs from the Rust crate: the warnings are returned as data
# (`Parsed.warnings`) and `parse` logs them; the words of a TOML syntax error
# are komira's `toml` package's.
# =============================================================================

import log
from log import ArgStr
from toml import TomlKind, TomlValue, parse_toml

from .error import cut

# The most characters of a TOML error that a syntax error quotes.
comptime _QUOTED: Int = 400


@fieldwise_init
struct OptionRow(Copyable, Movable, Equatable, Writable):
    """One instance type the provider may use."""

    # Lambda's name for the type, such as `gpu_1x_a10`.
    var instance_type: String

    def __eq__(self, other: Self) -> Bool:
        return self.instance_type == other.instance_type

    def __ne__(self, other: Self) -> Bool:
        return self.instance_type != other.instance_type

    def write_to(self, mut writer: Some[Writer]):
        """Writes the row as Rust's `Debug` does."""
        writer.write('OptionRow { instance_type: "', self.instance_type, '" }')


struct OptionsError(Copyable, Movable, Equatable, Writable):
    """Why a table was refused. `kind` is one of `SYNTAX`, `NO_ROWS`, `ROW` and
    `DUPLICATE`; `text` is what went wrong (`SYNTAX`) or the instance type
    (`DUPLICATE`), `row` the row's position counting from 1 and `why` what is
    wrong with it (`ROW`). Written as a sentence that starts with `option
    table`."""

    # The kind of refusal.
    var kind: Int
    # The TOML error (`SYNTAX`) or the instance type (`DUPLICATE`).
    var text: String
    # The row's position, counting from 1 (`ROW`).
    var row: Int
    # What is wrong with the row (`ROW`).
    var why: String

    # The text is not TOML of the expected shape (an unknown key in a row, a
    # missing key, a value of the wrong type).
    comptime SYNTAX: Int = 0
    # The text holds no `[[option]]` row.
    comptime NO_ROWS: Int = 1
    # A row is unusable.
    comptime ROW: Int = 2
    # Two rows name the same instance type.
    comptime DUPLICATE: Int = 3

    def __init__(out self, kind: Int, var text: String, row: Int, var why: String):
        self.kind = kind
        self.text = text^
        self.row = row
        self.why = why^

    @staticmethod
    def Syntax(var text: String) -> Self:
        """The text is not the shape of a table."""
        return Self(Self.SYNTAX, text^, 0, String())

    @staticmethod
    def NoRows() -> Self:
        """The text holds no row."""
        return Self(Self.NO_ROWS, String(), 0, String())

    @staticmethod
    def Row(row: Int, var why: String) -> Self:
        """The row `row` (from 1) is unusable for `why`."""
        return Self(Self.ROW, String(), row, why^)

    @staticmethod
    def Duplicate(var instance_type: String) -> Self:
        """Two rows name `instance_type`."""
        return Self(Self.DUPLICATE, instance_type^, 0, String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.row == other.row
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind."""
        if self.kind == Self.SYNTAX:
            writer.write("option table: ", self.text)
        elif self.kind == Self.NO_ROWS:
            writer.write("option table: no [[option]] row")
        elif self.kind == Self.ROW:
            writer.write("option table: row ", self.row, ": ", self.why)
        else:
            writer.write("option table: instance type ", self.text, " is listed twice")


def instance_type_name(name: String) -> Bool:
    """Whether `name` is an instance-type name: 1 to 64 lower case letters,
    digits or `_`."""
    var n = name.byte_length()
    if n < 1 or n > 64:
        return False
    for b in name.as_bytes():
        if not ((b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39) or b == 0x5F):
            return False
    return True


struct OptionTable(Copyable, Movable):
    """The rows, in the order the file lists them."""

    var _rows: List[OptionRow]

    def __init__(out self, var rows: List[OptionRow]):
        self._rows = rows^

    @staticmethod
    def from_rows(var rows: List[OptionRow]) -> Self:
        """A table of `rows`, which the caller has checked: each row's instance
        type is 1 to 64 lower case letters, digits or `_`, no two rows name one
        type, and there is at least one row (`parse` and the `lambdalabs` kind
        check as much)."""
        return Self(rows^)

    @staticmethod
    def empty() -> Self:
        """A table with no row, for a caller that never launches (it has no
        instance type to offer): a tool that only reads or terminates."""
        return Self(List[OptionRow]())

    @staticmethod
    def parse(text: String) raises OptionsError -> Self:
        """Reads the `[[option]]` rows of `text`, a TOML document; keys outside
        `option` are left to the file's other readers. A row is

        ```toml
        [[option]]
        instance_type = "gpu_1x_a10"
        ```

        A row that also carries `gpu_class` or `gpus` parses as the row without
        them and logs one warning naming its instance type, once the whole table
        is accepted. Raises `OptionsError` naming the row that broke a rule."""
        var parsed = Self.parse_with_warnings(text)
        for warning in parsed.warnings:
            log.warn["{}", "js_provider_lambdalabs"](ArgStr(warning))
        return parsed.table.copy()

    @staticmethod
    def parse_with_warnings(text: String) raises OptionsError -> Parsed:
        """As `parse`, and the warnings are returned, one per row that carries
        `gpu_class` or `gpus`, instead of logged. A refused table has none."""
        var document = _document(text)
        var found = _rows(document)
        if len(found) == 0:
            raise OptionsError.NoRows()
        var rows = List[OptionRow]()
        var old_shape = List[String]()
        for i in range(len(found)):
            var name = found[i].instance_type.copy()
            if not instance_type_name(name):
                raise OptionsError.Row(i + 1, "instance_type must be 1 to 64 lower case letters, digits or '_'")
            for row in rows:
                if row.instance_type == name:
                    raise OptionsError.Duplicate(name^)
            if found[i].old_shape:
                old_shape.append(name.copy())
            rows.append(OptionRow(name^))
        var warnings = List[String]()
        for name in old_shape:
            warnings.append(
                "option row "
                + name
                + ": gpu_class and gpus are ignored; the GPU facts of an instance type come from "
                "js-provider-lambdalabs, so remove them from the row"
            )
        return Parsed(Self(rows^), warnings^)

    def rows(self) -> List[OptionRow]:
        """The rows."""
        return self._rows.copy()

    def get(self, name: String) -> Optional[OptionRow]:
        """The row for the instance type `name`."""
        for row in self._rows:
            if row.instance_type == name:
                return Optional[OptionRow](row.copy())
        return None


struct Parsed(Movable):
    """A table that was accepted and the warnings it earned."""

    # The table.
    var table: OptionTable
    # One text per row that carries `gpu_class` or `gpus`.
    var warnings: List[String]

    def __init__(out self, var table: OptionTable, var warnings: List[String]):
        self.table = table^
        self.warnings = warnings^


struct _Raw(Copyable, Movable):
    """A row as written."""

    var instance_type: String
    # Whether it carries `gpu_class` or `gpus`.
    var old_shape: Bool

    def __init__(out self, var instance_type: String, old_shape: Bool):
        self.instance_type = instance_type^
        self.old_shape = old_shape


def _document(text: String) raises OptionsError -> TomlValue:
    """The TOML document in `text`."""
    try:
        return parse_toml(text.as_bytes())
    except e:
        raise OptionsError.Syntax(cut(String(e), _QUOTED))


def _syntax(why: String) -> OptionsError:
    return OptionsError.Syntax(cut(why, _QUOTED))


def _child(value: TomlValue, key: String) -> TomlValue:
    """The member `key` of the table `value`, which holds it."""
    var item = TomlValue(TomlKind.TABLE)
    try:
        item = value.get(key).copy()
    except:
        pass
    return item^


def _element(value: TomlValue, index: Int) -> TomlValue:
    """The element `index` of the array `value`, which holds it."""
    var item = TomlValue(TomlKind.TABLE)
    try:
        item = value.at(index).copy()
    except:
        pass
    return item^


def _keys(value: TomlValue) -> List[String]:
    """The keys of the table `value`."""
    var names = List[String]()
    try:
        names = value.keys()
    except:
        pass
    return names^


def _string(value: TomlValue) -> String:
    """The text of the string `value`."""
    var text = String()
    try:
        text = value.as_string()
    except:
        pass
    return text^


def _rows(document: TomlValue) raises OptionsError -> List[_Raw]:
    """The `[[option]]` rows of a document, as written: each must be a table of
    a string `instance_type` and, besides, only `gpu_class` and `gpus`."""
    var found = List[_Raw]()
    if not document.has("option"):
        return found^
    var option = _child(document, "option")
    if option.kind() != TomlKind.ARRAY:
        raise _syntax("invalid type: `option` must be an array of tables")
    for i in range(len(option)):
        var row = _element(option, i)
        if row.kind() != TomlKind.TABLE:
            raise _syntax("invalid type: every `option` must be a table")
        var old_shape = False
        for key in _keys(row):
            if key == "gpu_class" or key == "gpus":
                old_shape = True
            elif key != "instance_type":
                raise _syntax("unknown field `" + key + "`, expected one of `instance_type`, `gpu_class`, `gpus`")
        if not row.has("instance_type"):
            raise _syntax("missing field `instance_type`")
        var name = _child(row, "instance_type")
        if name.kind() != TomlKind.STRING:
            raise _syntax("invalid type: `instance_type` must be a string")
        found.append(_Raw(_string(name), old_shape))
    return found^
