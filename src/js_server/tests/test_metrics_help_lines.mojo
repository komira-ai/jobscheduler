# =============================================================================
# test_metrics_help_lines.mojo: every HELP line a scrape of the server writes is
# the Rust text of its own family, at each curve mode.
#
# The Rust text is read from the goldens (golden.prom and placement.prom) and the
# non-test sources of crates/js-lease-server/src/metrics/, staged from there
# (`test_data` of the package's BUCK); the check is js_server_metrics.help_check's.
# A scrape is the answer of `metrics_route.scraped` over a state in which every
# family is written: jobs with an orphan, a host set aside that reported its load,
# swap and agent with a CPU sum and a memory sum, the telemetry of the placer, the
# recorder told the events of the known fixture, the process, the work over a
# Postgres store and the build; at `shadow` and `on` with the curve view and the
# memory shadow view (at `on` with the peaks, sums, predictions and terms of a host).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer import CurveView, MemoryShadowView, SumView, Telemetry
from js_placer.curves import (
    HostErrors,
    HostMemoryShadow,
    RecordDefinition,
    RecordResource,
    TermSource,
)
from js_sched.ordered import OrderedMap
from js_server.metrics_route import scraped
from js_server.metrics_snapshot import HostSeen, JobsSeen, OrphanSeen, Snapshot
from js_server.metrics_testing import known_telemetry, seen_host
from js_server_metrics import (
    Build,
    HeadHoldBucket,
    HeadHolds,
    Process,
    Recorder,
    StoreTally,
    Work,
)
from js_server_metrics.help_check import check_help_lines, load_rust_help, report
from js_server_metrics.testing import feed_known_events, known_procfs
from js_types import HostId, HostMark

comptime GIB = UInt64(1) << 30


def _goldens() -> List[String]:
    var out = List[String]()
    out.append("golden/golden.prom")
    out.append("golden/placement.prom")
    return out^


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _hosts() raises -> List[HostSeen]:
    """A host set aside that reported everything, and one that reported
    nothing."""
    var a = seen_host("host-a", 3_000, GIB, Optional[HostMark](HostMark.Held), Optional[UInt64](1_500_000), Optional[UInt64](2))
    a.host_swap_used_bytes = Optional[UInt64](GIB)
    a.agent_version = Optional[String]("0.1.0")
    a.agent_start_secs = Optional[UInt64](1_700_000_000)
    a.agent_rss_bytes = Optional[UInt64](50 << 20)
    var cpu = SumView()
    cpu.now = 3_000
    cpu.max = 4_000
    cpu.max_offset_ms = 2_500
    a.cpu_sum = Optional[SumView](cpu)
    var memory = SumView()
    memory.now = GIB
    memory.max = 2 * GIB
    memory.max_offset_ms = 60_000
    a.memory_sum = Optional[SumView](memory)
    var out = List[HostSeen]()
    out.append(a^)
    out.append(seen_host("host-b", 0, 0, Optional[HostMark](), Optional[UInt64](), Optional[UInt64]()))
    return out^


def _curves(with_hosts: Bool) raises -> CurveView:
    """The curve view at `shadow` (the class counts alone) or at `on` (a peak,
    a record of predictions and the CPU terms of a host besides)."""
    var view = CurveView()
    view.curve_classes = 3
    view.flat_classes = 5
    view.memory_curve_classes = 7
    view.memory_flat_classes = 11
    if with_hosts:
        view.host_peaks.insert(_host("host-a"), 12_250)
        var errors = HostErrors()
        errors.add(RecordResource.Cpu, 1, RecordDefinition.Survivor, 1_500, 1_000)
        view.predictions.insert(_host("host-a"), errors^)
        var terms = OrderedMap[TermSource, List[UInt64]]()
        var two = List[UInt64]()
        two.append(4_000)
        two.append(1_000)
        terms.insert(TermSource.Class, two^)
        view.host_terms.insert(_host("host-a"), terms^)
    return view^


def _shadow() raises -> MemoryShadowView:
    """The memory shadow view of a host that has a reading and a charge."""
    var seen = HostMemoryShadow()
    seen.measured_bytes = Optional[UInt64](UInt64(5) << 30)
    seen.remaining_bytes = Optional[UInt64](UInt64(2) << 30)
    seen.no_swap = True
    var view = MemoryShadowView()
    view.remaining_same = 5
    view.remaining_sooner = 8
    view.remaining_later = 4
    view.remaining_sooner_ms = 9_000
    view.hosts.insert(_host("host-a"), seen^)
    return view^


