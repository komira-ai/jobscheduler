# =============================================================================
# table.mojo: the types of the tables js-api-gateway writes for Mojo,
# `routes()`, `schema()` and `decodes()` (routes.mojo).
#
# The Mojo form of what the Rust gateway reads from descriptors at run time:
# `Route` is a row of `ROUTES` (crates/js-api-gateway/src/gateway.rs), and
# `MessageInfo` and `FieldInfo` are what the request decoder (src/input.rs)
# asks of a `MessageDescriptor` and a `FieldDescriptor`: the field named by a
# JSON or a proto name, its number, what it holds, whether it is a list or a
# map and whether it has presence. Mojo has no reflection, so the generator
# writes them for the messages the 14 requests reach. The values are the Rust
# generator's; nothing here derives them.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================


struct FieldKind:
    """What a field holds, as far as the request decoder tells apart: the
    ten integer kinds are one, because the proto3 JSON mapping reads a JSON
    number for each of them only when it is an exact integer."""

    # A `bool`, which a query writes as `true` or `false`.
    comptime BOOL: Int = 1
    # A `string`.
    comptime STRING: Int = 2
    # One of the ten integer kinds.
    comptime INTEGER: Int = 3
    # A message (the full name is in `FieldInfo.message`).
    comptime MESSAGE: Int = 4
    # Any other kind: floats, bytes, enums.
    comptime OTHER: Int = 5


struct FieldShape:
    """How many values a field holds."""

    # One value, or none.
    comptime SINGLE: Int = 1
    # A `repeated` field.
    comptime LIST: Int = 2
    # A `map` field: a JSON object.
    comptime MAP: Int = 3


@fieldwise_init
struct Route(Copyable, Movable):
    """One route of the gateway: a method of the job service served at a verb
    and a path, as its `google.api.http` option declares it."""

    # The HTTP method, `GET` or `POST`.
    var verb: String
    # The path template as the option spells it, such as `/v1/jobs/{job_id}:cancel`.
    var template: String
    # The method's name in the service, such as `GetJob`.
    var rpc: String
    # The body is the request message (`body: "*"`); otherwise the route takes
    # no body and its query string sets the fields its path does not.
    var body: Bool
    # The HTTP status of a success: 200, or 201 for `SubmitJob`.
    var status: Int
    # The full name of the request message.
    var input: String
    # The full name of the response message.
    var output: String


@fieldwise_init
struct FieldInfo(Copyable, Movable):
    """One field of a message."""

    # The name in the `.proto` file, such as `job_id`.
    var name: String
    # The lowerCamelCase JSON name, such as `jobId`.
    var json: String
    # The field number.
    var number: Int
    # What the field holds; for a map field `OTHER` (its value is in `value`).
    var kind: Int
    # One of the `FieldShape` codes.
    var shape: Int
    # The full name of the message the field holds (or, for a map, its values
    # hold); empty for any other kind.
    var message: String
    # The kind of a map field's values; `OTHER` for any other field.
    var value: Int
    # Whether the field has presence: a message, an `optional` field or a
    # member of a `oneof`. Such a field is set when it is given, even at its
    # default; any other is set when it is not at its default.
    var explicit: Bool

    def held(self) -> Int:
        """The kind of what the field holds: its own, or its values' for a
        map."""
        if self.shape == FieldShape.MAP:
            return self.value
        return self.kind


struct MessageInfo(Copyable, Movable):
    """A message and its fields, in the order of their numbers."""

    # The full name, such as `jobscheduler.v1.JobSpec`.
    var name: String
    # The fields, by number.
    var fields: List[FieldInfo]

    def __init__(out self, var name: String):
        """A message of `name` with no field yet."""
        self.name = name^
        self.fields = List[FieldInfo]()

    def add(
        mut self,
        var name: String,
        var json: String,
        number: Int,
        kind: Int,
        shape: Int,
        var message: String,
        value: Int,
        explicit: Bool,
    ):
        """Adds a field."""
        self.fields.append(FieldInfo(name^, json^, number, kind, shape, message^, value, explicit))

    def lookup(self, key: String) -> Int:
        """The index of the field `key` names, by its JSON name or else its
        proto name; -1 when no field has either."""
        for i in range(len(self.fields)):
            if self.fields[i].json == key:
                return i
        for i in range(len(self.fields)):
            if self.fields[i].name == key:
                return i
        return -1

    def by_name(self, name: String) -> Int:
        """The index of the field whose proto name is `name`; -1 when none."""
        for i in range(len(self.fields)):
            if self.fields[i].name == name:
                return i
        return -1


struct Schema(Copyable, Movable):
    """The messages of a table, found by their full names. The schema ends
    with a message of no name and no field, which `find` answers for a name
    the table does not hold, so that a lookup in it finds no field."""

    # The messages, in the table's order, then the empty one.
    var messages: List[MessageInfo]

    def __init__(out self, var messages: List[MessageInfo]):
        """A schema of `messages`."""
        self.messages = messages^
        self.messages.append(MessageInfo(String("")))

    def find(self, name: String) -> Int:
        """The index of the message `name` (a full name); the index of the
        empty message when the schema has none."""
        var last = len(self.messages) - 1
        for i in range(last):
            if self.messages[i].name == name:
                return i
        return last
