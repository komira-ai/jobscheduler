# =============================================================================
# test_metrics_placer.mojo: what a scrape reads of the placer (`placer_views`)
# and of the hosts' agents, and the text the scrape answers for them.
#
# Ported from crates/js-lease-server/src/metrics/: tests.rs `a_scrape_reads_the_
# memory_shadow_view_of_a_placer_in_shadow`, `a_scrape_reads_the_curve_view_of_
# a_placer_at_on_and_none_otherwise` and `get_metrics_at_on_answers_the_curve_
# classes_and_each_curve_hosts_peak`; telemetry_tests.rs `a_scrape_reads_the_
# telemetry_of_the_placer`; prediction_route_tests.rs `get_metrics_answers_each_
# hosts_pairs_by_resource_offset_and_definition`; swap_tests.rs `get_metrics_
# answers_the_swap_in_use_each_host_reported`; agent_tests.rs both tests; and
# orphan_tests.rs all three.
#
# Differences from the Rust tests: no listener or HTTP router is built; a
# `get_metrics_*` test calls `metrics_route.answer` with what the scrape reads
# of the rig (its job store, its registry's hosts and `placer_views` of its
# placer), which is the text the mounted route answers. A heartbeat is the
# registry's (`Rig.beat`) or the pass server's (`serve_heartbeat`), not a JSON
# body through the route. The agent-side rigs are js_server_passes':
# `testing_engine.Rig` (a real placer, for the placer's views) and `PassRig`
# (the per-job heartbeat, for the hosts' rows).
#
# The two tests of oldest_tests.rs are in test_metrics_oldest.mojo.
# `get_metrics_at_on_answers_the_curve_classes_and_each_curve_hosts_peak` does
# not teach a class from an ended job (the teaching of the class profiles is
# the server's program, J32a), so its class counts are 0 and 0.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.address import SocketAddr
from js_jobs import Orphan
from js_jobs._ordered import OrderedMap
from js_server.metrics_render import render
from js_server.metrics_route import answer
from js_server.metrics_snapshot import PlacerViews, Snapshot, combine, orphans_seen, placer_views, read_jobs
from js_server.metrics_snapshot import JobsRead, JobsSeen, OrphanSeen
from js_server_metrics import Build, HeadHolds, Process, Recorder, StoreTally, Work
from js_server_metrics.testing import known_procfs
from js_server_passes.beat import heartbeat as serve_heartbeat, record_hello
from js_server_passes.limits import JobLimits
from js_server_passes.place import place_jobs
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_engine import Rig, config_of, hello_of, pool, reading, rig_of
from js_server_passes.testing_rig import PassRig, Session, agent_process, who_of
from js_registry.testing import hello as said_hello
from js_state import StoreTime
from js_types import HostId, ProviderId
from js_wire import HeldState, Heartbeat, NodeLoad as Wire, Phase
from js_types import TextMap

comptime GIB = UInt64(1) << 30


def _peer() raises -> Optional[SocketAddr]:
    return Optional[SocketAddr](SocketAddr.parse("10.0.0.9:4000"))


def _work() -> Work:
    return Work(7, 5, Optional[StoreTally](), List[HeadHolds]())


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _curves_rig(mode: String) raises -> Rig:
    """A rig of one pool whose placer is at `--placement-curves` `mode`
    (`off` for none), with `host-a` said hello."""
    var flags = List[String]()
    if mode != "off":
        flags.append("--placement-curves")
        flags.append(mode)
    var built = rig_of(config_of(pool(2, 8000, ""), flags), Optional[List[ProviderId]]())
    built.hello(hello_of("host-a", 8_000, 16 * GIB))
    return built^


def _scrape(ref r: Rig) raises -> String:
    """The text GET /metrics answers a private peer over the rig."""
    var got = answer(
        _peer(),
        "/metrics",
        r.jobs[],
        r.registry().hosts(),
        placer_views(r.placer()),
        Recorder(),
        Process.start(known_procfs()),
        _work(),
        Build("1.2.3", "0123abc"),
    )
    assert_equal(got.status, 200)
    return got.body.copy()


def _lines(text: String, prefix: String) -> List[String]:
    """The lines of `text` that start with `prefix`."""
    var out = List[String]()
    for line in text.split("\n"):
        if String(line).startswith(prefix):
            out.append(String(line))
    return out^


