# =============================================================================
# http_json.mojo: the small readers every answer of the real client is read
# with, and the walk over the pages of a list.
#
# An answer is read as JSON the way the Rust crate reads it: a member that the
# documentation says is there and is not is `ApiError.Unreadable` with the
# crate's own words (`<name> is missing`), a member of the wrong kind is
# unreadable too, and nothing defaults to zero or to empty.
# =============================================================================

from json import JsonValue

from .error import ApiError

# The largest whole number a JSON number holds exactly (2^53).
comptime EXACT: Float64 = 9_007_199_254_740_992.0


def unreadable(what: String) -> ApiError:
    """The error of an answer that cannot be read, saying `what` in the
    crate's own words."""
    return ApiError.Unreadable(what)


def member(item: JsonValue, name: String) -> Optional[JsonValue]:
    """The member `name` of `item`, when `item` is an object that has it."""
    try:
        if item.is_object() and item.has(name):
            return Optional[JsonValue](item.get(name))
    except:
        pass
    return Optional[JsonValue]()


def text_of(value: JsonValue) -> Optional[String]:
    """The text `value` holds, when it is a string."""
    try:
        if value.is_string():
            return Optional[String](value.as_string())
    except:
        pass
    return Optional[String]()


def whole_of(value: JsonValue) -> Optional[UInt64]:
    """The whole number, not negative, that `value` is, when it is a JSON
    number written with no fraction or exponent."""
    try:
        if value.is_number() and value.is_integral_number():
            return Optional[UInt64](value.as_uint64())
    except:
        pass
    return Optional[UInt64]()


def elements(value: JsonValue) -> List[JsonValue]:
    """The elements of `value`, when it is a list; none when it is not."""
    var out = List[JsonValue]()
    try:
        if value.is_array():
            for i in range(value.array_len()):
                out.append(value.element_at(i))
    except:
        pass
    return out^


def field(item: JsonValue, name: String) raises ApiError -> JsonValue:
    """The member `name` of `item`. Raises `Unreadable` (`<name> is missing`)
    when it has none."""
    var found = member(item, name)
    if not found:
        raise unreadable(String(name, " is missing"))
    return found.take()


def text(item: JsonValue, name: String) raises ApiError -> String:
    """The text member `name` of `item`. Raises `Unreadable` when it is missing
    or is not text."""
    var found = text_of(field(item, name))
    if not found:
        raise unreadable(String(name, " is not text"))
    return found.take()


def count(item: JsonValue, name: String) raises ApiError -> UInt32:
    """The whole-number member `name` of `item`, as a count that fits 32 bits.
    Raises `Unreadable` when it is missing or is not one."""
    var found = whole_of(field(item, name))
    if not found or found.value() > UInt64(UInt32.MAX):
        raise unreadable(String(name, " is not a count"))
    return UInt32(found.value())


def next_token(answer: JsonValue) -> Optional[String]:
    """The token of the next page of an answer, when it names one (an empty
    token means none)."""
    var found = member(answer, "nextPageToken")
    if found:
        var token = text_of(found.value())
        if token and token.value().byte_length() > 0:
            return token^
    return Optional[String]()


def non_empty_list(answer: JsonValue, name: String) -> Bool:
    """Whether the member `name` of `answer` is a list with an element."""
    var found = member(answer, name)
    return Bool(found) and found.value().is_array() and found.value().array_len() > 0


struct PageWalk(Movable):
    """The token of the page a walk over a list asks for next: none for the
    first page. `advance` takes the token an answer names and says whether the
    walk is done; a token the cloud repeats is `Incomplete`, so a walk never
    ends short in silence and never loops."""

    var token: Optional[String]

    def __init__(out self):
        self.token = Optional[String]()

    def advance(mut self, next: Optional[String]) raises ApiError -> Bool:
        """Whether the walk is done after an answer that named `next` as the
        token of the following page."""
        if not next:
            return True
        if self.token and self.token.value() == next.value():
            raise ApiError.Incomplete()
        self.token = next.copy()
        return False
