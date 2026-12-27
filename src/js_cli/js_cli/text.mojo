# =============================================================================
# text.mojo: an answer of the job service as text lines or proto3 JSON.
#
# The Mojo form of crates/js-cli/src/jobs/text.rs and of `Render::answer`
# (crates/js-cli/src/render.rs). Text: one `path: value` line per field that
# is set, in the order the definition names the fields; a nested message's
# fields under its name with a dot (`job.spec.image`); a list's elements by
# index (`jobs[0].id`); a map's entries by key in key order
# (`job.spec.labels.team`); an enum value by its short name (`queued`), or by
# its number when the enum does not have it; a `bytes` field as its label on a
# line of its own and then its text. A log tail (a `bytes` field whose name
# ends in `_tail`, not repeated) keeps its label when it is empty.
#
# The messages of js_proto carry no description of themselves, so the text is
# read off the message's own `encode`: a `TextEncoder` is a `WireEncoder` that
# turns each field written into a line. It runs twice: with
# `OMITS_IMPLICIT_DEFAULTS` true, which writes exactly the fields that are set
# (the lines); and false, which writes every field of every message present
# (the order, and the empty `*_tail` labels). Fields come out of `encode` in the
# order of their numbers, except the members of a `oneof`, which come last; the
# definition names a field's place by where it is written, so each message's
# fields are put back in the order of their numbers, which is the definition's
# order for every message of the job service.
# =============================================================================

from json import JsonValue, parse_json_value
from proto_codec import ProtoEnum, Serializable, WireEncoder, encode_json


