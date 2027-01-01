# =============================================================================
# record.mojo: the hook record: what a step did, kept where the next step (or a
# rerun of the same one) finds it.
#
# Ports crates/js-lease-server/src/update_hook/record.rs. The record is
# `state_dir/record.json`, kept through hostkeeper_hook's `Held`: the lock, the
# checks of the directory and of every directory above it, and the save that is
# the old record or the new one and never a part of either are its. This module
# holds what is the server's: the record, its schema, and the rules a record is
# held to (`validate`). A record whose schema is newer than `SCHEMA` is
# read-only: it is not loaded, and it is not overwritten.
#
# Each mark is written before the act it names, so a step that is killed leaves
# the mark of every act it may have made; a rerun asks the machine whether the
# act happened.
#
# Differences from the Rust code:
# - the JSON is built and read by hand (`to_json`, `from_json`) in the field
#   order and with the rules of the Rust derive: an unknown field is refused, a
#   missing `Option` field is none, a missing other field is refused, and an
#   `Option` is `null` when none;
# - a record is not shared with the Rust hook's files byte for byte in a test
#   here (no fixture of the Rust hook's files is kept in this repository); the
#   tests build records and read back what the save wrote;
# - `Invalid` is one struct with a kind, and `validate` raises it.
# =============================================================================

from json import JsonValue
from hostkeeper_hook import Document, Held as _Held, StateError as _StateError

from .args import quoted
from .declaration import Declaration
from .params import Params
from .paths import same_optional, same_path
from .reason import Reason as HookReason

comptime RECORD_SCHEMA: UInt32 = 1
"""The schema this hook writes and reads (`Record.SCHEMA`)."""


struct Rollback(Copyable, Equatable, Movable):
    """The marks of `rollback`'s acts."""

    var stop_begun: Bool
    """The stop of the staged release is begun."""
    var link_restored: Bool
    """The move of the link back to the previous release is begun."""
    var start_issued: Bool
    """The start of the unit on the previous release is begun."""
    var serving_ok: Bool
    """The previous release was seen holding the writer lock."""

    def __init__(out self):
        self.stop_begun = False
        self.link_restored = False
        self.start_issued = False
        self.serving_ok = False

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stop_begun == other.stop_begun
            and self.link_restored == other.link_restored
            and self.start_issued == other.start_issued
            and self.serving_ok == other.serving_ok
        )

    def to_json(self) raises -> JsonValue:
        """The marks as a JSON object."""
        var object = JsonValue.empty_object()
        object.set_member("stop_begun", JsonValue.from_bool(self.stop_begun))
        object.set_member("link_restored", JsonValue.from_bool(self.link_restored))
        object.set_member("start_issued", JsonValue.from_bool(self.start_issued))
        object.set_member("serving_ok", JsonValue.from_bool(self.serving_ok))
        return object^

    @staticmethod
    def from_json(value: JsonValue) raises -> Rollback:
        """The marks `value` holds; an unknown or missing field is refused."""
        _known(value, ["stop_begun", "link_restored", "start_issued", "serving_ok"])
        var out = Rollback()
        out.stop_begun = _bool(value, "stop_begun")
        out.link_restored = _bool(value, "link_restored")
        out.start_issued = _bool(value, "start_issued")
        out.serving_ok = _bool(value, "serving_ok")
        return out^


def _known(value: JsonValue, names: List[String]) raises:
    """Refuses a JSON value that is not an object or holds a member not in
    `names`."""
    if not value.is_object():
        raise Error("invalid type: expected a map")
    for i in range(value.num_members()):
        var key = value.key_at(i)
        var found = False
        for j in range(len(names)):
            if names[j] == key:
                found = True
        if not found:
            raise Error("unknown field `" + key + "`")


def _bool(value: JsonValue, key: String) raises -> Bool:
    """The boolean `key` of `value`, which must be there."""
    if not value.has(key):
        raise Error("missing field `" + key + "`")
    var member = value.get(key)
    if not member.is_bool():
        raise Error("invalid type: `" + key + "` must be a boolean")
    return member.as_bool()


def _text(value: JsonValue, key: String) raises -> String:
    """The string `key` of `value`, which must be there."""
    if not value.has(key):
        raise Error("missing field `" + key + "`")
    var member = value.get(key)
    if not member.is_string():
        raise Error("invalid type: `" + key + "` must be a string")
    return member.as_string()


