# =============================================================================
# counters.mojo: the per-rule counters of an anchor, read with `pfctl -a <anchor> -s rules -vv`.
#
# The port of `crates/js-mac-provision/src/counters.rs`. A refusal seen by a client proves little: a `block` that
# gives no reset looks, from the client, like a host that is not there, and a route error looks like a refusal. What
# shows that pf blocked a connection is the packet counter of the blocking rule rising while the connection is
# tried. `read` gets the counters, `block_packets` sums the ones that belong to one uid and one kind of block rule,
# and `rise` is the difference between two reads.
#
# The text parsed is pf's own: a line `@N <rule>` followed by a line `[ Evaluations: E Packets: P Bytes: B States:
# S ]`, as `pfctl -vv` prints it. pf expands a rule's `user { ... }` and `proto { ... }` lists into one rule per
# element, so a rendered line is several counted rules; the sums here take that into account.
#
# Differences from the Rust code: `read` takes the `pfctl` program beside the runner (see pfctl.mojo);
# `CountersError` is a struct with a `kind`; `Which` is a struct of two constants.
# =============================================================================

from ._text import debug_str, lines_of, parse_unsigned, slice_of, split_ws, trim
from .pfctl import Output, Pfctl
from .policy import AnchorName
from .render import LINK_LOCAL


