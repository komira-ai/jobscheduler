# =============================================================================
# lint.mojo: the lint of a migration file.
#
# The port of the lint half of crates/js-state/src/postgres/schema.rs: `words`,
# `clauses`, `table_name` and `lint`. It reads text: a review guard for
# attested release content, not a security boundary. `always` is what no
# migration may do (control transactions, run dynamic SQL), `breaking` what an
# `expand` migration may not do while the previous release still serves.
#
# Differences from the Rust code:
# - `Found` holds `Optional[String]` where Rust holds `Option<&'static str>`.
# - `clauses` returns copies of the statement's word lists where Rust returns
#   slices of it.
# - `words` is public so that it can be tested; it was private in Rust.
# =============================================================================

comptime _DASH: UInt8 = 45
comptime _SLASH: UInt8 = 47
comptime _STAR: UInt8 = 42
comptime _SQUOTE: UInt8 = 39
comptime _DQUOTE: UInt8 = 34
comptime _SEMI: UInt8 = 59
comptime _COMMA: UInt8 = 44
comptime _OPEN: UInt8 = 40
comptime _CLOSE: UInt8 = 41
comptime _NEWLINE: UInt8 = 10
comptime _UNDERSCORE: UInt8 = 95


struct Found(Copyable, Movable):
    """What the lint found in a file: the first thing wrong in any migration
    (`always`) and the first thing wrong in an `expand` migration
    (`breaking`), each `None` when there is none."""

    # Refused in any migration.
    var always: Optional[String]
    # Refused in an expand migration.
    var breaking: Optional[String]

    def __init__(
        out self,
        var always: Optional[String],
        var breaking: Optional[String],
    ):
        self.always = always^
        self.breaking = breaking^


def _is_word_byte(c: UInt8) -> Bool:
    """Whether `c` is an ASCII letter or digit or `_`."""
    return (
        (c >= UInt8(48) and c <= UInt8(57))
        or (c >= UInt8(65) and c <= UInt8(90))
        or (c >= UInt8(97) and c <= UInt8(122))
        or c == _UNDERSCORE
    )


def _flush(mut word: List[UInt8], mut statements: List[List[String]]):
    """Ends the word being read: it goes, in upper case, to the last
    statement."""
    if len(word) == 0:
        return
    var upper = List[UInt8]()
    for i in range(len(word)):
        var c = word[i]
        if c >= UInt8(97) and c <= UInt8(122):
            upper.append(c - UInt8(32))
        else:
            upper.append(c)
    statements[len(statements) - 1].append(
        String(unsafe_from_utf8=Span(upper))
    )
    word.clear()


def _byte_at(text: String, i: Int) -> UInt8:
    """The byte of `text` at `i`, 0 past the end."""
    var b = text.as_bytes()
    if i < len(b):
        return b[i]
    return UInt8(0)


def words(sql: String) -> List[List[String]]:
    """The upper-case words of `sql`, one list per statement, without
    comments, quoted strings and quoted identifiers. A dollar-quoted body is
    kept: a `DO $$ ... DROP ... $$` must not hide a drop. `,`, `(` and `)` are
    words of their own: the lint reads clauses (split at a comma outside
    parentheses) and what comes after an opening parenthesis."""
    var b = sql.as_bytes()
    var n = len(b)
    var statements = List[List[String]]()
    statements.append(List[String]())
    var word = List[UInt8]()
    var i = 0
    while i < n:
        var c = b[i]
        var ahead = _byte_at(sql, i + 1)
        if c == _DASH and ahead == _DASH:
            _flush(word, statements)
            while i < n and b[i] != _NEWLINE:
                i += 1
        elif c == _SLASH and ahead == _STAR:
            _flush(word, statements)
            var depth = 1
            i += 2
            while i < n and depth > 0:
                var here = b[i]
                var after = _byte_at(sql, i + 1)
                if here == _SLASH and after == _STAR:
                    depth += 1
                    i += 1
                elif here == _STAR and after == _SLASH:
                    depth -= 1
                    i += 1
                i += 1
            continue
        elif c == _SQUOTE or c == _DQUOTE:
            _flush(word, statements)
            i += 1
            while i < n:
                if b[i] == c:
                    if i + 1 < n and b[i + 1] == c:
                        i += 1
                    else:
                        break
                i += 1
        elif c == _SEMI:
            _flush(word, statements)
            statements.append(List[String]())
        elif c == _COMMA or c == _OPEN or c == _CLOSE:
            _flush(word, statements)
            var one = List[UInt8]()
            one.append(c)
            statements[len(statements) - 1].append(
                String(unsafe_from_utf8=Span(one))
            )
        elif _is_word_byte(c):
            word.append(c)
        else:
            _flush(word, statements)
        i += 1
    _flush(word, statements)
    var kept = List[List[String]]()
    for k in range(len(statements)):
        if len(statements[k]) > 0:
            kept.append(statements[k].copy())
    return kept^