def _assert_lines(got: List[String], var want: List[String]) raises:
    assert_equal(len(got), len(want), "the number of lines: " + String(len(got)))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_a_scrape_reads_the_telemetry_of_the_placer() raises:
    """The scrape's views carry the telemetry of the placer: the counters it
    holds (nothing admitted yet) and, for the host that said hello, its charge;
    the views are the placer's own."""
    var r = _curves_rig("off")
    var views = placer_views(r.placer())
    assert_true(Bool(views.telemetry))
    var told = r.placer().telemetry()
    assert_equal(views.telemetry.value().counters.admitted, UInt64(0))
    assert_equal(views.telemetry.value().counters.admitted, told.counters.admitted)
    assert_equal(len(views.telemetry.value().hosts), len(told.hosts))
    var seen = combine(r.registry().hosts(), Optional[JobsRead](), views^)
    assert_true(Bool(seen.telemetry))
    assert_equal(seen.telemetry.value().counters.admitted, UInt64(0))


def test_placer_views_are_none_at_off_and_the_placers_own_at_shadow_and_on() raises:
    """`placer_views` of a placer at `off` carries its telemetry and neither
    view; at `shadow` the empty memory shadow and a curve view of no class and
    no host peak (nothing is booked by curve); at `on` the curve view the placer
    gives, which holds a peak for no host before a walk."""
    var off = placer_views(_curves_rig("off").placer())
    assert_true(Bool(off.telemetry))
    assert_false(Bool(off.curves))
    assert_false(Bool(off.memory))

    var shadow_rig = _curves_rig("shadow")
    var shadow = placer_views(shadow_rig.placer())
    assert_true(Bool(shadow.telemetry))
    assert_true(Bool(shadow.memory))
    assert_equal(shadow.memory.value().remaining_same, UInt64(0))
    assert_equal(shadow.memory.value().remaining_sooner, UInt64(0))
    assert_equal(shadow.memory.value().remaining_later, UInt64(0))
    assert_equal(len(shadow.memory.value().hosts), 0)
    assert_true(Bool(shadow.curves))
    assert_equal(shadow.curves.value().curve_classes, UInt64(0))
    assert_equal(shadow.curves.value().flat_classes, UInt64(0))
    assert_equal(len(shadow.curves.value().host_peaks), 0)

    var on_rig = _curves_rig("on")
    var on = placer_views(on_rig.placer())
    var expected = on_rig.placer().curve_view()
    assert_true(Bool(expected))
    assert_true(Bool(on.curves))
    assert_equal(on.curves.value().curve_classes, expected.value().curve_classes)
    assert_equal(len(on.curves.value().host_peaks), len(expected.value().host_peaks))
    assert_true(Bool(on.memory))


def test_a_scrape_reads_the_views_a_placement_leaves_in_the_placer() raises:
    """After a job is placed on `host-a` over a placer at `on`, `placer_views`
    shows the host in the memory shadow and the telemetry, and a scrape of the
    placer writes the curve families, the memory-shadow families and the
    telemetry's together."""
    var r = _curves_rig("on")
    r.beat("host-a", Optional[Wire](reading(1, 0, GIB)))
    var placed = r.place("job-one", 1_500, GIB)
    assert_true(Bool(placed))
    assert_equal(placed.value(), "host-a")
    var views = placer_views(r.placer())
    assert_true(Bool(views.telemetry.value().hosts.get(_host("host-a"))))
    assert_true(Bool(views.memory.value().hosts.get(_host("host-a"))))
    var text = _scrape(r)
    assert_true("\njs_curve_classes{state=\"curve\"} 0\n" in text, text)
    assert_true("# TYPE js_host_memory_no_swap gauge\njs_host_memory_no_swap{host=\"host-a\"} 0\n" in text, text)
    assert_true("\njs_placement_admissions_total " in text, text)
    assert_true('js_host_cpu_booked_flat_millicores{host="host-a"} 1500\n' in text, text)


