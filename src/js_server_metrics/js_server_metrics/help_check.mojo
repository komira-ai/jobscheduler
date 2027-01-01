# =============================================================================
# help_check.mojo: the check that each HELP line of a scrape is the Rust text
# of its own family.
#
# A test gives `rust_help` the text of the Rust goldens and the text of the
# non-test Rust sources of crates/js-lease-server/src/metrics/, and
# `check_help_lines` the text of a scrape; what it returns is the list of the
# families whose HELP line is not the Rust text of the family of that name, each
# named with both texts. The check reads the Rust files, it does not hold a copy
# of their text.
#
# Where the Rust text of a family comes from:
# 1. A golden holding `# HELP <name> <text>` gives the text (authoritative).
# 2. Otherwise the Rust sources give it: every string literal equal to the
#    family's name is paired with the help of the call that writes the family.
#    The literal is paired by the form it is written in:
#    - bound by `let|const IDENT (: type)? = "name";`: the help argument of the
#      next `family(out, name, kind, help)`, `counter(out, name, help, ..)` or
#      `histogram(out, name, help, ..)` call whose name argument is IDENT;
#    - followed by `, IDENT`: the latest string binding of IDENT before it;
#    - followed by `, "gauge" | "counter" | "histogram", X`: X;
#    - followed by `, "text"`: that text.
#    A help argument is a literal or an identifier, read as its latest
#    `let|const IDENT (: type)? = "text";` before the call.
#
# A family a scrape writes that has no Rust text by either route is a problem
# (named), and so are two families of one scrape that share a HELP text.
#
# This module is in the package, not in `tests/`, so that the tests of this
# package and of `js_server` build on one copy and its lines are measured.
# =============================================================================

comptime DIFFERS = "help differs from the Rust text"
"""The kind of a problem: the HELP line is not the Rust text of its family."""
comptime NO_RUST_TEXT = "no Rust text for the family"
"""The kind of a problem: neither a golden nor the sources give the family a
text."""
comptime SHARED_TEXT = "help text shared with another family"
"""The kind of a problem: another family of the scrape has the same text."""
comptime UNREADABLE = "Rust source not readable"
"""The kind of a problem: a Rust source has a string literal that never ends."""

comptime _STR: UInt8 = 0
comptime _IDENT: UInt8 = 1
comptime _PUNCT: UInt8 = 2
comptime _CHAR: UInt8 = 3
comptime _NONE: UInt8 = 255

comptime _NL: UInt8 = 10
comptime _CR: UInt8 = 13
comptime _TAB: UInt8 = 9
comptime _SPACE: UInt8 = 32
comptime _QUOTE: UInt8 = 34
comptime _APOS: UInt8 = 39
comptime _SLASH: UInt8 = 47
comptime _BACKSLASH: UInt8 = 92


@fieldwise_init
struct HelpProblem(Copyable, Movable):
    """One family whose HELP line is not the Rust text of the family."""

    var family: String
    """The family's name."""
    var kind: String
    """What is wrong: `DIFFERS`, `NO_RUST_TEXT`, `SHARED_TEXT` or
    `UNREADABLE`."""
    var got: String
    """The text the scrape wrote; for `SHARED_TEXT` the other family that has
    it; for `UNREADABLE` the file's place."""
    var want: String
    """The Rust text, or the Rust texts (` | ` between them) of the family; empty
    when there is none."""


struct RustHelp(Movable):
    """The Rust text of each family, by name."""

    var texts: Dict[String, List[String]]
    """The HELP text or texts of each family the Rust code writes."""
    var faults: List[HelpProblem]
    """What could not be read of the Rust sources."""

    def __init__(out self):
        """No family."""
        self.texts = Dict[String, List[String]]()
        self.faults = List[HelpProblem]()


@fieldwise_init
struct _Tok(Copyable, Movable):
    var kind: UInt8
    var text: String