def _scrape(mode: String) raises -> String:
    """The text of a scrape of the state above at the curve mode `mode`."""
    var held = JobsSeen()
    held.orphans.append(OrphanSeen("host-a", 2, 1_500_000_000))
    held.callbacks_pending = 1
    var seen = Snapshot()
    seen.jobs = Optional[JobsSeen](held^)
    seen.hosts = _hosts()
    seen.telemetry = Optional[Telemetry](known_telemetry())
    if mode != "off":
        seen.curves = Optional[CurveView](_curves(mode == "on"))
        seen.memory = Optional[MemoryShadowView](_shadow())
    var recorder = Recorder()
    feed_known_events(recorder)
    var holds = List[HeadHolds]()
    holds.append(HeadHolds("dispatch-claim", List[HeadHoldBucket](), 1, 1_500_000_000))
    var work = Work(7, 5, Optional[StoreTally](StoreTally(41, 3)), holds^)
    var answer = scraped(seen^, recorder, Process.start(known_procfs()), work^, Build("1.2.3", "0123abc"))
    assert_equal(answer.status, 200)
    return answer.body.copy()


def _count(text: String, what: String) -> Int:
    var n = 0
    for line in text.split("\n"):
        if String(line).startswith(what):
            n += 1
    return n


def _every_help_line_is_the_rust_text(text: String) raises:
    var helps = _count(text, "# HELP ")
    assert_true(helps > 90, "the text has " + String(helps) + " families")
    assert_equal(helps, _count(text, "# TYPE "))
    var problems = check_help_lines(text, load_rust_help(_goldens()))
    assert_equal(len(problems), 0, report(problems))


def test_every_help_line_of_a_scrape_at_off_is_the_rust_text_of_its_family() raises:
    """Each `# HELP` line of a scrape with no curve mode, whose state writes the
    jobs, the orphans, the hosts, the agents, the placement, the recorder, the
    process, the work and the build, is the text of the family of that name, and
    no two share one."""
    var text = _scrape("off")
    assert_false("js_curve_classes" in text)
    assert_false("js_memory_remaining_max" in text)
    _every_help_line_is_the_rust_text(text)


def test_every_help_line_of_a_scrape_at_shadow_is_the_rust_text_of_its_family() raises:
    """Each `# HELP` line of a scrape at `shadow`, which adds the curve classes
    and the memory shadow's families to those of `off`, is the text of the
    family of that name."""
    var text = _scrape("shadow")
    assert_true("# HELP js_memory_remaining_max_sooner_milliseconds_total " in text)
    assert_true("# HELP js_host_cpu_booked_peak_millicores " in text)
    _every_help_line_is_the_rust_text(text)


def test_every_help_line_of_a_scrape_at_on_is_the_rust_text_of_its_family() raises:
    """Each `# HELP` line of a scrape at `on`, which writes the peaks, the
    predictions and the CPU terms of a curve host as well, is the text of the
    family of that name."""
    var text = _scrape("on")
    assert_true("\njs_host_cpu_booked_peak_millicores{host=\"host-a\"} 12250\n" in text, text)
    assert_true("\njs_host_cpu_terms_millicores{host=\"host-a\"" in text, text)
    _every_help_line_is_the_rust_text(text)


def _help_names(text: String, mut names: Dict[String, Bool]):
    for line in text.split("\n"):
        var l = String(line)
        if l.startswith("# HELP "):
            var rest = String(l.removeprefix("# HELP "))
            var space = rest.find(" ")
            names[String(rest[byte = 0 : space])] = True


def test_the_scrapes_at_off_shadow_and_on_together_write_a_help_line_for_every_family_of_the_rust_text() raises:
    """The families with a HELP line in the union of the three scrapes are
    exactly the families the Rust text names, so a family a state stops writing,
    or one the Rust text has and the port lacks, fails here."""
    var written = Dict[String, Bool]()
    _help_names(_scrape("off"), written)
    _help_names(_scrape("shadow"), written)
    _help_names(_scrape("on"), written)
    var rust = load_rust_help(_goldens())
    var missing = String()
    for name in rust.texts.keys():
        if not (name in written):
            missing += " " + String(name)
    var extra = String()
    for name in written.keys():
        if not (name in rust.texts):
            extra += " " + String(name)
    assert_equal(missing, "", "families the Rust text names and no scrape writes")
    assert_equal(extra, "", "families a scrape writes and the Rust text lacks")


def main() raises:
    test_every_help_line_of_a_scrape_at_off_is_the_rust_text_of_its_family()
    test_every_help_line_of_a_scrape_at_shadow_is_the_rust_text_of_its_family()
    test_every_help_line_of_a_scrape_at_on_is_the_rust_text_of_its_family()
    test_the_scrapes_at_off_shadow_and_on_together_write_a_help_line_for_every_family_of_the_rust_text()
    print("test_metrics_help_lines: PASS")