def _opt_text(value: JsonValue, key: String) raises -> Optional[String]:
    """The string `key` of `value`, none when it is absent or null."""
    if not value.has(key):
        return None
    var member = value.get(key)
    if member.is_null():
        return None
    if not member.is_string():
        raise Error("invalid type: `" + key + "` must be a string or null")
    return Optional[String](member.as_string())


def _opt_json(value: Optional[String]) -> JsonValue:
    """An optional string as JSON: the string, or null."""
    if value:
        return JsonValue.from_string(value.value())
    return JsonValue.null()


struct Record(Copyable, Document, Movable):
    """The hook record."""

    comptime SCHEMA: UInt32 = RECORD_SCHEMA
    comptime Reason = HookReason

    var schema: UInt32
    """The format of this file; see `SCHEMA`."""
    var target: String
    """The version being installed."""
    var previous: Optional[String]
    """The version that runs now; none on a first install."""
    var staged: String
    """The staged release directory of `target`."""
    var previous_target: Optional[String]
    """Where the release link pointed when `prepare` read it: the previous
    release, none on a first install (no link)."""
    var unit: String
    """The unit that runs the server."""
    var holder: Optional[String]
    """Who held the store's writer lock when `prepare` probed it; none when
    nobody did (the server was stopped). An opaque identifier: `verify` asks
    for another, by equality."""
    var store_schema: Optional[UInt32]
    """The schema version the store held when `prepare` read it; none when the
    store's backend has no reader of it that leaves the store alone (SQLite)."""
    var stop_begun: Bool
    """The stop is begun: written before `cutover` stops the unit. The commit."""
    var link_moved: Bool
    """The move of the link to the staged release is begun."""
    var start_issued: Bool
    """The start of the unit on the staged release is begun."""
    var verify_ok: Bool
    """A `verify` succeeded."""
    var rb: Rollback
    """What `rollback` has done."""
    var rb_holder: Optional[String]
    """Who held the writer lock when `rollback` probed it before its first
    act; none when nobody did, and until that act. Written in the same save as
    the first of `rb`'s marks; the previous release proves itself by holding
    the lock as someone else."""

    def __init__(
        out self, params: Params, var previous_target: Optional[String]
    ):
        """The record `prepare` writes: what it saw, nothing done."""
        self.schema = RECORD_SCHEMA
        self.target = params.target_version.copy()
        self.previous = params.previous_version.copy()
        self.staged = params.staged_release.copy()
        self.previous_target = previous_target^
        self.unit = params.unit.copy()
        self.holder = None
        self.store_schema = None
        self.stop_begun = False
        self.link_moved = False
        self.start_issued = False
        self.verify_ok = False
        self.rb = Rollback()
        self.rb_holder = None

    def __eq__(self, other: Self) -> Bool:
        return (
            self.schema == other.schema
            and self.target == other.target
            and self.previous == other.previous
            and self.staged == other.staged
            and self.previous_target == other.previous_target
            and self.unit == other.unit
            and self.holder == other.holder
            and self.store_schema == other.store_schema
            and self.stop_begun == other.stop_begun
            and self.link_moved == other.link_moved
            and self.start_issued == other.start_issued
            and self.verify_ok == other.verify_ok
            and self.rb == other.rb
            and self.rb_holder == other.rb_holder
        )

    @staticmethod
    def locked() -> HookReason:
        """The reason of a lock that another holder has."""
        return HookReason.LOCKED

    @staticmethod
    def state_invalid() -> HookReason:
        """The reason of every other state error."""
        return HookReason.STATE_INVALID

    def to_json(self) raises -> JsonValue:
        """The record as a JSON object, in the order of its fields."""
        var object = JsonValue.empty_object()
        object.set_member("schema", JsonValue.from_u64(UInt64(self.schema)))
        object.set_member("target", JsonValue.from_string(self.target.copy()))
        object.set_member("previous", _opt_json(self.previous))
        object.set_member("staged", JsonValue.from_string(self.staged.copy()))
        object.set_member("previous_target", _opt_json(self.previous_target))
        object.set_member("unit", JsonValue.from_string(self.unit.copy()))
        object.set_member("holder", _opt_json(self.holder))
        if self.store_schema:
            object.set_member(
                "store_schema", JsonValue.from_u64(UInt64(self.store_schema.value()))
            )
        else:
            object.set_member("store_schema", JsonValue.null())
        object.set_member("stop_begun", JsonValue.from_bool(self.stop_begun))
        object.set_member("link_moved", JsonValue.from_bool(self.link_moved))
        object.set_member("start_issued", JsonValue.from_bool(self.start_issued))
        object.set_member("verify_ok", JsonValue.from_bool(self.verify_ok))
        object.set_member("rb", self.rb.to_json())
        object.set_member("rb_holder", _opt_json(self.rb_holder))
        return object^

    @staticmethod
    def from_json(value: JsonValue) raises -> Record:
        """The record `value` holds; an unknown field, a missing required one
        or one of the wrong type is refused."""
        _known(
            value,
            [
                "schema",
                "target",
                "previous",
                "staged",
                "previous_target",
                "unit",
                "holder",
                "store_schema",
                "stop_begun",
                "link_moved",
                "start_issued",
                "verify_ok",
                "rb",
                "rb_holder",
            ],
        )
        var blank = Params(
            _text(value, "staged"),
            None,
            _text(value, "target"),
            _opt_text(value, "previous"),
            0,
            None,
            _text(value, "unit"),
        )
        var out = Record(blank, _opt_text(value, "previous_target"))
        if not value.has("schema"):
            raise Error("missing field `schema`")
        var schema = value.get("schema")
        if not schema.is_integral_number():
            raise Error("invalid type: `schema` must be an integer")
        out.schema = UInt32(schema.as_uint64())
        out.holder = _opt_text(value, "holder")
        if value.has("store_schema") and not value.get("store_schema").is_null():
            var found = value.get("store_schema")
            if not found.is_integral_number():
                raise Error("invalid type: `store_schema` must be an integer")
            out.store_schema = Optional[UInt32](UInt32(found.as_uint64()))
        out.stop_begun = _bool(value, "stop_begun")
        out.link_moved = _bool(value, "link_moved")
        out.start_issued = _bool(value, "start_issued")
        out.verify_ok = _bool(value, "verify_ok")
        if not value.has("rb"):
            raise Error("missing field `rb`")
        out.rb = Rollback.from_json(value.get("rb"))
        out.rb_holder = _opt_text(value, "rb_holder")
        return out^