def clauses(stmt: List[String]) -> List[List[String]]:
    """The clauses of an `ALTER`-style statement: `stmt` split at the commas
    outside parentheses."""
    var out = List[List[String]]()
    var depth = 0
    var current = List[String]()
    for i in range(len(stmt)):
        var w = stmt[i].copy()
        if w == "(":
            depth += 1
        elif w == ")":
            if depth > 0:
                depth -= 1
        elif w == "," and depth == 0:
            out.append(current^)
            current = List[String]()
            continue
        current.append(w^)
    out.append(current^)
    return out^


def table_name(stmt: List[String], start: Int, stops: List[String]) -> String:
    """The words that name a table from index `start` of `stmt`, up to the
    first of `stops`, joined with `.`. Empty when a quoted name left nothing
    there: the caller then cannot tell which table it is and fails closed."""
    var out = String()
    var first = True
    for i in range(start, len(stmt)):
        var stop = False
        for k in range(len(stops)):
            if stmt[i] == stops[k]:
                stop = True
        if stop:
            break
        if not first:
            out += "."
        out += stmt[i]
        first = False
    return out^


def _has(stmt: List[String], word: String) -> Bool:
    """Whether `word` is one of the words of `stmt`."""
    for i in range(len(stmt)):
        if stmt[i] == word:
            return True
    return False


def _pair(stmt: List[String], a: String, b: String) -> Bool:
    """Whether the words `a` and `b` follow one another in `stmt`."""
    for i in range(len(stmt) - 1):
        if stmt[i] == a and stmt[i + 1] == b:
            return True
    return False


def _seq(stmt: List[String], a: String, b: String, c: String) -> Bool:
    """Whether the words `a`, `b` and `c` follow one another in `stmt`."""
    for i in range(len(stmt) - 2):
        if stmt[i] == a and stmt[i + 1] == b and stmt[i + 2] == c:
            return True
    return False


def _note(mut slot: Optional[String], what: String):
    """Records `what` in `slot` unless it already holds a finding."""
    if not slot:
        slot = Optional[String](what.copy())


def _one_of(word: String, choices: List[String]) -> Bool:
    """Whether `word` is one of `choices`."""
    for i in range(len(choices)):
        if word == choices[i]:
            return True
    return False


