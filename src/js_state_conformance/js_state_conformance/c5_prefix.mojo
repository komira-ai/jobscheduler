# =============================================================================
# c5_prefix.mojo: C5 prefix edges: a prefix scan returns exactly the live keys
# that start with the prefix, in key order, at the edges of the byte order a
# backend may bound its scan with: the empty prefix, a prefix whose last
# character has no successor (`char::MAX`), one of only `char::MAX`, one whose
# last character's successor lies across the surrogate gap, and prefixes of
# two, three and four bytes a character, whose successors cross from one UTF-8
# length to the next.
#
# The port of crates/js-state/src/conformance/c5_prefix.rs.
#
# Differences from the Rust code: `C5_PREFIX_EDGES` and `C5_PREFIX_KEYS` are the
# functions `c5_prefix_edge_table` and `c5_prefix_keys` (a `comptime` cannot
# hold a `List`), and each character beyond ASCII is built with `chr` where
# Rust writes a `\u{..}` escape.
# =============================================================================

from clock import ManualClock

from js_state import Cond, Txn

from ._say import debug_quoted
from ._support import commit_of, same_strs, scan_keys
from .backend import Backend


def _c(code: Int) -> String:
    """The character of the code point `code`."""
    return String(chr(code))


def _max() -> String:
    """`char::MAX`, U+10FFFF."""
    return _c(0x10FFFF)


struct PrefixEdge(Copyable, Movable):
    """One edge prefix of C5 and the keys of `c5_prefix_keys` under it, in key
    order."""

    # The prefix scanned.
    var prefix: String
    # The keys under it.
    var under: List[String]

    def __init__(out self, var prefix: String, var under: List[String]):
        """An edge prefix and the keys under it."""
        self.prefix = prefix^
        self.under = under^


def _strs3(a: String, b: String, c: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    return out^


def _strs2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _strs1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def c5_prefix_edge_table() -> List[PrefixEdge]:
    """Each edge prefix and the keys of `c5_prefix_keys` under it, in key
    order. The prefix's neighbours in `c5_prefix_keys` sort just before it and
    just after everything under it."""
    var m = _max()
    var table = List[PrefixEdge]()
    # ASCII: `.` sorts before `/` and `0` after it.
    table.append(PrefixEdge("p/", _strs3("p/", "p/a", "p/z" + m)))
    # No key: the neighbours on both sides stay out.
    table.append(PrefixEdge("o/", List[String]()))
    # The last character has no successor: the bound is `q0`, past the
    # character before.
    table.append(
        PrefixEdge("q/" + m, _strs3("q/" + m, "q/" + m + "a", "q/" + m + m.copy()))
    )
    # Only `char::MAX`: no string follows every key under it.
    table.append(PrefixEdge(m, _strs3(m, m + "a", m + m.copy())))
    table.append(PrefixEdge(m + m.copy(), _strs1(m + m.copy())))
    # U+D7FF's successor is U+E000, past the surrogates.
    var s = "s" + _c(0xD7FF)
    table.append(PrefixEdge(s, _strs2(s, s + m)))
    # Two, three and four bytes a character.
    var two = "m" + _c(0xE9)
    table.append(PrefixEdge(two, _strs2(two, two + "/x")))
    var three = "j" + _c(0x65E5)
    table.append(PrefixEdge(three, _strs1(three + _c(0x672C))))
    var four = "e" + _c(0x1F600)
    table.append(PrefixEdge(four, _strs1(four + "x")))
    # The successor is one byte longer than the character: one to two, two to
    # three and three to four bytes.
    var w1 = "w" + _c(0x7F)
    table.append(PrefixEdge(w1, _strs2(w1, w1 + "a")))
    var w2 = "w" + _c(0x7FF)
    table.append(PrefixEdge(w2, _strs2(w2, w2 + "a")))
    var w3 = "w" + _c(0xFFFF)
    table.append(PrefixEdge(w3, _strs2(w3, w3 + "a")))
    return table^


def c5_prefix_keys() -> List[String]:
    """The keys the clause stores: those under each prefix of
    `c5_prefix_edge_table` and their neighbours outside it."""
    var m = _max()
    var k = List[String]()
    k.append("n.")
    k.append("n0")
    k.append("p")
    k.append("p.z")
    k.append("p/")
    k.append("p/a")
    k.append("p/z" + m)
    k.append("p0")
    k.append("q/" + _c(0x10FFFE) + m)
    k.append("q/" + m)
    k.append("q/" + m + "a")
    k.append("q/" + m + m.copy())
    k.append("q0")
    k.append(_c(0x10FFFE))
    k.append(_c(0x10FFFE) + m)
    k.append(m)
    k.append(m + "a")
    k.append(m + m.copy())
    k.append("s" + _c(0xD7FE) + m)
    k.append("s" + _c(0xD7FF))
    k.append("s" + _c(0xD7FF) + m)
    k.append("s" + _c(0xE000))
    k.append("m" + _c(0xE8) + m)
    k.append("m" + _c(0xE9))
    k.append("m" + _c(0xE9) + "/x")
    k.append("m" + _c(0xEA))
    k.append("j" + _c(0x65E4) + m)
    k.append("j" + _c(0x65E5) + _c(0x672C))
    k.append("j" + _c(0x65E6))
    k.append("e" + _c(0x1F5FF) + m)
    k.append("e" + _c(0x1F600) + "x")
    k.append("e" + _c(0x1F601))
    k.append("w" + _c(0x7F))
    k.append("w" + _c(0x7F) + "a")
    k.append("w" + _c(0x80))
    k.append("w" + _c(0x7FF))
    k.append("w" + _c(0x7FF) + "a")
    k.append("w" + _c(0x800))
    k.append("w" + _c(0xFFFF))
    k.append("w" + _c(0xFFFF) + "a")
    k.append("w" + _c(0x10000))
    return k^


def _bytes_less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` bytewise (Rust's `str` order)."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x)
    if len(y) < n:
        n = len(y)
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _sorted_distinct(keys: List[String]) -> List[String]:
    """`keys` in bytewise order, each once (a `BTreeSet`'s iteration)."""
    var out = List[String]()
    for i in range(len(keys)):
        var at = len(out)
        var dup = False
        for j in range(len(out)):
            if out[j] == keys[i]:
                dup = True
                break
            if _bytes_less(keys[i], out[j]):
                at = j
                break
        if not dup:
            out.insert(at, keys[i])
    return out^


def c5_prefix_edges[B: Backend](backend: B) raises:
    """C5 prefix edges: stores `c5_prefix_keys`, then scans each prefix of
    `c5_prefix_edge_table` and the empty prefix. Each scan returns the keys
    under its prefix, in key order, and nothing else; the empty prefix returns
    every key."""
    var store = backend.open(ManualClock())
    var seed = Txn()
    var keys = c5_prefix_keys()
    for i in range(len(keys)):
        seed = seed^.put(keys[i], keys[i], Cond.absent())
    _ = commit_of(store, seed^, "the C5 prefix keys commit")

    var table = c5_prefix_edge_table()
    for i in range(len(table)):
        if not same_strs(scan_keys(store, table[i].prefix), table[i].under):
            raise Error(
                "C5 prefix edges: a scan of "
                + debug_quoted(table[i].prefix)
                + " returns the keys under it, in key order, and nothing else"
            )
    if not same_strs(scan_keys(store, ""), _sorted_distinct(keys)):
        raise Error(
            "C5 prefix edges: a scan of the empty prefix returns every key,"
            " in key order"
        )
