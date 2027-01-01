# =============================================================================
# testing_curve_burst.mojo: what the burst tests of the curve mode share:
# settings of the curve mode at a CPU slack the test sets, and a job of nothing
# that every host of a burst holds.
#
# The port of `slack` and `keeper` of
# crates/js-sched-placer/src/curve_burst_tests.rs. Its `started` is
# `testing_curve_scene.started`.
#
# Differences from the Rust helpers: none beyond the Mojo syntax.
# =============================================================================

from js_jobs import AllocationId, JobId
from js_sched import LoadConfig

from .curve_room_book import Ended, LiveJob
from .engine import Engine, Settings
from .sizes_class import Curves
from .sizes_mean import MeanKeys
from .testing import host
from js_sizing import Key
from .testing_curve_room import NOW_MS, mode


def slack(slack_permille: UInt32) raises -> Settings:
    """The settings of the curve mode with a CPU slack of `slack_permille` thousandths of the cores above them (0: 1.0x, 100: 1.1x)."""
    var settings = mode(Curves.On)
    var load = LoadConfig.default()
    load.s_cpu_permille = slack_permille
    settings.load = load^
    return settings^


def _bits_of(name: String) -> List[UInt8]:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(min(len(text), 16)):
        bits[i] = text[i]
    return bits^


def keeper(mut engine: Engine, on: String) raises:
    """Holds on `on` a job of nothing that started a minute before `NOW_MS`: it books no CPU or memory and has no class, so it is charged 0 for its life, and it ran in every reading of the host after it, which therefore counts in full as the host's use beyond its jobs."""
    var name = "keeper-" + on
    var held = LiveJob(
        AllocationId.from_bits(_bits_of(name)),
        host(on),
        0,
        0,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 60_000),
        Optional[Ended](),
    )
    engine.book.live.insert(JobId.parse(name), held^)


def text_of(values: List[UInt64]) -> String:
    """The figures of `values`, comma separated in brackets, for a failure message."""
    var out = String("[")
    for i in range(len(values)):
        if i > 0:
            out += ", "
        out += String(values[i])
    return out + "]"


def text_of_ints(values: List[Int]) -> String:
    """The figures of `values`, comma separated in brackets, for a failure message."""
    var out = String("[")
    for i in range(len(values)):
        if i > 0:
            out += ", "
        out += String(values[i])
    return out + "]"
