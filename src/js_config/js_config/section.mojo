# =============================================================================
# section.mojo: one table of the configuration file and the readers of its
# fields.
#
# The port of `crates/js-lease-server/src/file/section.rs`. Each refusal names
# the table and the field and never repeats the value. A reader TAKES its key:
# Rust's `map.remove(key)`; komira's `TomlValue` cannot drop a key, so the
# section lists the keys taken and a taken key reads as absent afterwards.
# Keys are visited in sorted byte order, as Rust's `toml::Table` (a BTreeMap)
# visits them.
# =============================================================================

from toml import TomlKind, TomlValue

from js_types import MemoryPercent, ResourceClass, MEMORY_PERCENT_KEY

from js_config.address import SocketAddr
from js_config.duration import parse_duration
from js_config.numbers import MIXED_UNSERVED, cents
from js_config.refusal import StartupError
from js_config.text import contains_word, joined, quoted, sorted_words


def _text_of(value: TomlValue) -> String:
    """The text of a string value; empty for any other kind."""
    var out = String()
    try:
        out = value.as_string()
    except:
        pass
    return out^


def _int_of(value: TomlValue) -> Int64:
    """The number of an integer value; 0 for any other kind."""
    var out = Int64(0)
    try:
        out = value.as_int()
    except:
        pass
    return out


def _bool_of(value: TomlValue) -> Bool:
    """The flag of a boolean value; false for any other kind."""
    var out = False
    try:
        out = value.as_bool()
    except:
        pass
    return out


def _items_of(value: TomlValue) -> List[TomlValue]:
    """The elements of an array value (or the values of a table), copied."""
    var out = List[TomlValue]()
    for i in range(len(value)):
        try:
            out.append(value.at(i).copy())
        except:
            pass
    return out^


