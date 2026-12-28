# =============================================================================
# test_trace_table.mojo: the reader of the trace tables of the base sets.
#
# Ports this test of crates/js-mac-pool/tests/trace_table.rs:
# a_row_that_is_not_in_the_table_format_is_refused.
#
# Differences from the Rust test: the package holds the reader only (`parse_table`,
# the Rust `parse` of `common/trace.rs`); the Rust writer `render` and the rest of
# that file's tests belong to the Mac trace runner and are not ported.
#
# Tests with no Rust counterpart: a_table_reads_as_its_columns,
# comments_and_the_header_are_skipped and every_kind_and_mark_has_its_word.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool.trace_table import Kind, Mark, Row, TraceError, parse_table


def _refusal(text: String) -> Optional[TraceError]:
    try:
        _ = parse_table(text)
    except e:
        return Optional[TraceError](e^)
    return None


def test_a_row_that_is_not_in_the_table_format_is_refused() raises:
    var four = String("read\tonly\tfour\tcolumns")
    assert_true(_refusal(four).value() == TraceError(four))
    var unknown = String("bogus\tx\tyes\tyes\t-\t-\t-")
    assert_true(_refusal(unknown).value() == TraceError(unknown))
    var mark = String("read\tsubpath /bin\tmaybe\tyes\t-\t-\t-")
    assert_true(_refusal(mark).value() == TraceError(mark))
    var extra = String("read\tsubpath /bin\tyes\tyes\t-\t-\t-\tx")
    assert_true(_refusal(extra).value() == TraceError(extra))
    assert_equal(String(TraceError(four)), 'bad table row: "read\\tonly\\tfour\\tcolumns"')


def test_a_table_reads_as_its_columns() raises:
    var header = String("kind\tline\ttouched\tneeded\tworkloads\ttouched_by\tdenial_changed\n")
    var text = header
    text += "baseline\trun-true\t-\t-\tsuccess\t-\t-\n"
    text += "read\tsubpath /usr/lib\tyes\tyes\tcompile,run-true\tcompile/clang\t-\n"
    text += "name\tliteral /etc\t?\tno\t-\t-\tdenied:read-keychain\n"
    text += "setuid\t/usr/bin/su\t-\t-\t-\t-\t-\n"
    text += "setuid-new\t/usr/bin/new\t-\t-\t-\t-\t-\n"
    var rows = parse_table(text)
    assert_equal(len(rows), 5)
    assert_true(rows[0].kind == Kind.Baseline)
    assert_equal(rows[0].line, "run-true")
    assert_equal(len(rows[0].workloads), 1)
    assert_equal(rows[0].workloads[0], "success")
    assert_true(rows[1].kind == Kind.Read)
    assert_true(rows[1].touched == Mark.Yes)
    assert_true(rows[1].needed == Mark.Yes)
    assert_equal(len(rows[1].workloads), 2)
    assert_equal(rows[1].workloads[1], "run-true")
    assert_equal(rows[1].touched_by[0], "compile/clang")
    assert_equal(len(rows[1].denial_changed), 0)
    assert_true(rows[2].kind == Kind.Name)
    assert_true(rows[2].touched == Mark.Unknown)
    assert_true(rows[2].needed == Mark.No)
    assert_equal(rows[2].denial_changed[0], "denied:read-keychain")
    assert_true(rows[3].kind == Kind.Setuid)
    assert_true(rows[3].touched == Mark.Na)
    assert_true(rows[4].kind == Kind.SetuidNew)


def test_comments_and_the_header_are_skipped() raises:
    var text = String("# tool=x\n# arch=arm64\n")
    text += "kind\tline\ttouched\tneeded\tworkloads\ttouched_by\tdenial_changed\n"
    assert_equal(len(parse_table(text)), 0)
    assert_equal(len(parse_table("")), 0)


def test_every_kind_and_mark_has_its_word() raises:
    var kinds = List[String]()
    kinds.append("baseline")
    kinds.append("name")
    kinds.append("read")
    kinds.append("setuid")
    kinds.append("setuid-new")
    for i in range(len(kinds)):
        var rows = parse_table(kinds[i] + "\tx\t-\t-\t-\t-\t-")
        assert_equal(len(rows), 1)
    var marks = List[String]()
    marks.append("yes")
    marks.append("no")
    marks.append("?")
    marks.append("-")
    for i in range(len(marks)):
        var rows = parse_table("read\tx\t" + marks[i] + "\t" + marks[i] + "\t-\t-\t-")
        assert_equal(len(rows), 1)
    var row = Row(Kind.Read, "x")
    assert_true(row.touched == Mark.Na)
    assert_true(row.needed == Mark.Na)


def main() raises:
    test_a_row_that_is_not_in_the_table_format_is_refused()
    test_a_table_reads_as_its_columns()
    test_comments_and_the_header_are_skipped()
    test_every_kind_and_mark_has_its_word()
    print("test_trace_table: PASS")