# The bytes of U+FFFD, the replacement character.
comptime _FFFD_1: UInt8 = 0xEF
comptime _FFFD_2: UInt8 = 0xBF
comptime _FFFD_3: UInt8 = 0xBD


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One field written: where (by its raw path), what it prints as, and
    whether it is a log tail, which prints even when it is empty."""

    var slot: String
    var text: String
    var tail: Bool


@fieldwise_init
struct _Group(Copyable, Movable):
    """What one field of a message wrote (a list's elements, a map's entries
    or a message's fields are one group), by the field's number."""

    var field_no: Int
    var entries: List[_Entry]


@fieldwise_init
struct _Item(Copyable, Movable):
    """One entry of a map: the key it sorts by, and what it wrote."""

    var sort_key: String
    var entries: List[_Entry]


struct _Frame(Copyable, Movable):
    """The message being written: the path its fields go under, what its
    fields wrote so far, and the list or the map being written in it."""

    var prefix_raw: String
    var prefix_text: String
    var groups: List[_Group]
    var list_no: Int
    var list_raw: String
    var list_text: String
    var list_count: Int
    var list_entries: List[_Entry]
    var map_no: Int
    var map_raw: String
    var map_text: String
    var map_items: List[_Item]
    var in_entry: Bool
    var key_raw: String
    var key_text: String
    var key_sort: String
    var item_entries: List[_Entry]

    def __init__(out self, var prefix_raw: String, var prefix_text: String):
        self.prefix_raw = prefix_raw^
        self.prefix_text = prefix_text^
        self.groups = List[_Group]()
        self.list_no = 0
        self.list_raw = String()
        self.list_text = String()
        self.list_count = 0
        self.list_entries = List[_Entry]()
        self.map_no = 0
        self.map_raw = String()
        self.map_text = String()
        self.map_items = List[_Item]()
        self.in_entry = False
        self.key_raw = String()
        self.key_text = String()
        self.key_sort = String()
        self.item_entries = List[_Entry]()


# -- text of bytes and strings ------------------------------------------------


def _bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    var view = text.as_bytes()
    for i in range(len(view)):
        out.append(view[i])
    return out^


def _string_of(data: List[UInt8]) -> String:
    """The string of `data`, which must be well-formed UTF-8."""
    return String(unsafe_from_utf8=Span(data))


def lossy_utf8(data: List[UInt8]) -> List[UInt8]:
    """`data` as well-formed UTF-8: each maximal ill-formed subsequence
    becomes one U+FFFD, as Rust's `String::from_utf8_lossy` writes it."""
    var out = List[UInt8]()
    var n = len(data)
    var i = 0
    while i < n:
        var b = Int(data[i])
        if b < 0x80:
            out.append(data[i])
            i += 1
            continue
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if b >= 0xC2 and b <= 0xDF:
            need = 1
        elif b == 0xE0:
            need = 2
            lo = 0xA0
        elif b == 0xED:
            need = 2
            hi = 0x9F
        elif b >= 0xE1 and b <= 0xEF:
            need = 2
        elif b == 0xF0:
            need = 3
            lo = 0x90
        elif b == 0xF4:
            need = 3
            hi = 0x8F
        elif b >= 0xF1 and b <= 0xF3:
            need = 3
        if need == 0:
            out.append(_FFFD_1)
            out.append(_FFFD_2)
            out.append(_FFFD_3)
            i += 1
            continue
        var j = i + 1
        var ok = True
        for k in range(need):
            if j >= n:
                ok = False
                break
            var c = Int(data[j])
            var low = lo if k == 0 else 0x80
            var high = hi if k == 0 else 0xBF
            if c < low or c > high:
                ok = False
                break
            j += 1
        if ok:
            for at in range(i, j):
                out.append(data[at])
        else:
            out.append(_FFFD_1)
            out.append(_FFFD_2)
            out.append(_FFFD_3)
        i = j
    return out^


def _without_controls(data: List[UInt8], keep_breaks: Bool) -> List[UInt8]:
    """`data` (well-formed UTF-8) without its control characters (U+0000 to
    U+001F and U+007F to U+009F), except the line feed and the tab when
    `keep_breaks`."""
    var out = List[UInt8]()
    var n = len(data)
    var i = 0
    while i < n:
        var b = Int(data[i])
        if b < 0x80:
            var control = b < 0x20 or b == 0x7F
            var kept = keep_breaks and (b == 0x0A or b == 0x09)
            if not control or kept:
                out.append(data[i])
            i += 1
        elif b == 0xC2 and i + 1 < n and Int(data[i + 1]) < 0xA0:
            i += 2
        else:
            out.append(data[i])
            i += 1
    return out^


def lossy_text(data: List[UInt8]) -> String:
    """The text of a `bytes` field: `data` with the replacement character for
    what is not UTF-8, without control characters but the line feed and the
    tab, and without one line feed at its end."""
    var kept = _without_controls(lossy_utf8(data), True)
    if len(kept) > 0 and kept[len(kept) - 1] == 0x0A:
        _ = kept.pop()
    return _string_of(kept)


def clean_text(text: String) -> String:
    """`text` without its control characters."""
    return _string_of(_without_controls(_bytes_of(text), False))


def _snake(json_name: String) -> String:
    """The proto name of a field from its JSON name (`stdoutTail` is
    `stdout_tail`)."""
    var out = List[UInt8]()
    var view = json_name.as_bytes()
    for i in range(len(view)):
        var b = view[i]
        if b >= 65 and b <= 90:
            out.append(95)
            out.append(b + 32)
        else:
            out.append(b)
    return _string_of(out)


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b`, byte by byte."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x) if len(x) < len(y) else len(y)
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _padded(digits: String) -> String:
    """`digits` in 20 places, so that numbers sort as text."""
    var out = String()
    for _ in range(20 - digits.byte_length()):
        out += "0"
    return out + digits


def _signed_sort(v: Int64) -> String:
    """The sort key of a signed key: its distance from the least value."""
    if v < 0:
        return _padded(String(UInt64(v + 9223372036854775807) + 1))
    return _padded(String(UInt64(v) + 9223372036854775808))


def short_name(names_csv: String, name: String) -> String:
    """The short name of the enum value `name`, of the enum whose value names
    are `names_csv` (comma-separated, in the enum's order): the name without
    the prefix all the names share (cut after the last `_` of that prefix), in
    lower case with dashes, so `JOB_STATE_FAILED_TO_START` is `failed-to-start`.
    A `name` the enum does not have, which is how an unknown number reads, is
    returned as it is."""
    var names = names_csv.split(",")
    var found = False
    var first = _bytes_of(String(names[0]))
    var shared = len(first)
    for i in range(len(names)):
        var one = String(names[i])
        if one == name:
            found = True
        var b = one.as_bytes()
        var same = 0
        while same < shared and same < len(b) and first[same] == b[same]:
            same += 1
        shared = same
    if not found:
        return name
    var cut = 0
    for at in range(shared):
        if first[at] == 95:
            cut = at + 1
    var out = List[UInt8]()
    var view = name.as_bytes()
    for at in range(cut, len(view)):
        var b = view[at]
        if b == 95:
            out.append(45)
        elif b >= 65 and b <= 90:
            out.append(b + 32)
        else:
            out.append(b)
    return _string_of(out)


def _float_text(text: String, v: Float64) -> String:
    """A float as the protobuf text format writes it: `inf`, `-inf` and `NaN`
    by name."""
    if v != v:
        return String("NaN")
    if v == v + v and v != 0.0:
        return String("inf") if v > 0.0 else String("-inf")
    return text


# -- the encoder ---------------------------------------------------------------


struct TextEncoder[full: Bool](WireEncoder):
    """A `WireEncoder` that turns the fields a message writes into text lines.

    With `full` false it writes the fields that are set (the lines of an
    answer); with `full` true it writes every field of every message that is
    present, which is how a run learns the order of the fields and the
    log tails that are empty."""

    comptime OMITS_IMPLICIT_DEFAULTS = not Self.full

    var frames: List[_Frame]
    # The paths of the map fields written (a map's JSON object is put in key order).
    var maps: List[String]
    # The paths of the enum values written whose number the enum does not name
    # (proto3 JSON writes such a value as a number).
    var unknown: List[String]

    def __init__(out self):
        self.frames = List[_Frame]()
        self.frames.append(_Frame(String(), String()))
        self.maps = List[String]()
        self.unknown = List[String]()

    def finish(mut self) -> List[_Entry]:
        """What the message wrote, in the order of the fields."""
        var top = self.frames.pop()
        return _flatten(top.groups)

    def text(mut self) -> String:
        """The text of what the message wrote, in the order of the fields."""
        var entries = self.finish()
        var out = String()
        for i in range(len(entries)):
            out += entries[i].text
        return out^

    # -- placing what a field wrote -------------------------------------------

    def _top(self) -> Int:
        return len(self.frames) - 1

    def _is_key(self, field_no: Int) -> Bool:
        """Whether the field written is the key of the map entry being
        written."""
        return self.frames[self._top()].in_entry and field_no == 1

    def _set_key(mut self, var raw: String, var text: String, var sort_key: String):
        var top = self._top()
        self.frames[top].key_raw = raw^
        self.frames[top].key_text = text^
        self.frames[top].key_sort = sort_key^

    def _raw_of(self, json_name: StringSlice) -> String:
        """The path of a field of the message being written (or, in a map
        entry, of the entry's value), without control characters taken out."""
        ref frame = self.frames[self._top()]
        if frame.in_entry:
            return frame.map_raw + "." + frame.key_raw
        return frame.prefix_raw + _snake(String(json_name))

    def _text_of(self, json_name: StringSlice) -> String:
        """The path of a field as it prints."""
        ref frame = self.frames[self._top()]
        if frame.in_entry:
            return frame.map_text + "." + frame.key_text
        return frame.prefix_text + _snake(String(json_name))

    def _add(mut self, field_no: Int, var entries: List[_Entry]):
        """Put what a field wrote in the message, or in the map entry."""
        var top = self._top()
        if self.frames[top].in_entry:
            for i in range(len(entries)):
                self.frames[top].item_entries.append(entries[i].copy())
        else:
            self.frames[top].groups.append(_Group(field_no, entries^))

    def _scalar(mut self, field_no: Int, json_name: StringSlice, value: String):
        """A scalar field: its line."""
        var path = self._text_of(json_name)
        var entries = List[_Entry]()
        entries.append(_Entry(self._raw_of(json_name), path + ": " + value + "\n", False))
        self._add(field_no, entries^)

    def _item(mut self, value: String) -> String:
        """A scalar element of the list being written; its raw path."""
        var top = self._top()
        var at = String(self.frames[top].list_count)
        self.frames[top].list_count += 1
        var path = self.frames[top].list_text + "[" + at + "]"
        var raw = self.frames[top].list_raw + "[" + at + "]"
        self.frames[top].list_entries.append(_Entry(raw.copy(), path + ": " + value + "\n", False))
        return raw^

    # -- scalars --------------------------------------------------------------

    def write_string_field(mut self, field_no: Int, json_name: StringSlice, v: String) raises:
        if self._is_key(field_no):
            self._set_key(v.copy(), clean_text(v), v.copy())
            return
        self._scalar(field_no, json_name, clean_text(v))

    def write_bytes_field(mut self, field_no: Int, json_name: StringSlice, v: List[UInt8]) raises:
        var path = self._text_of(json_name)
        var tail = String(json_name).endswith("Tail") and not self.frames[self._top()].in_entry
        var entries = List[_Entry]()
        entries.append(_Entry(self._raw_of(json_name), path + ":\n" + lossy_text(v) + "\n", tail))
        self._add(field_no, entries^)

    def write_i64_field(mut self, field_no: Int, json_name: StringSlice, v: Int64) raises:
        if self._is_key(field_no):
            self._set_key(String(v), String(v), _signed_sort(v))
            return
        self._scalar(field_no, json_name, String(v))

    def write_i32_field(mut self, field_no: Int, json_name: StringSlice, v: Int32) raises:
        self.write_i64_field(field_no, json_name, Int64(v))

    def write_u64_field(mut self, field_no: Int, json_name: StringSlice, v: UInt64) raises:
        if self._is_key(field_no):
            self._set_key(String(v), String(v), _padded(String(v)))
            return
        self._scalar(field_no, json_name, String(v))

    def write_u32_field(mut self, field_no: Int, json_name: StringSlice, v: UInt32) raises:
        self.write_u64_field(field_no, json_name, UInt64(v))

    def write_f64_field(mut self, field_no: Int, json_name: StringSlice, v: Float64) raises:
        self._scalar(field_no, json_name, _float_text(String(v), v))

    def write_f32_field(mut self, field_no: Int, json_name: StringSlice, v: Float32) raises:
        self._scalar(field_no, json_name, _float_text(String(v), Float64(v)))

    def write_sint64_field(mut self, field_no: Int, json_name: StringSlice, v: Int64) raises:
        self.write_i64_field(field_no, json_name, v)

    def write_sint32_field(mut self, field_no: Int, json_name: StringSlice, v: Int32) raises:
        self.write_i64_field(field_no, json_name, Int64(v))

    def write_fixed64_field(mut self, field_no: Int, json_name: StringSlice, v: UInt64) raises:
        self.write_u64_field(field_no, json_name, v)

    def write_fixed32_field(mut self, field_no: Int, json_name: StringSlice, v: UInt32) raises:
        self.write_u64_field(field_no, json_name, UInt64(v))

    def write_sfixed64_field(mut self, field_no: Int, json_name: StringSlice, v: Int64) raises:
        self.write_i64_field(field_no, json_name, v)

    def write_sfixed32_field(mut self, field_no: Int, json_name: StringSlice, v: Int32) raises:
        self.write_i64_field(field_no, json_name, Int64(v))

    def write_bool_field(mut self, field_no: Int, json_name: StringSlice, v: Bool) raises:
        var text = String("true") if v else String("false")
        if self._is_key(field_no):
            self._set_key(text.copy(), text.copy(), String("1") if v else String("0"))
            return
        self._scalar(field_no, json_name, text)

    def write_enum_field[En: ProtoEnum](mut self, field_no: Int, json_name: StringSlice, v: En) raises:
        if not En.is_known_json_name(v.json_name()):
            self.unknown.append(self._raw_of(json_name))
        self._scalar(field_no, json_name, short_name(En.known_json_names(), v.json_name()))

    def write_message_field[M: Serializable](mut self, field_no: Int, json_name: StringSlice, v: M) raises:
        var raw = self._raw_of(json_name) + "."
        var text = self._text_of(json_name) + "."
        self.frames.append(_Frame(raw^, text^))
        v.encode[Self](self)
        var done = self.frames.pop()
        self._add(field_no, _flatten(done.groups))

    # -- repeated fields ------------------------------------------------------

    def begin_list_field(mut self, field_no: Int, json_name: StringSlice) raises:
        var raw = self._raw_of(json_name)
        var text = self._text_of(json_name)
        var top = self._top()
        self.frames[top].list_no = field_no
        self.frames[top].list_raw = raw^
        self.frames[top].list_text = text^
        self.frames[top].list_count = 0
        self.frames[top].list_entries = List[_Entry]()

    def end_list_field(mut self) raises:
        var top = self._top()
        if len(self.frames[top].list_entries) > 0:
            var entries = self.frames[top].list_entries.copy()
            self.frames[top].list_entries = List[_Entry]()
            self.frames[top].groups.append(_Group(self.frames[top].list_no, entries^))

    def write_string_element(mut self, field_no: Int, v: String) raises:
        _ = self._item(clean_text(v))

    def write_bytes_element(mut self, field_no: Int, v: List[UInt8]) raises:
        var top = self._top()
        var at = String(self.frames[top].list_count)
        self.frames[top].list_count += 1
        var path = self.frames[top].list_text + "[" + at + "]"
        var raw = self.frames[top].list_raw + "[" + at + "]"
        self.frames[top].list_entries.append(_Entry(raw^, path + ":\n" + lossy_text(v) + "\n", False))

    def write_i64_element(mut self, field_no: Int, v: Int64) raises:
        _ = self._item(String(v))

    def write_i32_element(mut self, field_no: Int, v: Int32) raises:
        _ = self._item(String(v))

    def write_u64_element(mut self, field_no: Int, v: UInt64) raises:
        _ = self._item(String(v))

    def write_u32_element(mut self, field_no: Int, v: UInt32) raises:
        _ = self._item(String(v))

    def write_f64_element(mut self, field_no: Int, v: Float64) raises:
        _ = self._item(_float_text(String(v), v))

    def write_f32_element(mut self, field_no: Int, v: Float32) raises:
        _ = self._item(_float_text(String(v), Float64(v)))

    def write_sint64_element(mut self, field_no: Int, v: Int64) raises:
        _ = self._item(String(v))

    def write_sint32_element(mut self, field_no: Int, v: Int32) raises:
        _ = self._item(String(v))

    def write_fixed64_element(mut self, field_no: Int, v: UInt64) raises:
        _ = self._item(String(v))

    def write_fixed32_element(mut self, field_no: Int, v: UInt32) raises:
        _ = self._item(String(v))

    def write_sfixed64_element(mut self, field_no: Int, v: Int64) raises:
        _ = self._item(String(v))

    def write_sfixed32_element(mut self, field_no: Int, v: Int32) raises:
        _ = self._item(String(v))

    def write_bool_element(mut self, field_no: Int, v: Bool) raises:
        _ = self._item(String("true") if v else String("false"))

    def write_enum_element[En: ProtoEnum](mut self, field_no: Int, v: En) raises:
        var raw = self._item(short_name(En.known_json_names(), v.json_name()))
        if not En.is_known_json_name(v.json_name()):
            self.unknown.append(raw^)

    def write_message_element[M: Serializable](mut self, field_no: Int, v: M) raises:
        var top = self._top()
        var at = String(self.frames[top].list_count)
        self.frames[top].list_count += 1
        var raw = self.frames[top].list_raw + "[" + at + "]."
        var text = self.frames[top].list_text + "[" + at + "]."
        self.frames.append(_Frame(raw^, text^))
        v.encode[Self](self)
        var done = self.frames.pop()
        var entries = _flatten(done.groups)
        for i in range(len(entries)):
            self.frames[top].list_entries.append(entries[i].copy())

    # -- maps -----------------------------------------------------------------

    def begin_map_field(mut self, field_no: Int, json_name: StringSlice) raises:
        var raw = self._raw_of(json_name)
        var text = self._text_of(json_name)
        self.maps.append(raw.copy())
        var top = self._top()
        self.frames[top].map_no = field_no
        self.frames[top].map_raw = raw^
        self.frames[top].map_text = text^
        self.frames[top].map_items = List[_Item]()

    def begin_map_entry(mut self) raises:
        var top = self._top()
        self.frames[top].in_entry = True
        self.frames[top].key_raw = String()
        self.frames[top].key_text = String()
        self.frames[top].key_sort = String()
        self.frames[top].item_entries = List[_Entry]()

    def end_map_entry(mut self) raises:
        var top = self._top()
        var sort_key = self.frames[top].key_sort.copy()
        var entries = self.frames[top].item_entries.copy()
        self.frames[top].item_entries = List[_Entry]()
        self.frames[top].in_entry = False
        self.frames[top].map_items.append(_Item(sort_key^, entries^))

    def end_map_field(mut self) raises:
        var top = self._top()
        var items = self.frames[top].map_items.copy()
        self.frames[top].map_items = List[_Item]()
        var order = List[Int]()
        for i in range(len(items)):
            var at = len(order)
            order.append(i)
            while at > 0 and _less(items[i].sort_key, items[order[at - 1]].sort_key):
                order[at] = order[at - 1]
                order[at - 1] = i
                at -= 1
        var entries = List[_Entry]()
        for k in range(len(order)):
            ref item = items[order[k]]
            for e in range(len(item.entries)):
                entries.append(item.entries[e].copy())
        if len(entries) > 0:
            self.frames[top].groups.append(_Group(self.frames[top].map_no, entries^))


def _flatten(groups: List[_Group]) -> List[_Entry]:
    """The entries of `groups` with the groups in the order of their field
    numbers (groups of one number in the order written)."""
    var order = List[Int]()
    for i in range(len(groups)):
        var at = len(order)
        order.append(i)
        while at > 0 and groups[i].field_no < groups[order[at - 1]].field_no:
            order[at] = order[at - 1]
            order[at - 1] = i
            at -= 1
    var out = List[_Entry]()
    for k in range(len(order)):
        ref group = groups[order[k]]
        for e in range(len(group.entries)):
            out.append(group.entries[e].copy())
    return out^


# -- answers -------------------------------------------------------------------


def answer_text[M: Serializable](message: M) raises -> String:
    """The text lines of `message`: one `path: value` line per field set, an
    empty message printing nothing (jobs/text.rs `lines`)."""
    var present_pass = TextEncoder[False]()
    message.encode[TextEncoder[False]](present_pass)
    var present = Dict[String, String]()
    var written = present_pass.finish()
    for i in range(len(written)):
        present[written[i].slot.copy()] = written[i].text.copy()
    var order_pass = TextEncoder[True]()
    message.encode[TextEncoder[True]](order_pass)
    var out = String()
    var every = order_pass.finish()
    for i in range(len(every)):
        if every[i].slot in present:
            out += present[every[i].slot]
        elif every[i].tail:
            out += every[i].text
    return out^


def _snake_path(path: String, key: String, in_map: Bool) -> String:
    """The path of member `key` of the object at `path`."""
    var name = key.copy() if in_map else _snake(key)
    if path.byte_length() == 0:
        return name
    return path + "." + name


def _in_order(
    value: JsonValue, path: String, maps: Dict[String, Bool], unknown: Dict[String, Bool]
) raises -> JsonValue:
    """`value`, the JSON at `path`, with the members of the objects that are
    maps in key order and the enum values the enum does not name as numbers."""
    if value.is_array():
        var out = JsonValue.empty_array()
        for i in range(value.array_len()):
            out.push(_in_order(value.element_at(i), path + "[" + String(i) + "]", maps, unknown))
        return out^
    if value.is_string() and path in unknown:
        return JsonValue.from_number(value.as_string())
    if not value.is_object():
        return value.copy()
    var is_map = path in maps
    var order = List[Int]()
    for i in range(value.num_members()):
        var at = len(order)
        order.append(i)
        while is_map and at > 0 and _less(value.key_at(i), value.key_at(order[at - 1])):
            order[at] = order[at - 1]
            order[at - 1] = i
            at -= 1
    var out = JsonValue.empty_object()
    for k in range(len(order)):
        var key = value.key_at(order[k])
        out.set_member(key.copy(), _in_order(value.value_at(order[k]), _snake_path(path, key, is_map), maps, unknown))
    return out^


def answer_json[M: Serializable](message: M) raises -> String:
    """`message` in proto3 JSON on one line, a line feed at its end: field
    names in camel case, 64-bit integers as strings, bytes in base64, enums by
    their full names, the entries of a map in key order."""
    var walk = TextEncoder[False]()
    message.encode[TextEncoder[False]](walk)
    var maps = Dict[String, Bool]()
    for i in range(len(walk.maps)):
        maps[walk.maps[i].copy()] = True
    var unknown = Dict[String, Bool]()
    for i in range(len(walk.unknown)):
        unknown[walk.unknown[i].copy()] = True
    var parsed = parse_json_value(encode_json(message))
    return _in_order(parsed, String(), maps, unknown).serialize() + "\n"
