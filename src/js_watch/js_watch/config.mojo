# =============================================================================
# config.mojo: the watcher's configuration file. Everything the watcher needs
# is here, and a secret is the path of a file, never the secret.
#
#     scheduler_id = "js"
#     cloud = "lambda"
#     status_url = "http://10.0.0.5:7300/v1/pools"
#     interval_secs = 60        # optional: time between ticks
#     stale_after_secs = 300    # optional: heartbeat alarm after this long without a tick
#     confirm_ticks = 2         # optional: ticks an instance must be unexplained
#     sweep_every_secs = 1800   # optional: time between sweeps for leftovers
#     repeat_after_secs = 3600  # optional: a holding alert is sent again this often
#
#     [lambda]
#     api_key_file = "/run/credentials/js-watch/lambda-key"
#     api_url = "https://..."   # optional: Lambda's address by default
#
#     [alerts]
#     webhook_url = "https://hooks.example.org/..."
#     webhook_token_file = "/run/credentials/js-watch/webhook-token"   # optional
#
# The port of crates/js-watch/src/config.rs. The Rust crate gets the shape of
# the file (an unknown key refused, a missing key, a value of the wrong type)
# from `serde`; komira's `toml` has no such layer, so the file is read into a
# flat list of what it holds (`_Entry`) and checked key by key in the order of
# the document, which is the order `serde` meets them in. The line a refusal
# names is found by reading the text of the file again (`_Lines`). A refusal
# names the line, the key and the type it expected, never a value.
# =============================================================================

from std.ffi import ErrNo

from libc.at_calls import OpenFlags, at_cwd, openat
from toml import TomlError, TomlKind, TomlRefusal, TomlValue, parse_toml

from .watcher import Settings

# The most seconds a duration holds as nanoseconds in a `UInt64`.
comptime _MAX_SECS: UInt64 = 18_446_744_073
comptime _NS: UInt64 = 1_000_000_000
comptime _TOP_KEYS = "one of `scheduler_id`, `cloud`, `status_url`, `interval_secs`, `stale_after_secs`, `confirm_ticks`, `sweep_every_secs`, `repeat_after_secs`, `lambda`, `alerts`"

# What a value of the file is.
comptime _STRING: Int = 0
comptime _INTEGER: Int = 1
comptime _TABLE: Int = 2
comptime _OTHER: Int = 3


@fieldwise_init
struct LambdaTable(Copyable, Movable, Equatable):
    """The `[lambda]` table."""

    var api_key_file: String
    """The file that holds the API key."""
    var api_url: Optional[String]
    """The API's address, when it is not Lambda's own."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both tables hold the same values."""
        return self.api_key_file == other.api_key_file and _same(self.api_url, other.api_url)

    def __ne__(self, other: Self) -> Bool:
        """Whether the tables differ."""
        return not (self == other)