def test_get_metrics_at_on_answers_the_curve_classes_and_each_curve_hosts_peak() raises:
    """GET /metrics over a server whose placer is at `on` and which placed a job
    of 1500 m on `host-a` answers `js_curve_classes` (no class taught), the host's
    peak, its booked CPU, its flat bookings and the maximum of its sum with the
    offset it is first reached at, every one for `host-a` alone; a server with no
    curve mode writes none of them. In-process: the answer of `metrics_route.answer`."""
    var r = _curves_rig("on")
    r.beat("host-a", Optional[Wire](reading(1, 0, GIB)))
    assert_true(Bool(r.place("new-live", 1_500, GIB)))
    var text = _scrape(r)
    _assert_lines(
        _lines(text, "js_curve_classes{"),
        ['js_curve_classes{state="curve"} 0', 'js_curve_classes{state="flat"} 0'],
    )
    _assert_lines(
        _lines(text, "js_host_cpu_booked_flat_millicores{"),
        ['js_host_cpu_booked_flat_millicores{host="host-a"} 1500'],
    )
    var peaks = _lines(text, "js_host_cpu_booked_peak_millicores{")
    assert_equal(len(peaks), 1)
    assert_true(peaks[0].startswith('js_host_cpu_booked_peak_millicores{host="host-a"} '), peaks[0])
    assert_equal(len(_lines(text, "js_host_cpu_booked_max_millicores{")), 1)
    assert_equal(len(_lines(text, "js_host_cpu_booked_max_offset_seconds{")), 1)
    var off = _scrape(_curves_rig("off"))
    assert_false("js_curve_classes" in off, off)
    assert_false("js_host_cpu_booked_peak_millicores" in off, off)


def _load(seq: UInt64, used: UInt64) -> Wire:
    return reading(seq, 0, used)


def test_get_metrics_answers_each_hosts_pairs_by_resource_offset_and_definition() raises:
    """Over a server whose placer is at `on` with two hosts, `host-b` reads 2 GiB
    at a pass and 3 GiB two seconds later: the scrape answers, for its memory at
    offset 0 and by each definition, one pair with the reading 3 GiB above the
    prediction (signed and absolute sum 3221225472), the pair counts at the later
    offsets are 0, and no line names `host-a`, which has no reading."""
    var r = _curves_rig("on")
    r.hello(hello_of("host-b", 8_000, 16 * GIB))
    r.advance(1_000)
    r.beat("host-b", Optional[Wire](_load(1, 2 * GIB)))
    _ = place_jobs(r.agents)
    r.advance(2_000)
    r.beat("host-b", Optional[Wire](_load(2, 3 * GIB)))
    var text = _scrape(r)
    for definition in ["ended0", "survivor"]:
        var now = 'host="host-b",resource="memory",offset_seconds="0",definition="' + String(definition) + '"'
        var later = 'host="host-b",resource="memory",offset_seconds="60",definition="' + String(definition) + '"'
        for name in ["js_host_sum_prediction_error_signed_sum", "js_host_sum_prediction_error_abs_sum_total"]:
            var found = List[String]()
            for line in _lines(text, String(name) + "{"):
                if now in line:
                    found.append(line)
            _assert_lines(found, [String(name) + "{" + now + "} 3221225472"])
        var pairs = List[String]()
        for line in _lines(text, "js_host_sum_predictions_total{"):
            if now in line or later in line:
                pairs.append(line)
        _assert_lines(
            pairs,
            ["js_host_sum_predictions_total{" + now + "} 1", "js_host_sum_predictions_total{" + later + "} 0"],
        )
    assert_equal(len(_lines(text, 'js_host_sum_prediction_error_signed_sum{host="host-a"')), 0)
    for line in _lines(text, "js_host_sum_prediction"):
        assert_false('host="host-a"' in line, line)


def _pass_load(seq: UInt64, swapped: Optional[UInt64], resident: Optional[UInt64]) -> Wire:
    var load = Wire(seq, 1_000_000 * seq, 0, GIB)
    load.host_nonfile_bytes = Optional[UInt64](UInt64(2) << 30)
    load.host_swap_used_bytes = swapped
    load.agent_rss_bytes = resident
    return load^


def _beat_with(mut r: PassRig, host: String, var load: Wire) raises:
    """A heartbeat of `host` in its session carrying `load`, taken by the
    server."""
    var session = r.sessions.get(host).value().copy()
    var beat = Heartbeat(host.copy(), session.epoch, session.secret.copy(), Phase.Serving)
    beat.load = Optional[Wire](load^)
    _ = serve_heartbeat(r.server, beat, who_of(host))


def _register_started(mut r: PassRig, host: String, version: String, start: Optional[UInt64]) raises:
    """Registers `host` past the route as an agent of `version` that started at
    `start` (none for an agent that reports none)."""
    var said = said_hello(host)
    said.pool = String("burst")
    said.agent_version = version.copy()
    said.agent_start_secs = start
    var caps = TextMap()
    _ = caps.insert("per-job", "true")
    _ = caps.insert("arch", "x86_64")
    said.capabilities = caps^
    said.agent_process = Optional[String](agent_process(host))
    var welcome = r.server.registry.hello(said, who_of(host))
    record_hello(r.server, _host(host), said, welcome)
    _ = r.sessions.insert(host.copy(), Session(welcome.epoch, welcome.session.copy()))