struct Section(Copyable, Movable):
    """One table of the file, and where it is, for the messages."""

    var _table: TomlValue
    var head: String
    """The start of every place this section names: `pool "gpu": ` or
    `server.`; a key is appended to it."""
    var _taken: List[String]

    def __init__(out self, var table: TomlValue, var head: String):
        """The section of `table`, whose messages start with `head`."""
        self._table = table^
        self.head = head^
        self._taken = List[String]()

    def has(self, key: String) -> Bool:
        """Whether the table holds `key` and no reader has taken it."""
        if contains_word(self._taken, key):
            return False
        return self._table.has(key)

    def keys(self) -> List[String]:
        """The keys not yet taken, in sorted byte order."""
        var out = List[String]()
        try:
            for key in self._table.keys():
                if not contains_word(self._taken, key):
                    out.append(key.copy())
        except:
            pass
        return sorted_words(out^)

    def fail(self, key: String, reason: String) -> StartupError:
        """A refusal of `key` of this table."""
        return StartupError.at(self.head + key, reason)

    def class_served(self, class_: ResourceClass) raises StartupError:
        """Refuses a class that books part of a host: this server serves
        whole hosts only."""
        if class_.admission().is_book():
            raise self.fail("class", String(MIXED_UNSERVED))

    def only(self, known: List[String]) raises StartupError:
        """Refuses the first field (in sorted order) that is not one of
        `known`."""
        # Refused, never warned, as Rust refuses it
        # (crates/js-lease-server/src/file/section.rs:39-42).
        for key in self.keys():
            if not contains_word(known, key):
                raise self.fail(
                    key, "unknown field; known: " + joined(known, ", ")
                )

    def raw(mut self, key: String) -> Optional[TomlValue]:
        """Takes the value of `key` as it is; none when the table has none or
        a reader took it."""
        if not self.has(key):
            return None
        try:
            var value = self._table.get(key).copy()
            self._taken.append(key.copy())
            return Optional[TomlValue](value^)
        except:
            return None

    def string(mut self, key: String) raises StartupError -> Optional[String]:
        """The string `key`; none when absent."""
        var value = self.raw(key)
        if not value:
            return None
        if value.value().kind() != TomlKind.STRING:
            raise self.fail(key, "must be a string")
        return Optional[String](_text_of(value.value()))

    def required_string(mut self, key: String) raises StartupError -> String:
        """The string `key`, which the table must give."""
        var text = self.string(key)
        if not text:
            raise self.fail(key, "required")
        return text.value().copy()

    def path(mut self, key: String) raises StartupError -> Optional[String]:
        """The path `key`, as written (no check); none when absent."""
        return self.string(key)

    def required_path(mut self, key: String) raises StartupError -> String:
        """The path `key`, which the table must give."""
        var text = self.path(key)
        if not text:
            raise self.fail(key, "required")
        return text.value().copy()

    def integer(mut self, key: String) raises StartupError -> Optional[UInt64]:
        """The non-negative integer `key`; none when absent."""
        var value = self.raw(key)
        if not value:
            return None
        if value.value().kind() != TomlKind.INTEGER:
            raise self.fail(key, "must be an integer")
        var number = _int_of(value.value())
        if number < 0:
            raise self.fail(key, "must not be negative")
        return Optional[UInt64](UInt64(number))

    def bounded_given(
        mut self, key: String, low: UInt64, high: UInt64
    ) raises StartupError -> Optional[UInt64]:
        """The integer `key` when the file gives it, which must be from `low`
        to `high`."""
        var number = self.integer(key)
        if not number:
            return None
        var n = number.value()
        if n < low or n > high:
            raise self.fail(key, String("must be from ", low, " to ", high))
        return Optional[UInt64](n)

    def bounded(
        mut self, key: String, low: UInt64, high: UInt64, default: UInt64
    ) raises StartupError -> UInt64:
        """The integer `key`, or `default` (not range-checked) when absent;
        a given value must be from `low` to `high`."""
        var given = self.bounded_given(key, low, high)
        if given:
            return given.value()
        return default

    def boolean(mut self, key: String) raises StartupError -> Optional[Bool]:
        """The boolean `key`; none when absent."""
        var value = self.raw(key)
        if not value:
            return None
        if value.value().kind() != TomlKind.BOOLEAN:
            raise self.fail(key, "must be true or false")
        return Optional[Bool](_bool_of(value.value()))

    def duration(mut self, key: String) raises StartupError -> Optional[UInt64]:
        """The duration `key`, a string such as `600s`, in milliseconds; none
        when absent."""
        var text = self.string(key)
        if not text:
            return None
        try:
            return Optional[UInt64](parse_duration(text.value()))
        except:
            raise self.fail(
                key, "must be a positive duration such as 600s, 10m or 1h"
            )

    def duration_or(
        mut self, key: String, default: UInt64
    ) raises StartupError -> UInt64:
        """The duration `key` in milliseconds, or `default` when absent."""
        var given = self.duration(key)
        if given:
            return given.value()
        return default

    def address(
        mut self, key: String
    ) raises StartupError -> Optional[SocketAddr]:
        """The socket address `key`; none when absent."""
        var text = self.string(key)
        if not text:
            return None
        try:
            return Optional[SocketAddr](SocketAddr.parse(text.value()))
        except:
            raise self.fail(key, "must be an address such as 127.0.0.1:7300")

    def table(mut self, key: String) raises StartupError -> Optional[TomlValue]:
        """The table `key`; none when absent."""
        var value = self.raw(key)
        if not value:
            return None
        if value.value().kind() != TomlKind.TABLE:
            raise self.fail(key, "must be a table")
        return value^

    def tables(mut self, key: String) raises StartupError -> List[TomlValue]:
        """The array of tables `key`, in the file's order; empty when
        absent."""
        var must = String("must be an array of tables, written [[", key, "]]")
        var value = self.raw(key)
        if not value:
            return List[TomlValue]()
        if value.value().kind() != TomlKind.ARRAY:
            raise self.fail(key, must)
        var items = _items_of(value.value())
        for item in items:
            if item.kind() != TomlKind.TABLE:
                raise self.fail(key, must)
        return items^

    def names(
        mut self, key: String
    ) raises StartupError -> Optional[List[String]]:
        """The list of names `key` when the table gives it: an array of
        strings, in the file's order, with at least one, none empty and none
        twice. A refusal names the repeated name: names are not secrets."""
        var value = self.raw(key)
        if not value:
            return None
        if value.value().kind() != TomlKind.ARRAY:
            raise self.fail(key, "must be an array of strings")
        var items = _items_of(value.value())
        var found = List[String]()
        for item in items:
            if item.kind() != TomlKind.STRING:
                raise self.fail(key, "must be an array of strings")
            var name = _text_of(item)
            if len(name.as_bytes()) == 0:
                raise self.fail(key, "holds an empty name")
            if contains_word(found, name):
                raise self.fail(key, "names " + quoted(name) + " twice")
            found.append(name^)
        if len(found) == 0:
            raise self.fail(key, "must name at least one")
        return Optional[List[String]](found^)

    def memory_percent(mut self) raises StartupError -> Optional[MemoryPercent]:
        """The pool's `memory_schedulable_percent` when the table gives it: a
        whole number from 1 to 100."""
        var percent = self.integer(String(MEMORY_PERCENT_KEY))
        if not percent:
            return None
        try:
            return Optional[MemoryPercent](MemoryPercent.new(percent.value()))
        except:
            raise self.fail(String(MEMORY_PERCENT_KEY), "must be from 1 to 100")

    def spend(mut self, key: String) raises StartupError -> Optional[UInt64]:
        """A spend in cents: a string holding a decimal with at most two
        places, above zero; none when absent."""
        var text = self.string(key)
        if not text:
            return None
        var amount = cents(text.value())
        if not amount:
            raise self.fail(
                key,
                'must be a decimal with at most two places, such as "12.00"',
            )
        if amount.value() == 0:
            raise self.fail(key, "must be above zero")
        return amount