comptime Held = _Held[Record]
"""The state directory, checked and locked, with the server's `Record` in it.
The lock is released when this is dropped."""

comptime StateError = _StateError
"""Why the state could not be used: `locked` for a second holder,
`state_invalid` for everything else."""


struct Invalid(Copyable, Equatable, Movable, Writable):
    """A rule of this hook that a record breaks."""

    comptime UNIT: UInt8 = 0
    """The record's unit is not the declared one, or not the one `--unit`
    names."""
    comptime OTHER_UPDATE: UInt8 = 1
    """The record is of another update: its staged release, target version or
    previous release is not the params table's."""

    var kind: UInt8
    """Which rule."""
    var unit: String
    """`UNIT`: the record's unit."""

    def __init__(out self, kind: UInt8, var unit: String):
        self.kind = kind
        self.unit = unit^

    @staticmethod
    def of_unit(var unit: String) -> Invalid:
        """The record's unit is `unit`, which is not the declared one."""
        return Invalid(Self.UNIT, unit^)

    @staticmethod
    def other_update() -> Invalid:
        """The record is of another update than the params table's."""
        return Invalid(Self.OTHER_UPDATE, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.unit == other.unit

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNIT:
            writer.write(
                "the record's unit ",
                quoted(self.unit),
                " is not the declared unit named by --unit",
            )
        else:
            writer.write(
                "the record is of another update than the params table's"
            )


def validate(
    record: Record, declaration: Declaration, params: Params
) raises Invalid:
    """Holds `record` to the declaration and the params table: the declared
    unit, the one `--unit` names, and the update the table is of.

    Raises the first `Invalid` rule the record breaks."""
    if record.unit != declaration.unit or record.unit != params.unit:
        raise Invalid.of_unit(record.unit.copy())
    var same = (
        same_path(record.staged, params.staged_release)
        and record.target == params.target_version
        and same_optional(record.previous_target, params.previous_release)
    )
    if not same:
        raise Invalid.other_update()