@fieldwise_init
struct AlertsTable(Copyable, Movable, Equatable):
    """The `[alerts]` table."""

    var webhook_url: String
    """Where alerts are posted."""
    var webhook_token_file: Optional[String]
    """The file that holds the bearer token, when the receiver wants one."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both tables hold the same values."""
        return self.webhook_url == other.webhook_url and _same(self.webhook_token_file, other.webhook_token_file)

    def __ne__(self, other: Self) -> Bool:
        """Whether the tables differ."""
        return not (self == other)


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a configuration was refused. No kind repeats a value of the file.
    `kind` is one of `READ`, `SYNTAX`, `ZERO` and `NO_LAMBDA`; written, it
    reads `<path>: cannot be read: <reason>`, `<path>: <why>`, `<name> must be
    at least 1` or `[lambda] is required`."""

    comptime READ: Int = 0
    """The file cannot be read."""
    comptime SYNTAX: Int = 1
    """The file is not TOML of this shape."""
    comptime ZERO: Int = 2
    """A number that must be at least 1 is 0."""
    comptime NO_LAMBDA: Int = 3
    """The `[lambda]` table is missing and the cloud is Lambda."""

    var kind: Int
    """Which refusal."""
    var path: String
    """The file (`READ`, `SYNTAX`)."""
    var text: String
    """The operating system's reason (`READ`), what is wrong by line, key name
    and expected type (`SYNTAX`), or the name of the key (`ZERO`)."""

    def __init__(out self, kind: Int, path: String, text: String):
        """A refusal of `kind`."""
        self.kind = kind
        self.path = path.copy()
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self.kind == other.kind and self.path == other.path and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        """Whether the refusals differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Display text of the Rust error."""
        if self.kind == Self.READ:
            writer.write(self.path, ": cannot be read: ", self.text)
        elif self.kind == Self.SYNTAX:
            writer.write(self.path, ": ", self.text)
        elif self.kind == Self.ZERO:
            writer.write(self.text, " must be at least 1")
        else:
            writer.write("[lambda] is required")


# --- the text of the file, read again for its lines ---------------------------------


struct _Spot(Copyable, Movable):
    """A table header or a key of the file, with its line."""

    var table: String
    var key: String
    var line: Int
    var header: Bool

    def __init__(out self, table: String, key: String, line: Int, header: Bool):
        self.table = table.copy()
        self.key = key.copy()
        self.line = line
        self.header = header


def _trim(text: String) -> String:
    return String(text.strip())


def _unquoted(text: String) -> String:
    var name = _trim(text)
    var n = name.byte_length()
    if n >= 2 and (name.as_bytes()[0] == 34 or name.as_bytes()[0] == 39) and name.as_bytes()[n - 1] == name.as_bytes()[0]:
        return String(name[byte = 1 : n - 1])
    return name^


struct _Scan(Movable):
    """What the lines of a TOML text carry across: the quote of a multi-line
    string being read (0 for none) and how deep in brackets a multi-line value
    is."""

    var quote: UInt8
    var depth: Int

    def __init__(out self):
        self.quote = 0
        self.depth = 0

    def advance(mut self, bytes: Span[UInt8, _], start: Int):
        """Reads the rest of one line from `start`: strings are skipped over,
        a comment ends the line, brackets and braces count."""
        var i = start
        var n = len(bytes)
        while i < n:
            var c = bytes[i]
            if self.quote != 0:
                if c == 92 and self.quote == 34:
                    i += 2
                    continue
                if c == self.quote and i + 2 < n and bytes[i + 1] == c and bytes[i + 2] == c:
                    self.quote = 0
                    i += 3
                    continue
                i += 1
                continue
            if c == 35:
                return
            if c == 34 or c == 39:
                if i + 2 < n and bytes[i + 1] == c and bytes[i + 2] == c:
                    self.quote = c
                    i += 3
                    continue
                i += 1
                while i < n and bytes[i] != c:
                    if c == 34 and bytes[i] == 92:
                        i += 1
                    i += 1
                i += 1
                continue
            if c == 91 or c == 123:
                self.depth += 1
            elif (c == 93 or c == 125) and self.depth > 0:
                self.depth -= 1
            i += 1


struct _Lines(Movable):
    """The tables and keys of a file in document order, each with its line."""

    var spots: List[_Spot]

    def __init__(out self, text: String):
        self.spots = List[_Spot]()
        var table = String()
        var scan = _Scan()
        var number = 0
        for each in text.split("\n"):
            number += 1
            var line = String(each)
            var bytes = line.as_bytes()
            if scan.quote != 0 or scan.depth > 0:
                scan.advance(bytes, 0)
                continue
            var body = _trim(line)
            if body.byte_length() == 0 or body.as_bytes()[0] == 35:
                continue
            if body.as_bytes()[0] == 91:
                var inner = body.lstrip("[")
                var close = inner.find("]").or_else(-1)
                table = _unquoted(String(inner[byte=0:close])) if close >= 0 else String()
                self.spots.append(_Spot(table, String(), number, True))
                continue
            var equals = line.find("=").or_else(-1)
            if equals < 0:
                continue
            self.spots.append(_Spot(table, _unquoted(String(line[byte=0:equals])), number, False))
            scan.advance(bytes, equals + 1)

    def of_key(self, table: String, key: String) -> Int:
        """The line of `key` in `table` (`""` for the top), 0 when none."""
        for ref spot in self.spots:
            if not spot.header and spot.table == table and spot.key == key:
                return spot.line
        return 0

    def of_table(self, table: String) -> Int:
        """The line of the table `table`: its header, or the key of the top
        that holds it; 0 when none."""
        for ref spot in self.spots:
            if spot.header and spot.table == table:
                return spot.line
        return self.of_key(String(), table)

    def where_is(self, table: String, key: String) -> Int:
        """The line to name for `key` of `table`: its own, else its table's,
        else 1."""
        var line = self.of_key(table, key)
        if line == 0:
            line = self.of_table(table)
        return line if line > 0 else 1


# --- the values of the file -------------------------------------------------------------


struct _Entry(Copyable, Movable):
    """One value of the file: a key of the top (`table` empty) or of a table
    of the top."""

    var table: String
    var key: String
    var kind: Int
    var text: String
    var number: Int64

    def __init__(out self, table: String, key: String, value: TomlValue) raises TomlError:
        self.table = table.copy()
        self.key = key.copy()
        self.text = String()
        self.number = 0
        var kind = value.kind()
        if kind == TomlKind.STRING:
            self.kind = _STRING
            self.text = value.as_string()
        elif kind == TomlKind.INTEGER:
            self.kind = _INTEGER
            self.number = value.as_int()
        elif kind == TomlKind.TABLE:
            self.kind = _TABLE
        else:
            self.kind = _OTHER


def _entries(doc: TomlValue) raises TomlError -> List[_Entry]:
    """The keys of the document, and the keys of each table directly under
    it, in the order the document defines them."""
    var all = List[_Entry]()
    var top = doc.keys()
    for i in range(len(top)):
        var value = doc.get(top[i]).copy()
        all.append(_Entry(String(), top[i], value))
        if value.kind() == TomlKind.TABLE:
            var inner = value.keys()
            for j in range(len(inner)):
                all.append(_Entry(top[i], inner[j], value.get(inner[j])))
    return all^


struct _Shape:
    """The checks of the shape of a file, which raise the `ConfigError` that
    names the line."""

    var path: String
    var lines: _Lines

    def __init__(out self, path: String, var lines: _Lines):
        self.path = path.copy()
        self.lines = lines^

    def refuse(self, line: Int, said: String) -> ConfigError:
        """The refusal at `line` that says `said`."""
        return ConfigError(ConfigError.SYNTAX, self.path, String("line ", line, ": ", said))

    def unknown(self, table: String, key: String, expected: String) -> ConfigError:
        """The refusal of a key the table does not have."""
        return self.refuse(self.lines.where_is(table, key), String("unknown field `", key, "`, expected ", expected))

    def missing(self, table: String, key: String) -> ConfigError:
        """The refusal of a key the table needs."""
        var line = self.lines.of_table(table) if table.byte_length() > 0 else 1
        return self.refuse(line if line > 0 else 1, String("missing field `", key, "`"))

    def wrong(self, entry: _Entry, expected: String) -> ConfigError:
        """The refusal of a value of the wrong type or form: the key and the
        type, never the value."""
        var said = String('"', entry.key, '" has a wrong type or form, expected ', expected)
        return self.refuse(self.lines.where_is(entry.table, entry.key), said)

    def text(self, entry: _Entry, expected: String) raises ConfigError -> String:
        """The text of a string value."""
        if entry.kind != _STRING:
            raise self.wrong(entry, expected)
        return entry.text.copy()

    def number(self, entry: _Entry, most: Int64, expected: String) raises ConfigError -> UInt64:
        """The value of an integer of 0 to `most`."""
        if entry.kind != _INTEGER or entry.number < 0 or entry.number > most:
            raise self.wrong(entry, expected)
        return UInt64(entry.number)


def _lambda_table(shape: _Shape, entries: List[_Entry]) raises ConfigError -> LambdaTable:
    var key = Optional[String]()
    var url = Optional[String]()
    for ref entry in entries:
        if entry.table != "lambda":
            continue
        if entry.key == "api_key_file":
            key = Optional[String](shape.text(entry, "path string"))
        elif entry.key == "api_url":
            url = Optional[String](shape.text(entry, "a string"))
        else:
            raise shape.unknown("lambda", entry.key, "`api_key_file` or `api_url`")
    if not key:
        raise shape.missing("lambda", "api_key_file")
    return LambdaTable(key.value().copy(), url^)


def _alerts_table(shape: _Shape, entries: List[_Entry]) raises ConfigError -> AlertsTable:
    var url = Optional[String]()
    var token = Optional[String]()
    for ref entry in entries:
        if entry.table != "alerts":
            continue
        if entry.key == "webhook_url":
            url = Optional[String](shape.text(entry, "a string"))
        elif entry.key == "webhook_token_file":
            token = Optional[String](shape.text(entry, "path string"))
        else:
            raise shape.unknown("alerts", entry.key, "`webhook_url` or `webhook_token_file`")
    if not url:
        raise shape.missing("alerts", "webhook_url")
    return AlertsTable(url.value().copy(), token^)


struct Config(Copyable, Movable):
    """The configuration."""

    var scheduler_id: String
    """The scheduler whose machines are watched."""
    var cloud: String
    """The cloud: always `lambda`."""
    var status_url: String
    """The lease server's `GET /v1/pools`."""
    var alerts: AlertsTable
    """Where alerts go."""
    var _lambda: Optional[LambdaTable]
    var _interval: Optional[UInt64]
    var _stale_after: Optional[UInt64]
    var _confirm_ticks: Optional[UInt64]
    var _sweep_every: Optional[UInt64]
    var _repeat_after: Optional[UInt64]

    def __init__(out self):
        self.scheduler_id = String()
        self.cloud = String()
        self.status_url = String()
        self.alerts = AlertsTable(String(), None)
        self._lambda = None
        self._interval = None
        self._stale_after = None
        self._confirm_ticks = None
        self._sweep_every = None
        self._repeat_after = None

    @staticmethod
    def load(path: String) raises ConfigError -> Config:
        """Reads and checks the file at `path`. Raises the `ConfigError`
        naming the file and what is wrong."""
        var bytes = _read(path)
        var entries = List[_Entry]()
        try:
            entries = _entries(parse_toml(Span(bytes)))
        except e:
            raise ConfigError(ConfigError.SYNTAX, path, String("line ", max(e.line, 1), ": ", _refusal_words(e.refusal)))
        var shape = _Shape(path, _Lines(String(from_utf8_lossy=Span(bytes))))
        var config = Config()
        var has = List[String]()
        for ref entry in entries:
            if entry.table.byte_length() > 0:
                continue
            var key = entry.key.copy()
            if key == "scheduler_id":
                config.scheduler_id = shape.text(entry, "a string")
            elif key == "status_url":
                config.status_url = shape.text(entry, "a string")
            elif key == "cloud":
                if entry.kind != _STRING or entry.text != "lambda":
                    raise shape.wrong(entry, "`lambda`")
                config.cloud = entry.text.copy()
            elif key == "interval_secs":
                config._interval = Optional[UInt64](shape.number(entry, Int64.MAX, "u64"))
            elif key == "stale_after_secs":
                config._stale_after = Optional[UInt64](shape.number(entry, Int64.MAX, "u64"))
            elif key == "confirm_ticks":
                config._confirm_ticks = Optional[UInt64](shape.number(entry, 4294967295, "u32"))
            elif key == "sweep_every_secs":
                config._sweep_every = Optional[UInt64](shape.number(entry, Int64.MAX, "u64"))
            elif key == "repeat_after_secs":
                config._repeat_after = Optional[UInt64](shape.number(entry, Int64.MAX, "u64"))
            elif key == "lambda":
                if entry.kind != _TABLE:
                    raise shape.wrong(entry, "struct LambdaTable")
                config._lambda = Optional[LambdaTable](_lambda_table(shape, entries))
            elif key == "alerts":
                if entry.kind != _TABLE:
                    raise shape.wrong(entry, "struct AlertsTable")
                config.alerts = _alerts_table(shape, entries)
            else:
                raise shape.unknown("", key, _TOP_KEYS)
            has.append(key^)
        var required: List[String] = ["scheduler_id", "cloud", "status_url", "alerts"]
        for i in range(len(required)):
            if required[i] not in has:
                raise shape.missing("", required[i])
        _not_zero(path, "interval_secs", config._interval)
        _not_zero(path, "stale_after_secs", config._stale_after)
        _not_zero(path, "confirm_ticks", config._confirm_ticks)
        _not_zero(path, "sweep_every_secs", config._sweep_every)
        _not_zero(path, "repeat_after_secs", config._repeat_after)
        return config^

    def interval_ns(self) -> UInt64:
        """The time between ticks, in nanoseconds (60 seconds unless the file
        says)."""
        return _seconds(self._interval, 60)

    def settings(self) -> Settings:
        """The watcher's settings: stale after 300 seconds, 2 confirming
        ticks, a sweep every 1800 seconds and a repeat after 3600 unless the
        file says."""
        var ticks = self._confirm_ticks.value() if self._confirm_ticks else UInt64(2)
        return Settings(
            _seconds(self._stale_after, 300),
            Int(ticks),
            _seconds(self._sweep_every, 1800),
            _seconds(self._repeat_after, 3600),
        )

    def lambda_table(self) raises ConfigError -> LambdaTable:
        """The `[lambda]` table. Raises `NO_LAMBDA` when the file has none."""
        if not self._lambda:
            raise ConfigError(ConfigError.NO_LAMBDA, String(), String())
        return self._lambda.value().copy()