def _list(*items: String) -> List[String]:
    """The words `items` as a list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _clause_findings(stmt: List[String], mut breaking: Optional[String]):
    """The per-clause findings of the statement `stmt`: `ADD COLUMN a int
    DEFAULT 0, ADD COLUMN b text NOT NULL` must not let the first clause's
    default excuse the second."""
    var constraints = _list(
        "CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "EXCLUDE"
    )
    var parts = clauses(stmt)
    for k in range(len(parts)):
        var clause = parts[k].copy()
        if (
            _has(clause, "ADD")
            and _pair(clause, "NOT", "NULL")
            and not _has(clause, "DEFAULT")
        ):
            _note(breaking, "a NOT NULL column added without a default")
        for j in range(len(clause) - 1):
            if clause[j] == "ADD" and _one_of(clause[j + 1], constraints):
                _note(breaking, "ADD CONSTRAINT on an existing table")
                break


def _updates_rows(stmt: List[String]) -> Bool:
    """Whether `stmt` has an UPDATE that does something to rows: it starts a
    statement, or follows what starts one inside a body (`BEGIN`, `THEN`,
    `ELSE`, `LOOP`) or a parenthesis (a CTE). `ON CONFLICT DO UPDATE`, `ON
    UPDATE CASCADE`, `FOR UPDATE` and `GRANT UPDATE` do not rewrite rows of
    their own."""
    var starters = _list("BEGIN", "THEN", "ELSE", "LOOP", "(")
    for i in range(len(stmt)):
        if stmt[i] == "UPDATE" and (i == 0 or _one_of(stmt[i - 1], starters)):
            return True
    return False


def _index_of(stmt: List[String], word: String, start: Int) -> Int:
    """The index of the first `word` of `stmt` from `start`, -1 when there is
    none."""
    for i in range(start, len(stmt)):
        if stmt[i] == word:
            return i
    return -1


def lint(sql: String) -> Found:
    """Reads the migration file `sql` and reports the first thing it does that
    no migration may (`always`) and the first it does that an `expand`
    migration may not (`breaking`)."""
    var always = Optional[String]()
    var breaking = Optional[String]()
    # The tables this file creates: an index on one of them cannot lock out
    # the release that is still serving, a unique index on any other can.
    var created = List[String]()
    var statements = words(sql)
    for s in range(len(statements)):
        var stmt = statements[s].copy()
        if (
            _has(stmt, "COMMIT")
            or _has(stmt, "ROLLBACK")
            or _has(stmt, "ABORT")
            or _has(stmt, "SAVEPOINT")
        ):
            _note(always, "transaction control")
        if _has(stmt, "EXECUTE"):
            _note(always, "dynamic SQL (EXECUTE)")
        if _has(stmt, "DROP"):
            _note(breaking, "a DROP")
        if _has(stmt, "RENAME"):
            _note(breaking, "a RENAME")
        if _has(stmt, "TRUNCATE"):
            _note(breaking, "a TRUNCATE")
        if _has(stmt, "DELETE"):
            _note(breaking, "a DELETE")
        if _has(stmt, "ALTER") and _has(stmt, "TYPE") and not _has(
            stmt, "CREATE"
        ):
            _note(breaking, "a column type change")
        if _seq(stmt, "SET", "NOT", "NULL"):
            _note(breaking, "SET NOT NULL")
        if _pair(stmt, "SET", "DEFAULT"):
            _note(breaking, "SET DEFAULT")
        _clause_findings(stmt, breaking)
        if _seq(stmt, "CREATE", "OR", "REPLACE"):
            _note(breaking, "CREATE OR REPLACE")
        if _updates_rows(stmt):
            _note(breaking, "an UPDATE of rows")
        var table = _index_of(stmt, "TABLE", 0)
        if table >= 0 and stmt[0] == "CREATE":
            var skip = 0
            if (
                table + 3 < len(stmt)
                and stmt[table + 1] == "IF"
                and stmt[table + 2] == "NOT"
                and stmt[table + 3] == "EXISTS"
            ):
                skip = 3
            var name = table_name(
                stmt, table + 1 + skip, _list("(", "AS", "PARTITION", "OF")
            )
            if len(name.as_bytes()) > 0:
                created.append(name^)
        var unique = -1
        for i in range(len(stmt) - 2):
            if (
                stmt[i] == "CREATE"
                and stmt[i + 1] == "UNIQUE"
                and stmt[i + 2] == "INDEX"
            ):
                unique = i
                break
        if unique >= 0:
            var known = False
            var on = _index_of(stmt, "ON", unique)
            if on >= 0:
                var from_ = on + 1
                if from_ < len(stmt) and stmt[from_] == "ONLY":
                    from_ += 1
                var t = table_name(stmt, from_, _list("(", "USING"))
                if len(t.as_bytes()) > 0:
                    for k in range(len(created)):
                        if created[k] == t:
                            known = True
            if not known:
                _note(
                    breaking,
                    "a CREATE UNIQUE INDEX on a table not created in this"
                    " file",
                )
    return Found(always^, breaking^)