struct CountersError(Copyable, Movable, Equatable, Writable):
    """What went wrong reading or parsing the counters. `kind` names the variant; the other fields hold what that
    variant carries."""

    # `pfctl` could not be started (`text`: why).
    comptime RUN: UInt8 = 0
    # `pfctl` ran and exited non-zero (`code`, `stderr`).
    comptime FAILED: UInt8 = 1
    # A rule line was not followed by a counter line (`text`: the rule).
    comptime NO_COUNTERS: UInt8 = 2
    # A counter line came before any rule line (`text`: the line).
    comptime ORPHAN: UInt8 = 3
    # A counter line lacks a field or the field is not a number (`field`, `text`: the line).
    comptime BAD_FIELD: UInt8 = 4

    var kind: UInt8
    var text: String
    var code: Optional[Int]
    var stderr: String
    var field: String

    def __init__(out self, kind: UInt8, var text: String, code: Optional[Int], var stderr: String, var field: String):
        """Internal: build a value from its raw parts. Use the constructors named for the variants."""
        self.kind = kind
        self.text = text^
        self.code = code
        self.stderr = stderr^
        self.field = field^

    @staticmethod
    def run(var why: String) -> Self:
        """`pfctl` could not be started, for the reason `why`."""
        return Self(Self.RUN, why^, Optional[Int](), String(), String())

    @staticmethod
    def failed(code: Optional[Int], var stderr: String) -> Self:
        """`pfctl` exited with `code` (empty when a signal ended it) and printed `stderr`."""
        return Self(Self.FAILED, String(), code, stderr^, String())

    @staticmethod
    def no_counters(var rule: String) -> Self:
        """No counter line followed `rule`."""
        return Self(Self.NO_COUNTERS, rule^, Optional[Int](), String(), String())

    @staticmethod
    def orphan(var line: String) -> Self:
        """The counter line `line` had no rule before it."""
        return Self(Self.ORPHAN, line^, Optional[Int](), String(), String())

    @staticmethod
    def bad_field(var field: String, var line: String) -> Self:
        """`line` has no number for `field`."""
        return Self(Self.BAD_FIELD, line^, Optional[Int](), String(), field^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text or self.stderr != other.stderr or self.field != other.field:
            return False
        if Bool(self.code) != Bool(other.code):
            return False
        return not Bool(self.code) or self.code.value() == other.code.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the variant."""
        if self.kind == Self.RUN:
            writer.write("could not run pfctl: ", self.text)
        elif self.kind == Self.FAILED:
            writer.write("pfctl -s rules -vv failed (exit ")
            if self.code:
                writer.write("Some(", self.code.value(), ")")
            else:
                writer.write("None")
            writer.write("): ", self.stderr)
        elif self.kind == Self.NO_COUNTERS:
            writer.write("no counter line after the rule `", self.text, "`")
        elif self.kind == Self.ORPHAN:
            writer.write("a counter line with no rule before it: `", self.text, "`")
        else:
            writer.write("no number for `", self.field, "` in `", self.text, "`")


def _trim_punct(word: String) -> String:
    """`word` without the `{`, `}` and `,` at both ends."""
    var bytes = word.as_bytes()
    var lo = 0
    var hi = len(bytes)
    while lo < hi and (bytes[lo] == 123 or bytes[lo] == 125 or bytes[lo] == 44):
        lo += 1
    while hi > lo and (bytes[hi - 1] == 123 or bytes[hi - 1] == 125 or bytes[hi - 1] == 44):
        hi -= 1
    return slice_of(word, lo, hi)


def _number(word: String) -> Optional[UInt32]:
    """`word` without its punctuation, as a uid."""
    var value = parse_unsigned(_trim_punct(word), 4294967295)
    if not value:
        return None
    return Optional[UInt32](UInt32(value.value()))


struct Which(Equatable, ImplicitlyCopyable, Movable):
    """Which block rule of the anchor is meant (both are TCP here): `LINK_LOCAL`, the rule for the link-local range,
    the metadata address's, or `CATCH_ALL`, the last rule: every other IPv4 destination."""

    var _kind: UInt8

    comptime LINK_LOCAL = Which(0)
    comptime CATCH_ALL = Which(1)

    def __init__(out self, kind: UInt8):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind


struct RuleCounters(Copyable, Movable, Equatable, Writable):
    """One counted rule: the rule as pf prints it without the `@N` index, how many packets were tested against it
    (`evaluations`), how many matched it (`packets`) and how many bytes (`bytes`)."""

    var rule: String
    var evaluations: UInt64
    var packets: UInt64
    var bytes: UInt64

    def __init__(out self, var rule: String, evaluations: UInt64, packets: UInt64, bytes: UInt64):
        self.rule = rule^
        self.evaluations = evaluations
        self.packets = packets
        self.bytes = bytes

    def _is_block(self) -> Bool:
        return self.rule.startswith("block")

    def _is_tcp(self) -> Bool:
        var words = split_ws(self.rule)
        for i in range(len(words)):
            if _trim_punct(words[i]) == "tcp":
                return True
        return False

    def _has_uid(self, uid: UInt32) -> Bool:
        """Whether the rule's `user` clause names `uid`, as `user = 4100` or `user { 4100 4101 }`."""
        var words = split_ws(self.rule)
        var i = 0
        while i < len(words) and words[i] != "user":
            i += 1
        i += 1
        while i < len(words):
            var word = words[i]
            var number = _number(word)
            var punct = word == "=" or word == "{" or word == "}" or word == ","
            if not punct and not number:
                break
            if number and number.value() == uid:
                return True
            i += 1
        return False

    def _is(self, which: Which) -> Bool:
        if which == Which.LINK_LOCAL:
            return self.rule.find(LINK_LOCAL).or_else(-1) >= 0
        return self.rule.find(LINK_LOCAL).or_else(-1) < 0 and self.rule.find("inet6").or_else(-1) < 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.rule == other.rule
            and self.evaluations == other.evaluations
            and self.packets == other.packets
            and self.bytes == other.bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the rule and its three counters."""
        writer.write(
            debug_str(self.rule), " (evaluations ", self.evaluations, ", packets ", self.packets, ", bytes ", self.bytes, ")"
        )


def _field(line: String, name: String) raises CountersError -> UInt64:
    """The number after the word `name` in the counter line `line`."""
    var words = split_ws(line)
    var i = 0
    while i < len(words) and words[i] != name:
        i += 1
    if i + 1 >= len(words):
        raise CountersError.bad_field(name, line)
    var value = parse_unsigned(words[i + 1], 18446744073709551615)
    if not value:
        raise CountersError.bad_field(name, line)
    return value.value()


def parse(text: String) raises CountersError -> List[RuleCounters]:
    """The counters in `text`, one entry per `@N` rule line, in order. Raises `CountersError` (`NO_COUNTERS`,
    `ORPHAN` or `BAD_FIELD`) when the text is not in the shape described in the module header."""
    var rules = List[RuleCounters]()
    var pending = Optional[String]()
    var rows = lines_of(text)
    for i in range(len(rows)):
        var row = trim(rows[i])
        if row.startswith("@"):
            if pending:
                raise CountersError.no_counters(pending.value())
            var rest = slice_of(row, 1, row.byte_length())
            var space = rest.find(" ").or_else(-1)
            var rule = String()
            if space >= 0:
                rule = trim(slice_of(rest, space + 1, rest.byte_length()))
            pending = Optional[String](rule^)
        elif row.startswith("[ Evaluations:"):
            if not pending:
                raise CountersError.orphan(row)
            var rule = pending.value()
            pending = None
            var evaluations = _field(row, "Evaluations:")
            var packets = _field(row, "Packets:")
            var bytes = _field(row, "Bytes:")
            rules.append(RuleCounters(rule^, evaluations, packets, bytes))
    if pending:
        raise CountersError.no_counters(pending.value())
    return rules^


def _run[P: Pfctl](mut pf: P, program: String, args: List[String]) raises CountersError -> Output:
    try:
        return pf.run(program, args)
    except e:
        raise CountersError.run(String(e))


def read[P: Pfctl](mut pf: P, program: String, anchor: AnchorName) raises CountersError -> List[RuleCounters]:
    """The counters of `anchor`'s rules, as pf prints them now, read with the `pfctl` at `program`. Raises
    `CountersError.RUN` or `FAILED` for `pfctl`, otherwise as `parse`."""
    var args = List[String]()
    args.append("-a")
    args.append(String(anchor))
    args.append("-s")
    args.append("rules")
    args.append("-vv")
    var output = _run(pf, program, args)
    if not output.success():
        raise CountersError.failed(output.code, trim(output.stderr))
    return parse(output.stdout)


def block_packets(rules: List[RuleCounters], uid: UInt32, which: Which) -> UInt64:
    """The packets that matched the TCP block rules of `which` for `uid`, summed over the rules pf expanded from one
    rendered line."""
    var total = UInt64(0)
    for i in range(len(rules)):
        ref rule = rules[i]
        if rule._is_block() and rule._is_tcp() and rule._has_uid(uid) and rule._is(which):
            total += rule.packets
    return total


def rise(before: List[RuleCounters], after: List[RuleCounters], uid: UInt32, which: Which) -> UInt64:
    """How many more packets matched those rules in `after` than in `before`, never below 0."""
    var was = block_packets(before, uid, which)
    var now = block_packets(after, uid, which)
    if now > was:
        return now - was
    return 0
