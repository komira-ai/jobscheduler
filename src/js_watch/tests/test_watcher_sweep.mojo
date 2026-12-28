# =============================================================================
# test_watcher_sweep.mojo: the periodic sweep for leftovers, the repeat of an
# alert that keeps holding, and `drive`.
#
# The port of these tests of crates/js-watch/tests/watcher.rs:
# `the_sweep_reports_strays_in_a_second_region`,
# `the_sweep_runs_when_due_and_a_cleaned_leftover_clears`,
# `a_failed_sweep_is_an_alert_and_keeps_what_it_knew`,
# `every_kind_of_stray_has_its_own_word`,
# `drive_ticks_on_the_given_clock_until_the_pause_says_stop` and
# `a_holding_leftover_is_said_again_at_repeat_after`, with the exact words of
# the sweep alerts (section 4.4 of the port plan). Nothing here dials anything.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_alert import FakeSink
from js_watch import (
    FakeCloud,
    FakeStatus,
    Pause,
    PoolBeat,
    Report,
    Seen,
    Settings,
    Status,
    Stray,
    StrayKind,
    TickClock,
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


def _strays(*each: Stray) -> List[Stray]:
    var all = List[Stray]()
    for one in each:
        all.append(one.copy())
    return all^


struct _StepClock(TickClock):
    """A clock that reads 60 s later each time it is read."""

    var now: UInt64

    def __init__(out self):
        self.now = 0

    def now_ns(mut self) -> UInt64:
        self.now += 60
        return _secs(self.now)


struct _ThreePauses(Pause):
    """A pause that says to go on twice and to stop the third time."""

    var pauses: Int

    def __init__(out self):
        self.pauses = 0

    def pause(mut self) -> Bool:
        self.pauses += 1
        return self.pauses < 3


def test_the_sweep_reports_strays_in_a_second_region() raises:
    var r = _rig()
    r.cloud.set_strays(
        _strays(
            _stray(StrayKind.Volume, "vol-1", "region-b", Optional[UInt64](1234)),
            _stray(StrayKind.FileSystem, "fs-1", "region-b", None),
        )
    )
    var report = r.tick(0)
    _assert_keys(r.sink, "stray:file-system:region-b:fs-1,stray:volume:region-b:vol-1")
    var sent = r.sink.sent()
    assert_true("12.34 USD per hour" in sent[1].text, sent[1].text)
    assert_true("region-b" in sent[1].text and "vol-1" in sent[1].text)
    assert_true("price the cloud did not say" in sent[0].text, sent[0].text)
    assert_equal(report.strays, 2)
    assert_equal(report.alerts, 2)


def test_the_stray_alert_says_its_words_whole() raises:
    var r = _rig()
    r.cloud.set_strays(
        _strays(
            _stray(StrayKind.Volume, "vol-1", "region-b", Optional[UInt64](1205)),
            _stray(StrayKind.Disk, "disk-1", "region-a", None),
        )
    )
    _ = r.tick(0)
    var sent = r.sink.sent()
    assert_equal(sent[0].key, "stray:disk:region-a:disk-1")
    assert_equal(
        sent[0].text,
        (
            "a leftover disk disk-1 in region-a carries this scheduler's marks and bills at a price the cloud did not"
            " say; the watcher counts it and does not touch it: remove it at the cloud yourself"
        ),
    )
    assert_equal(sent[1].key, "stray:volume:region-b:vol-1")
    assert_equal(
        sent[1].text,
        (
            "a leftover volume vol-1 in region-b carries this scheduler's marks and bills at 12.05 USD per hour; the"
            " watcher counts it and does not touch it: remove it at the cloud yourself"
        ),
    )


def test_the_sweep_runs_when_due_and_a_cleaned_leftover_clears() raises:
    var r = _rig()
    _ = r.tick(0)
    r.cloud.set_strays(_strays(_stray(StrayKind.Address, "ip-1", "region-a", None)))
    _ = r.tick(_SWEEP - 1)
    assert_equal(len(r.sink.sent()), 0)
    _ = r.tick(_SWEEP)
    _ = r.tick(_SWEEP + 60)
    _assert_keys(r.sink, "stray:address:region-a:ip-1")
    r.cloud.set_strays(List[Stray]())
    _ = r.tick(2 * _SWEEP)
    r.cloud.set_strays(_strays(_stray(StrayKind.Address, "ip-1", "region-a", None)))
    _ = r.tick(3 * _SWEEP)
    assert_equal(len(r.sink.keys()), 2)


def test_a_failed_sweep_is_an_alert_and_keeps_what_it_knew() raises:
    var r = _rig()
    r.cloud.set_strays(_strays(_stray(StrayKind.Disk, "disk-1", "region-a", None)))
    _ = r.tick(0)
    r.cloud.fail_strays(True)
    var report = r.tick(_SWEEP)
    _assert_keys(r.sink, "stray:disk:region-a:disk-1,sweep:fakecloud")
    assert_equal(
        r.sink.sent()[1].text,
        "cannot sweep the fakecloud account for leftovers (the leftover list is down)",
    )
    assert_equal(report.strays, 1)
    assert_equal(report.alerts, 2)
    r.cloud.fail_strays(False)
    report = r.tick(2 * _SWEEP)
    assert_equal(report.alerts, 1)


def test_a_failed_sweep_is_said_at_every_tick_until_a_sweep_works() raises:
    var r = _rig()
    r.cloud.fail_strays(True)
    var report = r.tick(0)
    assert_equal(report.alerts, 1)
    report = r.tick(60)
    assert_equal(report.alerts, 1)
    assert_equal(report.strays, 0)
    _assert_keys(r.sink, "sweep:fakecloud")


def test_every_kind_of_stray_has_its_own_word() raises:
    var kinds = StrayKind.all()
    assert_equal(len(kinds), 7)
    var words = List[String]()
    for i in range(len(kinds)):
        var word = kinds[i].as_str()
        assert_equal(String(kinds[i]), word)
        for j in range(len(words)):
            assert_true(words[j] != word, word)
        words.append(word)
    assert_equal(words[0], "instance")
    assert_equal(words[1], "volume")
    assert_equal(words[2], "network-interface")
    assert_equal(words[3], "address")
    assert_equal(words[4], "file-system")
    assert_equal(words[5], "disk")
    assert_equal(words[6], "queued-resource")


def test_drive_ticks_on_the_given_clock_until_the_pause_says_stop() raises:
    var r = _rig()
    r.cloud.fail_instances(True)
    var clock = _StepClock()
    var pause = _ThreePauses()
    r.watcher.drive(clock, pause)
    assert_equal(clock.now, 180)
    assert_equal(pause.pauses, 3)
    _assert_keys(r.sink, "list:fakecloud")


def test_a_holding_leftover_is_said_again_at_repeat_after() raises:
    var r = _rig()
    r.cloud.set_strays(_strays(_stray(StrayKind.Volume, "vol-1", "region-a", None)))
    _ = r.tick(0)
    _ = r.tick(60)
    _ = r.tick(60 + _REPEAT - 1)
    assert_equal(len(r.sink.keys()), 1)
    _ = r.tick(60 + _REPEAT)
    assert_equal(len(r.sink.keys()), 2)


def main() raises:
    test_the_sweep_reports_strays_in_a_second_region()
    test_the_stray_alert_says_its_words_whole()
    test_the_sweep_runs_when_due_and_a_cleaned_leftover_clears()
    test_a_failed_sweep_is_an_alert_and_keeps_what_it_knew()
    test_a_failed_sweep_is_said_at_every_tick_until_a_sweep_works()
    test_every_kind_of_stray_has_its_own_word()
    test_drive_ticks_on_the_given_clock_until_the_pause_says_stop()
    test_a_holding_leftover_is_said_again_at_repeat_after()
    print("test_watcher_sweep: PASS")
