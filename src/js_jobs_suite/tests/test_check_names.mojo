# =============================================================================
# test_check_names.mojo: the names of the suite's checks are Rust's.
#
# `check_names` (check_names.mojo) is a list kept by hand beside the checks;
# Rust's `job_store_tests!` macro of crates/js-jobs/src/suite/mod.rs names
# every check once and makes one test of each. This test reads that macro's
# list from the Rust file (the test's `test_data` puts it at `suite_mod.rs`)
# and holds `check_names` to it: the same names, each once. The orders differ
# by design (check_names.mojo says why), so the two are compared sorted.
# =============================================================================

from std.pathlib import Path

from js_jobs_suite import check_names


def _sorted(var names: List[String]) -> List[String]:
    """`names` in bytewise order."""
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


def _rust_names() raises -> List[String]:
    """The check names the macro's `@each $backend;` list holds, in its
    order: one identifier a line, each followed by a comma, up to the line
    that closes the call."""
    var text = Path("suite_mod.rs").read_text()
    var start = text.find("@each $backend;\n").or_else(-1)
    if start < 0:
        raise Error("suite_mod.rs: no `@each $backend;` list")
    var names = List[String]()
    var lines = text[byte = start:].split("\n")
    for i in range(1, len(lines)):
        var line = String(String(lines[i]).strip())
        if line.startswith(")"):
            return names^
        if not line.endswith(","):
            raise Error("suite_mod.rs: an entry with no comma: " + line)
        names.append(String(line[byte = 0 : line.byte_length() - 1]))
    raise Error("suite_mod.rs: the list is not closed")


def _first_repeat(sorted_names: List[String]) -> String:
    """The first name `sorted_names` holds twice; empty when none."""
    for i in range(1, len(sorted_names)):
        if sorted_names[i] == sorted_names[i - 1]:
            return sorted_names[i].copy()
    return String("")


def _first_missing(want: List[String], got: List[String]) -> String:
    """The first name of `want` that `got` lacks; empty when none."""
    for i in range(len(want)):
        var found = False
        for j in range(len(got)):
            if got[j] == want[i]:
                found = True
                break
        if not found:
            return want[i].copy()
    return String("")


def test_check_names_are_the_rust_suites_names_each_once() raises:
    """`check_names` holds every name of Rust's `job_store_tests!` list and no
    other, each once. Catches a check of the Rust suite the port leaves out of
    its list (and so most likely out of its runner and test files), a name
    misspelled against Rust, a check listed twice, or one Rust does not
    have."""
    var rust = _sorted(_rust_names())
    var mojo = _sorted(check_names())
    if len(rust) == 0:
        raise Error("the Rust list is empty")
    var repeat = _first_repeat(mojo)
    if repeat != "":
        raise Error("check_names lists twice: " + repeat)
    var missing = _first_missing(rust, mojo)
    if missing != "":
        raise Error("check_names lacks the Rust check " + missing)
    var extra = _first_missing(mojo, rust)
    if extra != "":
        raise Error("check_names has a check Rust does not: " + extra)
    if len(rust) != len(mojo):
        raise Error("the Rust list repeats a name")


def main() raises:
    test_check_names_are_the_rust_suites_names_each_once()
    print("test_check_names: PASS")
