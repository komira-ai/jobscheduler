# =============================================================================
# test_watcher_compare.mojo: the watcher's comparison of the cloud's list with
# the machines the lease server shows.
#
# The port of these tests of crates/js-watch/tests/watcher.rs:
# `an_orphan_in_the_fake_cloud_reaches_the_sink_within_two_ticks`,
# `an_instance_the_server_catches_up_on_is_never_reported`,
# `without_any_status_there_are_no_orphans_only_the_heartbeat`,
# `a_list_that_fails_is_an_alert_and_never_an_empty_cloud` and
# `a_second_instance_with_a_known_name_is_unexplained`, with the exact words
# of the alerts and the count a failed list keeps (section 4.4 of the port
# plan). Nothing here dials anything.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_alert import FakeSink
from js_watch import (
    FakeCloud,
    FakeStatus,
    PoolBeat,
    Report,
    Seen,
    Settings,
    Status,
    Stray,
    StrayKind,
    Watcher,
)

comptime _STALE: UInt64 = 300
comptime _SWEEP: UInt64 = 1800
comptime _REPEAT: UInt64 = 3600


def _secs(n: UInt64) -> UInt64:
    """`n` seconds as nanoseconds."""
    return n * 1_000_000_000


struct _Rig(Movable):
    """A watcher over a fake cloud, a fake status page and the fake sink. The
    three fakes are handles: what a test changes on one the watcher sees."""

    var cloud: FakeCloud
    var status: FakeStatus
    var sink: FakeSink
    var watcher: Watcher[FakeCloud, FakeStatus, FakeSink]

    def __init__(out self, stale: UInt64):
        self.cloud = FakeCloud()
        self.status = FakeStatus(_shows(_some(1)))
        self.sink = FakeSink()
        var settings = Settings(_secs(stale), 2, _secs(_SWEEP), _secs(_REPEAT))
        self.watcher = Watcher(self.cloud.copy(), self.status.copy(), self.sink.copy(), settings)

    def tick(mut self, at: UInt64) -> Report:
        """One tick at `at` seconds, and the delivery of the alerts it handed
        to the sink."""
        var report = self.watcher.tick(_secs(at))
        self.watcher.flush()
        return report^


def _rig() -> _Rig:
    """A rig whose heartbeat is never stale in the time a test spans."""
    return _Rig(100_000)


def _rig_at(stale: UInt64) -> _Rig:
    """A rig that alarms on a heartbeat unchanged for `stale` seconds."""
    return _Rig(stale)


def _elastic(tick_ms: Optional[UInt64]) -> PoolBeat:
    """The heartbeat of a pool that has a scaler."""
    return PoolBeat(tick_ms, True)


def _some(n: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](n)


def _shows(beat: Optional[UInt64]) -> Status:
    """A status with one pool, `gpu`, that has a scaler and is at tick time
    `beat`, and no machine."""
    var status = Status()
    status.set_beat("gpu", _elastic(beat))
    return status^


def _seen(id: String, name: Optional[String], region: String) -> Seen:
    return Seen(id.copy(), name.copy(), region.copy())


def _stray(kind: StrayKind, id: String, region: String, cents: Optional[UInt64]) -> Stray:
    return Stray(kind, id.copy(), region.copy(), cents)


def _assert_keys(sink: FakeSink, want: String) raises:
    """Asserts that the sink holds exactly the alerts with these keys, comma
    joined, in the order it took them."""
    var keys = sink.keys()
    var got = String()
    for i in range(len(keys)):
        if i > 0:
            got += ","
        got += keys[i]
    assert_equal(got, want)


def _instances(*seen: Seen) -> List[Seen]:
    var all = List[Seen]()
    for each in seen:
        all.append(each.copy())
    return all^


def test_an_orphan_in_the_fake_cloud_reaches_the_sink_within_two_ticks() raises:
    var r = _rig()
    var page = _shows(_some(1))
    page.add_machine("js-a", Optional[String]("i-1"))
    page.add_machine("js-named", None)
    r.status.show(page^)
    r.cloud.set_instances(
        _instances(
            _seen("i-1", Optional[String]("js-a"), "region-a"),
            _seen("i-2", Optional[String]("js-named"), "region-a"),
            _seen("i-9", None, "region-b"),
        )
    )
    var report = r.tick(0)
    assert_equal(len(r.sink.sent()), 0)
    assert_equal(report.instances, 3)
    assert_equal(report.unexplained, 0)
    report = r.tick(60)
    _assert_keys(r.sink, "unexplained:fakecloud:i-9")
    var text = r.sink.sent()[0].text.copy()
    assert_true("region-b" in text and "name none" in text, text)
    assert_equal(report.unexplained, 1)
    _ = r.tick(120)
    assert_equal(len(r.sink.keys()), 1)

    # Gone for a tick, then back: counted from one again, said again at the
    # second sighting.
    r.cloud.set_instances(List[Seen]())
    _ = r.tick(180)
    r.cloud.set_instances(_instances(_seen("i-9", None, "region-b")))
    _ = r.tick(240)
    assert_equal(len(r.sink.keys()), 1)
    _ = r.tick(300)
    assert_equal(len(r.sink.keys()), 2)


