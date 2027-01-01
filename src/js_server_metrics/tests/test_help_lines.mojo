# =============================================================================
# test_help_lines.mojo: every HELP line the recorder, the process, the server's
# own work and the build write is the Rust text of its own family.
#
# The Rust text is read from the golden (golden.prom) and the non-test sources
# of crates/js-lease-server/src/metrics/, staged from there (`test_data` of the
# package's BUCK); the check is js_server_metrics.help_check's. The text is that
# of a recorder told the events of the known fixture, the process's four
# families over the known procfs, the work of a Postgres store with two names
# of holds and the build.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_server_metrics import (
    Build,
    HeadHoldBucket,
    HeadHolds,
    Process,
    Recorder,
    StoreTally,
    Work,
    write_build,
    write_process,
    write_work,
)
from js_server_metrics.help_check import check_help_lines, load_rust_help, report
from js_server_metrics.testing import feed_known_events, known_procfs


def _golden() -> List[String]:
    var out = List[String]()
    out.append("golden/golden.prom")
    return out^


def _count(text: String, what: String) -> Int:
    var n = 0
    for line in text.split("\n"):
        if String(line).startswith(what):
            n += 1
    return n


def test_every_help_line_of_the_recorder_process_work_and_build_is_the_rust_text_of_its_family() raises:
    """Each `# HELP` line of the text of the recorder told the known events,
    the process, the work over a Postgres store and the build is the text of the
    family of that name in the golden or the Rust sources, and no two families
    share one."""
    var recorder = Recorder()
    feed_known_events(recorder)
    var text = String()
    recorder.write(text)
    write_process(text, Process.start(known_procfs()).read())
    var holds = List[HeadHolds]()
    holds.append(HeadHolds("dispatch-claim", List[HeadHoldBucket](), 1, 1_500_000_000))
    write_work(text, Work(7, 5, Optional[StoreTally](StoreTally(41, 3)), holds^))
    write_build(text, Build("1.2.3", "0123abc"))
    var helps = _count(text, "# HELP ")
    assert_true(helps > 40, "the text has " + String(helps) + " families")
    assert_equal(helps, _count(text, "# TYPE "))
    for name in ["js_job_placements_total", "process_open_fds", "js_store_head_hold_seconds", "js_build_info"]:
        assert_true("# HELP " + String(name) + " " in text, String(name))
    var problems = check_help_lines(text, load_rust_help(_golden()))
    assert_equal(len(problems), 0, report(problems))


def main() raises:
    test_every_help_line_of_the_recorder_process_work_and_build_is_the_rust_text_of_its_family()
    print("test_help_lines: PASS")