def _not_zero(path: String, name: String, value: Optional[UInt64]) raises ConfigError:
    """Raises the `ZERO` refusal of `name` when the file gives it as 0."""
    if value and value.value() == 0:
        raise ConfigError(ConfigError.ZERO, path, name)


def _seconds(value: Optional[UInt64], default: UInt64) -> UInt64:
    """`value` seconds (or `default`) as nanoseconds, held at what a `UInt64`
    of nanoseconds can say."""
    var secs = value.value() if value else default
    return min(secs, _MAX_SECS) * _NS


def _refusal_words(refusal: TomlRefusal) -> String:
    """A fixed word for what the parser refused: never a key or a value of the
    file."""
    if refusal == TomlRefusal.NOT_UTF8:
        return "the file is not UTF-8"
    if refusal == TomlRefusal.CONTROL_CHARACTER:
        return "a control character where TOML allows none"
    if refusal == TomlRefusal.UNTERMINATED_STRING:
        return "a string is not closed"
    if refusal == TomlRefusal.BAD_ESCAPE:
        return "an escape in a string is not one TOML defines"
    if refusal == TomlRefusal.BAD_NUMBER:
        return "a number is not written as TOML writes one"
    if refusal == TomlRefusal.INTEGER_OVERFLOW:
        return "an integer is outside 64 bits"
    if refusal == TomlRefusal.BAD_DATETIME:
        return "a date or time is not valid"
    if refusal == TomlRefusal.DUPLICATE_KEY:
        return "a key or a table is defined twice"
    if refusal == TomlRefusal.NESTING_TOO_DEEP:
        return "tables or arrays are nested too deep"
    return "the text is not TOML"


def _os_error(code: Int) -> String:
    """An errno as Rust's `io::Error` writes it:
    `No such file or directory (os error 2)`."""
    return String(ErrNo(code)) + " (os error " + String(code) + ")"


def _read(path: String) raises ConfigError -> List[UInt8]:
    """The bytes of the file at `path`, or the `READ` refusal."""
    var bytes = List[UInt8]()
    var why = String()
    try:
        var opened = openat(at_cwd(), path, OpenFlags.READ_ONLY)
        try:
            with open("/dev/fd/" + String(Int(opened.raw())), "r") as file:
                bytes = file.read_bytes()
        except e:
            why = String(e)
        _ = opened^
    except failed:
        why = _os_error(Int(failed.code))
    if why.byte_length() > 0:
        raise ConfigError(ConfigError.READ, path, why)
    return bytes^
