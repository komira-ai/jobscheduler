# =============================================================================
# _serde_json.mojo: what `serde_json` says of JSON text it refuses, so that
# `js` words a refused request or file as the Rust program does. `serde_json_
# error(text)` reads `text` as `serde_json::from_str` does and answers the
# reason with its position (`EOF while parsing an object at line 1 column 1`),
# or an empty text for a document it accepts. Columns count bytes since the
# last line end, as serde_json counts them. Internal to the package (its name
# starts with an underscore).
# =============================================================================

comptime _EOF: Int = -1
comptime _RECURSION_LIMIT: Int = 128


struct _Scan(Movable):
    """The reading of one document: the bytes, the byte read next, the
    nesting still allowed and the first error found."""

    var b: List[UInt8]
    var i: Int
    var remaining: Int
    var err: String

    def __init__(out self, text: String):
        self.b = List[UInt8]()
        self.b.extend(Span(text.as_bytes()))
        self.i = 0
        self.remaining = _RECURSION_LIMIT
        self.err = String()

    def _at(self, index: Int) -> String:
        """` at line L column C` for the byte offset `index`."""
        var line = 1
        var start = 0
        for k in range(index):
            if self.b[k] == 0x0A:
                line += 1
                start = k + 1
        return " at line " + String(line) + " column " + String(index - start)

    def fail_here(mut self, reason: String) -> Bool:
        """Records `reason` at the bytes read so far; answers False."""
        self.err = reason + self._at(self.i)
        return False

    def fail_peek(mut self, reason: String) -> Bool:
        """Records `reason` at the byte read next (the position after it);
        answers False."""
        var at = self.i + 1
        if at > len(self.b):
            at = len(self.b)
        self.err = reason + self._at(at)
        return False

    def peek(self) -> Int:
        """The byte read next, or `_EOF`."""
        if self.i >= len(self.b):
            return _EOF
        return Int(self.b[self.i])

    def whitespace(mut self) -> Int:
        """Skips JSON white space and answers the byte read next, or `_EOF`."""
        while self.i < len(self.b):
            var c = self.b[self.i]
            if c == 0x20 or c == 0x09 or c == 0x0A or c == 0x0D:
                self.i += 1
            else:
                break
        return self.peek()

    def ident(mut self, rest: String) -> Bool:
        """Reads the rest of `null`, `true` or `false`."""
        var want = rest.as_bytes()
        for k in range(len(want)):
            if self.i >= len(self.b):
                return self.fail_here("EOF while parsing a value")
            var got = self.b[self.i]
            self.i += 1
            if got != want[k]:
                return self.fail_here("expected ident")
        return True

    def digits(mut self) -> Bool:
        """Skips ASCII digits; True if there was at least one."""
        var any = False
        while self.i < len(self.b) and self.b[self.i] >= 0x30 and self.b[self.i] <= 0x39:
            self.i += 1
            any = True
        return any

    def number(mut self) -> Bool:
        """Reads a number whose sign, if any, is read: an integer part, then
        a fraction and an exponent."""
        if self.i >= len(self.b):
            return self.fail_here("EOF while parsing a value")
        var first = self.b[self.i]
        self.i += 1
        if first == 0x30:
            if self.peek() >= 0x30 and self.peek() <= 0x39:
                return self.fail_peek("invalid number")
        elif first >= 0x31 and first <= 0x39:
            _ = self.digits()
        else:
            return self.fail_here("invalid number")
        if self.peek() == 0x2E:
            self.i += 1
            if not self.digits():
                if self.peek() == _EOF:
                    return self.fail_peek("EOF while parsing a value")
                return self.fail_peek("invalid number")
        var e = self.peek()
        if e == 0x65 or e == 0x45:
            self.i += 1
            var sign = self.peek()
            if sign == 0x2B or sign == 0x2D:
                self.i += 1
            if self.i >= len(self.b):
                return self.fail_here("EOF while parsing a value")
            var d = self.b[self.i]
            self.i += 1
            if d < 0x30 or d > 0x39:
                return self.fail_here("invalid number")
            _ = self.digits()
        return True

    def hex4(mut self) -> Int:
        """Reads the four hex digits of a `\\u` escape: the code unit, or -1
        with the error recorded."""
        if self.i + 4 > len(self.b):
            self.i = len(self.b)
            _ = self.fail_here("EOF while parsing a string")
            return -1
        var n = 0
        var bad = False
        for _ in range(4):
            var c = Int(self.b[self.i])
            self.i += 1
            var d = -1
            if c >= 0x30 and c <= 0x39:
                d = c - 0x30
            elif c >= 0x61 and c <= 0x66:
                d = c - 0x61 + 10
            elif c >= 0x41 and c <= 0x46:
                d = c - 0x41 + 10
            if d < 0:
                bad = True
            n = n * 16 + d
        if bad:
            _ = self.fail_here("invalid escape")
            return -1
        return n

    def escape(mut self) -> Bool:
        """Reads what follows a backslash in a string."""
        if self.i >= len(self.b):
            return self.fail_here("EOF while parsing a string")
        var c = self.b[self.i]
        self.i += 1
        if (
            c == 0x22 or c == 0x5C or c == 0x2F or c == 0x62
            or c == 0x66 or c == 0x6E or c == 0x72 or c == 0x74
        ):
            return True
        if c != 0x75:
            return self.fail_here("invalid escape")
        var n1 = self.hex4()
        if n1 < 0:
            return False
        if n1 >= 0xDC00 and n1 <= 0xDFFF:
            return self.fail_here("lone leading surrogate in hex escape")
        if n1 >= 0xD800 and n1 <= 0xDBFF:
            if self.i >= len(self.b):
                return self.fail_here("EOF while parsing a string")
            if self.b[self.i] != 0x5C:
                self.i += 1
                return self.fail_here("unexpected end of hex escape")
            self.i += 1
            if self.i >= len(self.b):
                return self.fail_here("EOF while parsing a string")
            if self.b[self.i] != 0x75:
                self.i += 1
                return self.fail_here("unexpected end of hex escape")
            self.i += 1
            var n2 = self.hex4()
            if n2 < 0:
                return False
            if n2 < 0xDC00 or n2 > 0xDFFF:
                return self.fail_here("lone leading surrogate in hex escape")
        return True

    def string(mut self) -> Bool:
        """Reads a string whose opening quote is read."""
        while self.i < len(self.b):
            var c = self.b[self.i]
            self.i += 1
            if c == 0x22:
                return True
            if c == 0x5C:
                if not self.escape():
                    return False
            elif c < 0x20:
                return self.fail_here(
                    "control character (\\u0000-\\u001F) found while parsing a string"
                )
        return self.fail_here("EOF while parsing a string")

    def enter(mut self) -> Bool:
        """Takes one level of nesting; refuses the last one."""
        self.remaining -= 1
        if self.remaining == 0:
            return self.fail_peek("recursion limit exceeded")
        return True

    def array(mut self) -> Bool:
        """Reads the elements of an array whose `[` is the byte read next."""
        if not self.enter():
            return False
        self.i += 1
        var first = True
        while True:
            var p = self.whitespace()
            if p == 0x5D:
                break
            if p == 0x2C and not first:
                self.i += 1
                p = self.whitespace()
            elif p != _EOF:
                if first:
                    first = False
                else:
                    return self.fail_peek("expected `,` or `]`")
            if p == 0x5D:
                return self.fail_peek("trailing comma")
            if p == _EOF:
                return self.fail_peek("EOF while parsing a list")
            if not self.value():
                return False
        self.i += 1
        self.remaining += 1
        return True

    def object(mut self) -> Bool:
        """Reads the members of an object whose `{` is the byte read next."""
        if not self.enter():
            return False
        self.i += 1
        var first = True
        while True:
            var p = self.whitespace()
            if p == 0x7D:
                break
            if p == 0x2C and not first:
                self.i += 1
                p = self.whitespace()
            elif p != _EOF:
                if first:
                    first = False
                else:
                    return self.fail_peek("expected `,` or `}`")
            if p == 0x7D:
                return self.fail_peek("trailing comma")
            if p == _EOF:
                return self.fail_peek("EOF while parsing an object")
            if p != 0x22:
                return self.fail_peek("key must be a string")
            self.i += 1
            if not self.string():
                return False
            var colon = self.whitespace()
            if colon == _EOF:
                return self.fail_peek("EOF while parsing an object")
            if colon != 0x3A:
                return self.fail_peek("expected `:`")
            self.i += 1
            if not self.value():
                return False
        self.i += 1
        self.remaining += 1
        return True

    def value(mut self) -> Bool:
        """Reads one value."""
        var p = self.whitespace()
        if p == _EOF:
            return self.fail_peek("EOF while parsing a value")
        if p == 0x6E:
            self.i += 1
            return self.ident("ull")
        if p == 0x74:
            self.i += 1
            return self.ident("rue")
        if p == 0x66:
            self.i += 1
            return self.ident("alse")
        if p == 0x2D:
            self.i += 1
            return self.number()
        if p >= 0x30 and p <= 0x39:
            return self.number()
        if p == 0x22:
            self.i += 1
            return self.string()
        if p == 0x5B:
            return self.array()
        if p == 0x7B:
            return self.object()
        return self.fail_peek("expected value")

    def document(mut self) -> Bool:
        """Reads one value and nothing after it but white space."""
        if not self.value():
            return False
        if self.whitespace() != _EOF:
            return self.fail_peek("trailing characters")
        return True


def serde_json_error(text: String) -> String:
    """The reason `serde_json::from_str` refuses `text` with, and where
    (`expected value at line 1 column 1`); empty when it accepts `text`. A
    number that is out of range, which serde_json refuses for a float only
    when it is read into one, is accepted."""
    var scan = _Scan(text)
    _ = scan.document()
    return scan.err.copy()