def _slice(text: String, start: Int, end: Int) -> String:
    """The bytes `start` up to `end` of `text`."""
    var bytes = text.as_bytes()
    return String(StringSlice(unsafe_from_utf8=bytes[start:end]))


def _is_ident_byte(c: UInt8) -> Bool:
    return (
        (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c >= 128
    )


def _char_len(b: Span[UInt8, _], i: Int) -> Int:
    """The bytes of the character literal that starts with the quote at `i`, or
    0 when it is a lifetime."""
    var n = len(b)
    if i + 1 >= n:
        return 0
    if b[i + 1] == _BACKSLASH:
        if i + 3 < n and b[i + 3] == _APOS and b[i + 2] != _NL:
            return 4
        return 0
    if b[i + 1] == _APOS:
        return 0
    var lead = b[i + 1]
    var width = 1
    if lead >= 240:
        width = 4
    elif lead >= 224:
        width = 3
    elif lead >= 128:
        width = 2
    if i + 1 + width < n and b[i + 1 + width] == _APOS:
        return width + 2
    return 0


def _tokens(source: String, mut faults: List[HelpProblem]) -> List[_Tok]:
    """The tokens of a Rust source: string literals (with their escapes and
    continuations read), identifiers, single punctuation bytes and character
    literals; comments and white space are skipped. A literal that never ends
    is a fault and ends the tokens."""
    var b = source.as_bytes()
    var n = len(b)
    var out = List[_Tok]()
    var i = 0
    while i < n:
        var c = b[i]
        if c == _SLASH and i + 1 < n and b[i + 1] == _SLASH:
            while i < n and b[i] != _NL:
                i += 1
            continue
        if c == _QUOTE:
            var j = i + 1
            var seg = j
            var text = String()
            var closed = False
            while j < n:
                var d = b[j]
                if d == _QUOTE:
                    closed = True
                    break
                if d == _BACKSLASH and j + 1 < n:
                    text += _slice(source, seg, j)
                    var e = b[j + 1]
                    if e == _NL:
                        j += 2
                        while j < n and (b[j] == _SPACE or b[j] == _TAB or b[j] == _NL):
                            j += 1
                        seg = j
                        continue
                    if e == 110:
                        text += "\n"
                    elif e == 116:
                        text += "\t"
                    elif e == 114:
                        text += "\r"
                    elif e == _QUOTE:
                        text += '"'
                    elif e == _APOS:
                        text += "'"
                    elif e == _BACKSLASH:
                        text += "\\"
                    else:
                        text += "\\"
                        j += 1
                        seg = j
                        continue
                    j += 2
                    seg = j
                    continue
                j += 1
            if not closed:
                faults.append(HelpProblem("", String(UNREADABLE), "unterminated string at byte " + String(i), ""))
                return out^
            text += _slice(source, seg, j)
            out.append(_Tok(_STR, text^))
            i = j + 1
            continue
        if _is_ident_byte(c):
            var j = i
            while j < n and _is_ident_byte(b[j]):
                j += 1
            out.append(_Tok(_IDENT, _slice(source, i, j)))
            i = j
            continue
        if c == _SPACE or c == _TAB or c == _NL or c == _CR:
            i += 1
            continue
        if c == _APOS:
            var width = _char_len(b, i)
            if width > 0:
                out.append(_Tok(_CHAR, _slice(source, i, i + width)))
                i += width
            else:
                i += 1
            continue
        out.append(_Tok(_PUNCT, _slice(source, i, i + 1)))
        i += 1
    return out^


def _at(tokens: List[_Tok], k: Int) -> _Tok:
    """The token `k`, or a token of no kind past either end."""
    if k < 0 or k >= len(tokens):
        return _Tok(_NONE, String())
    return tokens[k].copy()


def _punct(tokens: List[_Tok], k: Int, text: String) -> Bool:
    var t = _at(tokens, k)
    return t.kind == _PUNCT and t.text == text


def _binds(tokens: List[_Tok], j: Int) -> Bool:
    """Whether the token before `j` is `let` or `const`."""
    var before = _at(tokens, j - 1)
    return before.kind == _IDENT and (before.text == "let" or before.text == "const")


def _is_kind_text(text: String) -> Bool:
    return text == "gauge" or text == "counter" or text == "histogram"


def _binding(tokens: List[_Tok], k: Int, name: String) -> Optional[String]:
    """The text of the latest `let|const name (: type)? = "text";` before the
    token `k`; none when that binding holds anything else."""
    var j = k - 1
    while j >= 1:
        if tokens[j].kind == _IDENT and tokens[j].text == name and _binds(tokens, j):
            var m = j + 1
            while m < len(tokens) and not _punct(tokens, m, "="):
                m += 1
            var value = _at(tokens, m + 1)
            if value.kind == _STR and _punct(tokens, m + 2, ";"):
                return Optional[String](value.text)
            return Optional[String]()
        j -= 1
    return Optional[String]()


def _resolved(tokens: List[_Tok], at: Int, arg: _Tok) -> Optional[String]:
    """A help argument: its literal, or the binding of its identifier before
    the token `at`."""
    if arg.kind == _STR:
        return Optional[String](arg.text)
    if arg.kind == _IDENT:
        return _binding(tokens, at, arg.text)
    return Optional[String]()


def _help_of_bound(tokens: List[_Tok], k: Int) -> Optional[String]:
    """The help of the family whose name literal `k` is bound to an identifier:
    the help argument of the next call that names the family by it."""
    var j = k - 2
    while j >= 1 and not (tokens[j].kind == _IDENT and _binds(tokens, j)):
        j -= 1
    if j < 1:
        return Optional[String]()
    var ident = tokens[j].text
    for m in range(k + 1, len(tokens)):
        var t = tokens[m].copy()
        if t.kind == _IDENT and (t.text == "family" or t.text == "counter" or t.text == "histogram"):
            if _punct(tokens, m + 1, "(") and _at(tokens, m + 4).kind == _IDENT and _at(tokens, m + 4).text == ident:
                var slot = m + 8 if t.text == "family" else m + 6
                return _resolved(tokens, m, _at(tokens, slot))
        if t.kind == _IDENT and t.text == ident and _binds(tokens, m):
            return Optional[String]()
    return Optional[String]()


def _help_of(tokens: List[_Tok], k: Int) -> Optional[String]:
    """The help the name literal `k` is paired with; none when it is in none of
    the forms."""
    if _punct(tokens, k - 1, "="):
        return _help_of_bound(tokens, k)
    if not _punct(tokens, k + 1, ","):
        return Optional[String]()
    var a = _at(tokens, k + 2)
    if a.kind == _IDENT:
        return _binding(tokens, k, a.text)
    if a.kind == _STR and _is_kind_text(a.text) and _punct(tokens, k + 3, ","):
        return _resolved(tokens, k, _at(tokens, k + 4))
    if a.kind == _STR:
        return Optional[String](a.text)
    return Optional[String]()


def _is_family_name(text: String) -> Bool:
    """Whether `text` is `js_` and then lower-case letters, digits and
    underscores."""
    if not text.startswith("js_") or text.byte_length() == 3:
        return False
    for c in text.as_bytes():
        if not ((c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95):
            return False
    return True


def _add(mut texts: Dict[String, List[String]], name: String, text: String):
    """Adds `text` to the texts of `name` unless it is there."""
    var held = texts.get(name)
    if not held:
        var one = List[String]()
        one.append(text)
        texts[name] = one^
        return
    var list = held.value().copy()
    for i in range(len(list)):
        if list[i] == text:
            return
    list.append(text)
    texts[name] = list^


def rust_help(goldens: List[String], sources: List[String]) -> RustHelp:
    """The Rust text of each family: the HELP lines of `goldens` (texts of
    golden files), and for each family they do not hold, what the pairing of
    the string literals of `sources` (texts of Rust source files) gives."""
    var found = RustHelp()
    var golden = Dict[String, List[String]]()
    for g in range(len(goldens)):
        for line in goldens[g].split("\n"):
            var one = String(line)
            if not one.startswith("# HELP "):
                continue
            var rest = _slice(one, 7, one.byte_length())
            var space = rest.find(" ")
            if not space:
                continue
            var cut = space.value()
            _add(golden, _slice(rest, 0, cut), _slice(rest, cut + 1, rest.byte_length()))
    var paired = Dict[String, List[String]]()
    for s in range(len(sources)):
        var tokens = _tokens(sources[s], found.faults)
        for k in range(len(tokens)):
            if tokens[k].kind == _STR and _is_family_name(tokens[k].text):
                var help = _help_of(tokens, k)
                if help:
                    _add(paired, tokens[k].text, help.value())
    for entry in paired.items():
        if entry.key not in golden:
            found.texts[entry.key] = entry.value.copy()
    for entry in golden.items():
        found.texts[entry.key] = entry.value.copy()
    return found^


def _join(texts: List[String]) -> String:
    var out = String()
    for i in range(len(texts)):
        if i > 0:
            out += " | "
        out += texts[i]
    return out^


def check_help_lines(scrape: String, rust: RustHelp) -> List[HelpProblem]:
    """The problems of the HELP lines of `scrape`: a family whose text is not
    the Rust text of the family of that name, a family with no Rust text, and
    two families that share a text; and the faults of reading the Rust
    sources."""
    var problems = List[HelpProblem]()
    for i in range(len(rust.faults)):
        problems.append(rust.faults[i].copy())
    var owner = Dict[String, String]()
    for line in scrape.split("\n"):
        var one = String(line)
        if not one.startswith("# HELP "):
            continue
        var rest = _slice(one, 7, one.byte_length())
        var name = rest.copy()
        var text = String()
        var space = rest.find(" ")
        if space:
            name = _slice(rest, 0, space.value())
            text = _slice(rest, space.value() + 1, rest.byte_length())
        var want = rust.texts.get(name)
        if not want:
            problems.append(HelpProblem(name, String(NO_RUST_TEXT), text, String()))
        else:
            var list = want.value().copy()
            var matches = False
            for w in range(len(list)):
                if list[w] == text:
                    matches = True
            if not matches:
                problems.append(HelpProblem(name, String(DIFFERS), text, _join(list)))
        var other = owner.get(text)
        if other and other.value() != name:
            problems.append(HelpProblem(name, String(SHARED_TEXT), other.value(), text))
        else:
            owner[text] = name
    return problems^


def report(problems: List[HelpProblem]) -> String:
    """The problems as a failure's message, one block each: the family, what is
    wrong, the text the scrape wrote and the Rust text."""
    var out = String()
    for i in range(len(problems)):
        ref p = problems[i]
        out += p.family + ": " + p.kind + "\n  got:  " + p.got + "\n  want: " + p.want + "\n"
    return out^


def rust_source_paths() -> List[String]:
    """The paths, under `rust/`, of the non-test Rust sources of
    crates/js-lease-server/src/metrics/ that a test stages (its `test_data`)."""
    var out = List[String]()
    for name in [
        "absent",
        "build",
        "class",
        "ends",
        "histogram",
        "placement",
        "process",
        "render",
        "requests",
        "scrape",
        "start",
        "streak",
        "work",
    ]:
        out.append("rust/" + String(name) + ".rs")
    return out^


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def load_rust_help(golden_paths: List[String]) raises -> RustHelp:
    """The Rust text of each family, read from the golden files at
    `golden_paths` and the sources of `rust_source_paths`."""
    var goldens = List[String]()
    for i in range(len(golden_paths)):
        goldens.append(_read(golden_paths[i]))
    var sources = List[String]()
    var paths = rust_source_paths()
    for i in range(len(paths)):
        sources.append(_read(paths[i]))
    return rust_help(goldens, sources)