def _series(ref r: PassRig, prefix: String) raises -> List[String]:
    """The lines of a scrape of `r` that start with `prefix`."""
    var got = answer(
        _peer(),
        "/metrics",
        r.jobs[],
        r.server.registry.hosts(),
        PlacerViews(),
        Recorder(),
        Process.start(known_procfs()),
        _work(),
        Build("1.2.3", "0123abc"),
    )
    assert_equal(got.status, 200)
    return _lines(got.body, prefix)


def test_get_metrics_answers_the_swap_in_use_each_host_reported() raises:
    """The scrape answers each host's swap in use as its newest beat reported
    it: no series before any load, 3 GiB for the host whose load said so and none
    for the host whose load had no figure, then the newer reading's 0, and no
    series once a beat carries no load."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    r.register("host-b", True)
    _assert_lines(_series(r, "js_host_swap_used_bytes{"), List[String]())
    _beat_with(r, "host-a", _pass_load(1, Optional[UInt64](UInt64(3) << 30), Optional[UInt64]()))
    _beat_with(r, "host-b", _pass_load(1, Optional[UInt64](), Optional[UInt64]()))
    _assert_lines(_series(r, "js_host_swap_used_bytes{"), ['js_host_swap_used_bytes{host="host-a"} 3221225472'])
    _beat_with(r, "host-a", _pass_load(2, Optional[UInt64](0), Optional[UInt64]()))
    _assert_lines(_series(r, "js_host_swap_used_bytes{"), ['js_host_swap_used_bytes{host="host-a"} 0'])
    _ = r.beat(FakeAgent("host-a"))
    _assert_lines(_series(r, "js_host_swap_used_bytes{"), List[String]())


def test_get_metrics_answers_what_each_agent_reported_of_itself() raises:
    """The scrape answers each host's agent as its hello and beats reported it:
    a version series for each host that said hello and a start-time series only
    for the host whose hello gave one; no memory series before any load, the
    host's figure once a beat's load carries it, a 0 as a figure, and none once
    a later beat's load has none; and none of the three once the host is silent
    past its grace (lost)."""
    var r = PassRig.clocked(JobLimits.default())
    _register_started(r, "host-a", "0.1.0", Optional[UInt64](1_700_000_000))
    _register_started(r, "host-b", "0.2.0", Optional[UInt64]())
    _assert_lines(
        _series(r, "js_host_agent_"),
        [
            'js_host_agent_info{host="host-a",version="0.1.0"} 1',
            'js_host_agent_info{host="host-b",version="0.2.0"} 1',
            'js_host_agent_start_seconds{host="host-a"} 1700000000',
        ],
    )
    _beat_with(r, "host-a", _pass_load(1, Optional[UInt64](), Optional[UInt64](UInt64(50) << 20)))
    _beat_with(r, "host-b", _pass_load(1, Optional[UInt64](), Optional[UInt64]()))
    var with_memory = _series(r, "js_host_agent_")
    assert_equal(len(with_memory), 4)
    assert_equal(with_memory[3], 'js_host_agent_rss_bytes{host="host-a"} 52428800')
    _beat_with(r, "host-a", _pass_load(2, Optional[UInt64](), Optional[UInt64](0)))
    assert_equal(_series(r, "js_host_agent_")[3], 'js_host_agent_rss_bytes{host="host-a"} 0')
    _beat_with(r, "host-a", _pass_load(3, Optional[UInt64](), Optional[UInt64]()))
    assert_equal(len(_series(r, "js_host_agent_")), 3)
    _beat_with(r, "host-a", _pass_load(4, Optional[UInt64](), Optional[UInt64](UInt64(1) << 20)))
    assert_equal(len(_series(r, "js_host_agent_")), 4)
    r.advance(60 * 1_000_000_000)
    r.tick()
    _assert_lines(_series(r, "js_host_agent_"), List[String]())


def test_a_version_with_a_quote_and_a_backslash_is_written_escaped() raises:
    """A version with a quote and a backslash is written escaped in the `version`
    label, so the series stays one line of the text format."""
    var r = PassRig.clocked(JobLimits.default())
    _register_started(r, "host-a", 'v1"x\\y', Optional[UInt64]())
    _assert_lines(_series(r, "js_host_agent_"), ['js_host_agent_info{host="host-a",version="v1\\"x\\\\y"} 1'])


def _at(secs: UInt64) -> StoreTime:
    return StoreTime(secs * 1_000_000_000)


def test_a_scrape_reads_each_host_that_holds_orphans_with_its_oldest() raises:
    """A host whose row holds orphans is read with how many and how long the
    oldest has been listed by the store's clock (the earliest first-seen time,
    whatever the ids' order), and a host that holds none is not read at all."""
    var r = PassRig.clocked(JobLimits.default())
    r.advance(1_000 * 1_000_000_000)
    r.register("host-a", True)
    r.register("host-b", True)
    var row = r.jobs[].read_node(_host("host-b")).value().copy()
    var orphans = OrderedMap[String, Orphan]()
    _ = orphans.insert("a-newer", Orphan(first_seen=_at(900), end_asked=False))
    _ = orphans.insert("z-older", Orphan(first_seen=_at(400), end_asked=True))
    var state = row.record.state.copy()
    state.orphans = orphans^
    _ = r.jobs[].settle_node(row, state^)
    var read = r.jobs[].nodes()
    assert_equal(len(read.rows), 2)
    var seen = orphans_seen(read.rows, read.now)
    assert_equal(len(seen), 1)
    assert_equal(seen[0].host, "host-b")
    assert_equal(seen[0].count, UInt64(2))
    assert_equal(seen[0].oldest_ns, read.now.since(_at(400)))


