# =============================================================================
# test_allow_trace.mojo: the base sets of macOS 26 and 27 against the tables of
# the traces they were made from, byte for byte as the trace wrote them.
#
# Ports these tests of crates/js-mac-pool/tests/allow.rs, in its order:
# the_macos_26_base_set_is_what_the_trace_produced,
# the_macos_27_base_set_is_what_the_trace_produced,
# the_macos_26_base_set_leaves_out_every_line_the_trace_found_unused,
# the_macos_27_base_set_leaves_out_every_line_the_trace_found_unused,
# the_macos_26_trace_shows_every_workload_working_and_every_denial_holding,
# the_macos_27_trace_shows_every_workload_working_and_every_denial_holding,
# the_macos_26_base_set_reads_nothing_the_macos_15_set_does_not and
# the_macos_27_base_set_reads_nothing_the_macos_15_set_does_not.
#
# The tables are the Rust crate's (crates/js-mac-pool/tests/goldens/trace_macos26.tsv
# and trace_macos27.tsv); BUCK stages them under `golden/`. The table reader is
# the package's `trace_table` module, the port of `parse` of the Rust tests'
# `common/trace.rs`.
#
# Differences from the Rust tests: a traced version is a pair of its major and the
# name of its table, and the host lines the table must carry are listed in
# `_host_lines`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import MacosMajor, Match
from js_mac_pool.testing import golden
from js_mac_pool.trace_table import Kind, Mark, Row, parse_table


def _table(major: MacosMajor) -> String:
    if major == MacosMajor.Macos26:
        return "trace_macos26.tsv"
    return "trace_macos27.tsv"


def _host_lines(major: MacosMajor) -> List[String]:
    var out = List[String]()
    if major == MacosMajor.Macos26:
        out.append("# product-version=26.7.2\n")
        out.append("# build-version=25G332\n")
        out.append("# arch=arm64\n")
    else:
        out.append("# product-version=27.0.1\n")
        out.append("# build-version=26A434\n")
        out.append("# arch=arm64\n")
    return out^


def _rows(major: MacosMajor) raises -> List[Row]:
    return parse_table(golden(_table(major)))


struct MatchPath(Copyable, Movable):
    """A table line split into how it matches and the path."""

    var how: Match
    var path: String

    def __init__(out self, how: Match, path: String):
        self.how = how
        self.path = path


def _split_line(line: String) raises -> MatchPath:
    """A table line (`literal /usr`, `subpath /bin`) as the base set spells it."""
    var at = line.find(" ").or_else(-1)
    assert_true(at > 0, line)
    var how = String(line[byte=:at])
    var path = String(line[byte = at + 1 :])
    if how == "literal":
        return MatchPath(Match.Literal, path)
    if how == "subpath":
        return MatchPath(Match.Subpath, path)
    raise Error("unknown match " + how)


def _kept(row: Row) -> Bool:
    """A line is in a set only when a workload touched it or failed without it."""
    return row.touched == Mark.Yes or row.needed == Mark.Yes


def _is_line(row: Row) -> Bool:
    return row.kind == Kind.Name or row.kind == Kind.Read


def _assert_set_is_what_the_trace_produced(major: MacosMajor) raises:
    var table = golden(_table(major))
    var headers = _host_lines(major)
    for i in range(len(headers)):
        assert_true(headers[i] in table, headers[i])
    var rows = _rows(major)
    var base = major.base()

    var names = List[String]()
    for i in range(len(rows)):
        if rows[i].kind == Kind.Name and _kept(rows[i]):
            names.append(_split_line(rows[i].line).path)
    assert_true(base.names() == names)

    var kept_reads = List[MatchPath]()
    for i in range(len(rows)):
        if rows[i].kind == Kind.Read and _kept(rows[i]):
            kept_reads.append(_split_line(rows[i].line))
    var have = base.reads()
    assert_true(len(kept_reads) > 5)
    assert_equal(len(have), len(kept_reads))
    for i in range(len(have)):
        assert_true(have[i].how == kept_reads[i].how, kept_reads[i].path)
        assert_equal(have[i].path, kept_reads[i].path)

    var setuid = List[String]()
    for i in range(len(rows)):
        if rows[i].kind == Kind.Setuid:
            setuid.append(rows[i].line)
    assert_true(base.setuid() == setuid)


def test_the_macos_26_base_set_is_what_the_trace_produced() raises:
    _assert_set_is_what_the_trace_produced(MacosMajor.Macos26)


def test_the_macos_27_base_set_is_what_the_trace_produced() raises:
    _assert_set_is_what_the_trace_produced(MacosMajor.Macos27)


