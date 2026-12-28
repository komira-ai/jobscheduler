# =============================================================================
# test_watcher_heartbeat.mojo: the heartbeat alarms of the watcher, on a clock
# that moves only when a test moves it.
#
# The port of these tests of crates/js-watch/tests/watcher.rs:
# `a_stale_heartbeat_raises_the_alarm_once_and_again_after_it_clears`,
# `an_unreadable_status_page_is_silence_too`,
# `a_static_pool_with_a_null_tick_time_never_alarms`,
# `a_scaler_that_never_ticks_alarms`,
# `a_pool_that_ticked_and_then_goes_null_alarms` and
# `one_wedged_pool_alarms_whatever_the_other_does`. The alarm words are held
# whole (section 4.4 of the port plan). Nothing here dials anything.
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


def _static_pool() -> Status:
    """A status with one pool, `static`, that has no scaler and a null tick
    time."""
    var status = Status()
    status.set_beat("static", PoolBeat(None, False))
    return status^


def _flag_free(tick_ms: Optional[UInt64]) -> Status:
    """A status with one pool, `gpu`, that does not say it has a scaler."""
    var status = Status()
    status.set_beat("gpu", PoolBeat(tick_ms, False))
    return status^


def _two(gpu: UInt64) -> Status:
    """A status with the pools `gpu` (at `gpu`) and `cpu` (frozen at 5), both
    with a scaler."""
    var status = Status()
    status.set_beat("gpu", _elastic(_some(gpu)))
    status.set_beat("cpu", _elastic(_some(5)))
    return status^


def test_a_stale_heartbeat_raises_the_alarm_once_and_again_after_it_clears() raises:
    var r = _rig_at(_STALE)
    for i in range(5):
        r.status.show(_shows(_some(100 + UInt64(i))))
        _ = r.tick(UInt64(i) * 60)
    assert_equal(len(r.sink.sent()), 0)
    # The tick time moved last at 240 s and is frozen from there.
    _ = r.tick(240 + _STALE - 1)
    assert_equal(len(r.sink.sent()), 0)
    _ = r.tick(240 + _STALE)
    _ = r.tick(240 + _STALE + 60)
    _assert_keys(r.sink, "heartbeat:gpu")
    var text = r.sink.sent()[0].text.copy()
    assert_true("300 seconds" in text, text)
    assert_true("does not move" in text, text)

    r.status.show(_shows(_some(999)))
    _ = r.tick(900)
    _ = r.tick(900 + _STALE)
    _assert_keys(r.sink, "heartbeat:gpu,heartbeat:gpu")


def test_the_heartbeat_alarm_says_its_words_whole() raises:
    var r = _rig_at(_STALE)
    r.status.show(_shows(_some(7)))
    _ = r.tick(0)
    _ = r.tick(_STALE)
    assert_equal(
        r.sink.sent()[0].text,
        (
            "the lease server has not ticked pool gpu for 300 seconds: its status answers but the tick time does not"
            " move (or has never appeared); check the server, and if it is down check for machines still running"
        ),
    )


def test_an_unreadable_status_page_is_silence_too() raises:
    var r = _rig_at(_STALE)
    r.status.go_down()
    _ = r.tick(0)
    _ = r.tick(_STALE - 1)
    assert_equal(len(r.sink.sent()), 0)
    _ = r.tick(_STALE)
    var text = r.sink.sent()[0].text.copy()
    _assert_keys(r.sink, "heartbeat")
    assert_true("the status page is down" in text, text)
    assert_equal(
        text,
        (
            "the lease server's status has not been readable for 300 seconds (the status page is down); check the"
            " server, and if it is down check for machines still running"
        ),
    )


def test_a_static_pool_with_a_null_tick_time_never_alarms() raises:
    var r = _rig_at(_STALE)
    r.status.show(_static_pool())
    var times: List[UInt64] = [10, 10 + _STALE, 10 + 2 * _STALE, 10 + 10 * _REPEAT]
    for i in range(len(times)):
        _ = r.tick(times[i])
    assert_equal(len(r.sink.sent()), 0)


def test_a_scaler_that_never_ticks_alarms() raises:
    var r = _rig_at(_STALE)
    r.status.show(_shows(None))
    _ = r.tick(10)
    _ = r.tick(10 + _STALE - 1)
    assert_equal(len(r.sink.sent()), 0)
    _ = r.tick(10 + _STALE)
    _assert_keys(r.sink, "heartbeat:gpu")
    assert_true("never appeared" in r.sink.sent()[0].text)


def test_a_pool_that_ticked_and_then_goes_null_alarms() raises:
    var r = _rig_at(_STALE)
    r.status.show(_flag_free(_some(5)))
    _ = r.tick(0)
    r.status.show(_flag_free(None))
    _ = r.tick(60)
    _ = r.tick(60 + _STALE - 1)
    assert_equal(len(r.sink.sent()), 0)
    _ = r.tick(60 + _STALE)
    _assert_keys(r.sink, "heartbeat:gpu")


def test_one_wedged_pool_alarms_whatever_the_other_does() raises:
    var r = _rig_at(_STALE)
    for i in range(7):
        r.status.show(_two(100 + UInt64(i)))
        _ = r.tick(UInt64(i) * 60)
    _assert_keys(r.sink, "heartbeat:cpu")
    assert_true("pool cpu" in r.sink.sent()[0].text)

    # The cpu pool leaves and returns still frozen: counted again from its
    # return.
    r.status.show(_shows(_some(200)))
    _ = r.tick(7 * 60)
    r.status.show(_two(300))
    _ = r.tick(8 * 60)
    _ = r.tick(8 * 60 + _STALE - 1)
    assert_equal(len(r.sink.keys()), 1)
    r.status.show(_two(301))
    _ = r.tick(8 * 60 + _STALE)
    _assert_keys(r.sink, "heartbeat:cpu,heartbeat:cpu")


def main() raises:
    test_a_stale_heartbeat_raises_the_alarm_once_and_again_after_it_clears()
    test_the_heartbeat_alarm_says_its_words_whole()
    test_an_unreadable_status_page_is_silence_too()
    test_a_static_pool_with_a_null_tick_time_never_alarms()
    test_a_scaler_that_never_ticks_alarms()
    test_a_pool_that_ticked_and_then_goes_null_alarms()
    test_one_wedged_pool_alarms_whatever_the_other_does()
    print("test_watcher_heartbeat: PASS")