def test_the_unexplained_alert_says_its_words_whole() raises:
    var r = _rig()
    r.cloud.set_instances(_instances(_seen("i-7", Optional[String]("js-x"), "region-c")))
    _ = r.tick(0)
    _ = r.tick(60)
    _assert_keys(r.sink, "unexplained:fakecloud:i-7")
    assert_equal(
        r.sink.sent()[0].text,
        (
            "the fakecloud instance i-7 (name js-x, region region-c) is in the provider's list and the lease server's"
            " status does not show it; it is billing and nothing owns it: end it by hand or with `js-watch abort`"
        ),
    )


def test_an_instance_the_server_catches_up_on_is_never_reported() raises:
    var r = _rig()
    r.cloud.set_instances(_instances(_seen("i-5", Optional[String]("js-new"), "region-a")))
    _ = r.tick(0)
    var page = _shows(_some(2))
    page.add_machine("js-new", None)
    r.status.show(page^)
    _ = r.tick(60)
    _ = r.tick(120)
    assert_equal(len(r.sink.sent()), 0)


def test_without_any_status_there_are_no_orphans_only_the_heartbeat() raises:
    var r = _rig()
    r.status.go_down()
    r.cloud.set_instances(_instances(_seen("i-5", None, "region-a")))
    var report = r.tick(0)
    _ = r.tick(60)
    _ = r.tick(120)
    assert_equal(len(r.sink.sent()), 0)
    assert_equal(report.instances, 1)
    assert_equal(report.unexplained, 0)


def test_a_list_that_fails_is_an_alert_and_never_an_empty_cloud() raises:
    var r = _rig()
    r.cloud.fail_instances(True)
    var report = r.tick(0)
    _ = r.tick(60)
    _assert_keys(r.sink, "list:fakecloud")
    assert_true("the instance list is down" in r.sink.sent()[0].text)
    assert_equal(
        r.sink.sent()[0].text,
        "cannot list the fakecloud instances (the instance list is down); nothing is checked",
    )
    assert_equal(report.instances, 0)
    assert_equal(report.alerts, 1)
    r.cloud.fail_instances(False)
    report = r.tick(120)
    assert_equal(report.alerts, 0)


def test_a_failed_list_keeps_the_counts_of_the_unexplained() raises:
    # The count of an unexplained instance is not cleared by a tick whose list
    # failed: the second sighting, after the failure, is the confirming one.
    var r = _rig()
    r.cloud.set_instances(_instances(_seen("i-9", None, "region-b")))
    _ = r.tick(0)
    r.cloud.fail_instances(True)
    _ = r.tick(60)
    r.cloud.fail_instances(False)
    _ = r.tick(120)
    _assert_keys(r.sink, "list:fakecloud,unexplained:fakecloud:i-9")


def test_a_second_instance_with_a_known_name_is_unexplained() raises:
    var r = _rig()
    var page = _shows(_some(1))
    page.add_machine("js-a", None)
    r.status.show(page^)
    r.cloud.set_instances(
        _instances(
            _seen("i-1", Optional[String]("js-a"), "region-a"),
            _seen("i-2", Optional[String]("js-a"), "region-a"),
        )
    )
    _ = r.tick(0)
    _ = r.tick(60)
    _assert_keys(r.sink, "unexplained:fakecloud:i-2")

    var q = _rig()
    var known = _shows(_some(1))
    known.add_machine("js-a", Optional[String]("i-1"))
    q.status.show(known^)
    q.cloud.set_instances(
        _instances(
            _seen("i-2", Optional[String]("js-a"), "region-a"),
            _seen("i-1", Optional[String]("js-a"), "region-a"),
        )
    )
    _ = q.tick(0)
    _ = q.tick(60)
    _assert_keys(q.sink, "unexplained:fakecloud:i-2")


def main() raises:
    test_an_orphan_in_the_fake_cloud_reaches_the_sink_within_two_ticks()
    test_the_unexplained_alert_says_its_words_whole()
    test_an_instance_the_server_catches_up_on_is_never_reported()
    test_without_any_status_there_are_no_orphans_only_the_heartbeat()
    test_a_list_that_fails_is_an_alert_and_never_an_empty_cloud()
    test_a_failed_list_keeps_the_counts_of_the_unexplained()
    test_a_second_instance_with_a_known_name_is_unexplained()
    print("test_watcher_compare: PASS")