def _assert_set_leaves_out_every_unused_line(major: MacosMajor) raises:
    var base = major.base()
    var rows = _rows(major)
    var unused = 0
    for i in range(len(rows)):
        if not (_is_line(rows[i]) and not _kept(rows[i])):
            continue
        unused += 1
        var split = _split_line(rows[i].line)
        var listed = False
        if rows[i].kind == Kind.Name:
            for n in range(len(base.names())):
                if base.names()[n] == split.path:
                    listed = True
        else:
            for n in range(len(base.reads())):
                if base.reads()[n].path == split.path and base.reads()[n].how == split.how:
                    listed = True
        assert_false(listed, rows[i].line)
    assert_true(unused > 0)


def test_the_macos_26_base_set_leaves_out_every_line_the_trace_found_unused() raises:
    _assert_set_leaves_out_every_unused_line(MacosMajor.Macos26)


def test_the_macos_27_base_set_leaves_out_every_line_the_trace_found_unused() raises:
    _assert_set_leaves_out_every_unused_line(MacosMajor.Macos27)


def _assert_trace_ran_clean(major: MacosMajor) raises:
    var rows = _rows(major)
    var baselines = 0
    for i in range(len(rows)):
        if rows[i].kind != Kind.Baseline:
            continue
        baselines += 1
        var want = String("success")
        if rows[i].line.startswith("denied:"):
            want = "refused"
        assert_equal(len(rows[i].workloads), 1, rows[i].line)
        assert_equal(rows[i].workloads[0], want, rows[i].line)
    assert_true(baselines > 30)
    for i in range(len(rows)):
        if not _is_line(rows[i]):
            continue
        var expected_changes = rows[i].line == "literal /"
        assert_equal(len(rows[i].denial_changed) == 0, not expected_changes, rows[i].line)
        assert_true(rows[i].touched != Mark.Unknown, rows[i].line)


def test_the_macos_26_trace_shows_every_workload_working_and_every_denial_holding() raises:
    _assert_trace_ran_clean(MacosMajor.Macos26)


def test_the_macos_27_trace_shows_every_workload_working_and_every_denial_holding() raises:
    _assert_trace_ran_clean(MacosMajor.Macos27)


def _assert_set_reads_nothing_the_macos_15_set_does_not(major: MacosMajor) raises:
    var old = MacosMajor.Macos15.base()
    var new = major.base()
    for i in range(len(new.reads())):
        var found = False
        for o in range(len(old.reads())):
            if old.reads()[o] == new.reads()[i]:
                found = True
        assert_true(found, new.reads()[i].path)
    for i in range(len(new.names())):
        var found = False
        for o in range(len(old.names())):
            if old.names()[o] == new.names()[i]:
                found = True
        assert_true(found, new.names()[i])
    var granted = List[String]()
    for i in range(len(new.reads())):
        if new.reads()[i].how == Match.Subpath:
            granted.append(new.reads()[i].path)
    var rows = _rows(major)
    var seen = 0
    for i in range(len(rows)):
        if not (rows[i].kind == Kind.Setuid or rows[i].kind == Kind.SetuidNew):
            continue
        seen += 1
        var under = False
        for d in range(len(granted)):
            if rows[i].line.startswith(granted[d] + "/"):
                under = True
        var listed = False
        for s in range(len(new.setuid())):
            if new.setuid()[s] == rows[i].line:
                listed = True
        assert_equal(listed, under, rows[i].line)
        assert_equal(rows[i].kind == Kind.Setuid, under, rows[i].line)
    assert_true(seen > 15)


def test_the_macos_26_base_set_reads_nothing_the_macos_15_set_does_not() raises:
    _assert_set_reads_nothing_the_macos_15_set_does_not(MacosMajor.Macos26)


def test_the_macos_27_base_set_reads_nothing_the_macos_15_set_does_not() raises:
    _assert_set_reads_nothing_the_macos_15_set_does_not(MacosMajor.Macos27)


def main() raises:
    test_the_macos_26_base_set_is_what_the_trace_produced()
    test_the_macos_27_base_set_is_what_the_trace_produced()
    test_the_macos_26_base_set_leaves_out_every_line_the_trace_found_unused()
    test_the_macos_27_base_set_leaves_out_every_line_the_trace_found_unused()
    test_the_macos_26_trace_shows_every_workload_working_and_every_denial_holding()
    test_the_macos_27_trace_shows_every_workload_working_and_every_denial_holding()
    test_the_macos_26_base_set_reads_nothing_the_macos_15_set_does_not()
    test_the_macos_27_base_set_reads_nothing_the_macos_15_set_does_not()
    print("test_allow_trace: PASS")