def test_each_host_that_holds_orphans_has_its_count_and_oldest_age() raises:
    """Each host that holds orphans has one line of each of the two gauges, by
    host, the age in seconds (1.5 for 1500 ms); when no host holds one the
    families are their header alone."""
    var held = JobsSeen()
    held.orphans.append(OrphanSeen("host-b", 2, 1_500_000_000))
    var seen = Snapshot()
    seen.jobs = Optional[JobsSeen](held^)
    var text = render(seen, Recorder())
    assert_true('\njs_host_orphans{host="host-b"} 2\n' in text, text)
    assert_true('\njs_host_oldest_orphan_age_seconds{host="host-b"} 1.5\n' in text, text)
    var none = Snapshot()
    none.jobs = Optional[JobsSeen](JobsSeen())
    var empty = render(none, Recorder())
    assert_true("# TYPE js_host_orphans gauge\n" in empty, empty)
    assert_false("js_host_orphans{" in empty, empty)
    assert_false("js_host_oldest_orphan_age_seconds{" in empty, empty)


def test_a_scrape_of_a_server_shows_the_host_its_orphan_closes() raises:
    """After a host's heartbeat lists a job the store holds no record of, the
    scrape's text has that host's orphan count and the age of its orphan, read
    from its row at the store's clock (90 s on), and nothing for the host that
    lists none."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    r.register("host-b", True)
    var agent = FakeAgent("host-a")
    agent.hold("ghost", "00", HeldState.Running)
    var reply = r.beat(agent)
    assert_equal(len(reply.unknown_jobs), 1)
    assert_equal(reply.unknown_jobs[0], "ghost")
    _ = r.beat(FakeAgent("host-b"))
    r.advance(90 * 1_000_000_000)
    var read = read_jobs(r.jobs[])
    assert_equal(len(read.seen.orphans), 1)
    assert_equal(read.seen.orphans[0].host, "host-a")
    assert_true(read.seen.orphans[0].oldest_ns >= 90_000_000_000)
    assert_true(read.seen.orphans[0].oldest_ns < 91_000_000_000)
    var text = _series(r, "js_host_orphans{")
    _assert_lines(text, ['js_host_orphans{host="host-a"} 1'])
    var age = _series(r, 'js_host_oldest_orphan_age_seconds{host="host-a"} ')
    assert_equal(len(age), 1)
    assert_equal(len(_series(r, 'js_host_orphans{host="host-b"}')), 0)


def main() raises:
    test_a_scrape_reads_the_telemetry_of_the_placer()
    test_placer_views_are_none_at_off_and_the_placers_own_at_shadow_and_on()
    test_a_scrape_reads_the_views_a_placement_leaves_in_the_placer()
    test_get_metrics_at_on_answers_the_curve_classes_and_each_curve_hosts_peak()
    test_get_metrics_answers_each_hosts_pairs_by_resource_offset_and_definition()
    test_get_metrics_answers_the_swap_in_use_each_host_reported()
    test_get_metrics_answers_what_each_agent_reported_of_itself()
    test_a_version_with_a_quote_and_a_backslash_is_written_escaped()
    test_a_scrape_reads_each_host_that_holds_orphans_with_its_oldest()
    test_each_host_that_holds_orphans_has_its_count_and_oldest_age()
    test_a_scrape_of_a_server_shows_the_host_its_orphan_closes()
    print("test_metrics_placer: PASS")
