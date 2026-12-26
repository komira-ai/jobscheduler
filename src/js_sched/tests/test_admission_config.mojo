# =============================================================================
# test_admission_config.mojo: the settings of the load predicate and the flags
# that set some of them.
#
# Ports the seven tests of crates/js-sched/src/admission/config.rs, under
# their Rust names: `settings_are_brought_into_range`,
# `the_profile_floor_stays_between_a_half_and_the_flat_floor`,
# `the_cold_cap_is_one_per_32_cores_rounded_up`,
# `the_defaults_place_by_load_with_the_guard_and_expected_life_on`,
# `limits_floor_and_window_arithmetic`, `the_score_flags_parse_into_their_fields`
# and `the_pack_limit_flag_parses_in_thousandths`. Then tests of what those
# leave unrun: every default field, `normalised` at each bound of each
# clamp and leaving the other fields alone, every `apply_flag` arm (with one,
# two and no leading dashes), each refusal of a value (empty, a sign, a
# leading plus, spaces, a fraction, a trailing `%` where it is not allowed,
# overflow of the integer width, out of range) with the config unchanged,
# `FlagError` by exact text (its value quoted as Rust quotes a string) and by
# equality, the window helpers, the cold cap at its rounding and its clamp, the
# limits and floors, `scale` and `scale_up` at their rounding and their
# overflow to the maximum, and the equality of the settings in each field.
#
# Catches: a setting out of range reaching the predicate; a flag parsed into
# the wrong field, a value out of range clamped instead of refused, a refused
# value that changes the settings, a number syntax Rust refuses accepted (or
# one it accepts refused); an error text that differs from Rust's; window,
# limit, floor or cold-cap arithmetic that rounds the wrong way or wraps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import (
    FlagError,
    LoadConfig,
    MAX_CPU_SLACK_PERMILLE,
    PlacementLoad,
    scale,
    scale_up,
)
from js_sched.load import (
    DEFAULT_PACK_LIMIT_PERMILLE,
    MAX_BALANCE,
    MAX_PACK_LIMIT_PERMILLE,
)
from js_types.sched import FarmTime, Resources


def _u32(v: Int) -> UInt32:
    return UInt32(v)


def _u64(v: Int) -> UInt64:
    return UInt64(v)


def _try_flag(mut cfg: LoadConfig, name: String, value: String) -> Optional[FlagError]:
    """The error `apply_flag` raises, or empty when it applied."""
    try:
        cfg.apply_flag(name, value)
    except e:
        return Optional[FlagError](e^)
    return None


def _accepts(mut cfg: LoadConfig, name: String, value: String) -> Bool:
    return not Bool(_try_flag(cfg, name, value))


def _refuses(mut cfg: LoadConfig, name: String, value: String) -> Bool:
    """Whether `apply_flag` refuses the value as invalid, naming the flag and
    the value as given, and leaves the settings as they were."""
    var before = cfg
    var err = _try_flag(cfg, name, value)
    if not err:
        return False
    var e = err.take()
    return (
        (not e.is_unknown())
        and e.flag == name
        and e.value == value
        and cfg == before
    )


def _with_floors(f: Int, g: Int) -> LoadConfig:
    var cfg = LoadConfig()
    cfg.cpu_floor_permille = _u32(f)
    cfg.profile_floor_permille = _u32(g)
    return cfg.normalised()


def _cores(cores: Int) -> Resources:
    return Resources.new(_u64(cores) * 1000, 0)


def test_settings_are_brought_into_range() raises:
    # Catches: settings out of range reaching the predicate: a floor below a
    # half or above one, a zero window (every window the same index, a zero
    # staleness limit), a cold cap of 0 (no cold key ever runs) and a file
    # share above the whole node.
    var wild = LoadConfig()
    wild.window_ns = 0
    wild.cpu_floor_permille = 10
    wild.cold_per_window = Optional[UInt32](_u32(0))
    wild.file_share_permille = 9_000
    wild = wild.normalised()
    assert_equal(wild.window_ns, _u64(1_000_000))
    assert_equal(wild.cpu_floor_permille, _u32(500))
    assert_equal(wild.cold_per_window.value(), _u32(1))
    assert_equal(wild.file_share_permille, _u32(1000))
    var high = LoadConfig()
    high.cpu_floor_permille = 5_000
    assert_equal(high.normalised().cpu_floor_permille, _u32(1000))
    assert_true(LoadConfig().normalised() == LoadConfig())
    var wild2 = LoadConfig()
    wild2.score_balance = 9
    wild2.key_share_percent = 400
    wild2 = wild2.normalised()
    assert_equal(wild2.score_balance, _u32(4))
    assert_equal(wild2.key_share_percent, _u32(100))


def test_the_profile_floor_stays_between_a_half_and_the_flat_floor() raises:
    # Catches: the profile floor `g` outside 0.5 to `f` (a curve charged below
    # half of the flat cost, or above the floor the covered flat leases get),
    # the switches not on and the two guard settings not set by default.
    assert_equal(_with_floors(750, 100).profile_floor_permille, _u32(500))
    assert_equal(_with_floors(750, 600).profile_floor_permille, _u32(600))
    # Not above f.
    assert_equal(_with_floors(750, 900).profile_floor_permille, _u32(750))
    assert_equal(_with_floors(1000, 900).profile_floor_permille, _u32(900))
    # f moved: g follows.
    assert_equal(_with_floors(600, 750).profile_floor_permille, _u32(600))
    # f is clamped first.
    assert_equal(_with_floors(100, 100).profile_floor_permille, _u32(500))
    var d = LoadConfig()
    assert_true(d.profile)
    assert_true(d.profile_memory)
    # g stays at 750 under f = 1000.
    assert_equal(d.profile_floor_permille, _u32(750))
    assert_equal(d.flat_memory_slack_permille.value(), _u32(0))
    assert_equal(d.expected_life_delta_minutes.value(), _u32(2))


def test_the_cold_cap_is_one_per_32_cores_rounded_up() raises:
    # Catches: the default cold cap not being one per 32 cores rounded up (3
    # on 88 threads), a worker of under 32 cores getting none, and an explicit
    # setting being ignored.
    var cfg = LoadConfig()
    assert_equal(cfg.cold_cap(_cores(88)), _u32(3))
    assert_equal(cfg.cold_cap(_cores(64)), _u32(2))
    assert_equal(cfg.cold_cap(_cores(65)), _u32(3))
    assert_equal(cfg.cold_cap(_cores(16)), _u32(1))
    assert_equal(cfg.cold_cap(_cores(0)), _u32(1))
    var set = cfg
    set.cold_per_window = Optional[UInt32](_u32(12))
    assert_equal(set.cold_cap(Resources.new(88_000, 0)), _u32(12))


def test_the_defaults_place_by_load_with_the_guard_and_expected_life_on() raises:
    # Catches: a default that plans memory past a worker's, charges a covered
    # lease below its prediction, leaves the memory guard or the
    # expected-life end off, or keeps the booked rule: placement by load,
    # `s_cpu` 100 (1.1x), `s_mem` 0, `f` 1000, the guard at `d` 0 and the
    # charge ended at the expected life plus 2 minutes.
    var d = LoadConfig()
    assert_true(d.mode == PlacementLoad.On)
    assert_equal(d.s_cpu_permille, _u32(100))
    assert_equal(d.s_mem_permille, _u32(0))
    assert_equal(d.cpu_floor_permille, _u32(1000))
    assert_equal(d.flat_memory_slack_permille.value(), _u32(0))
    assert_equal(d.expected_life_delta_minutes.value(), _u32(2))
    var cap = Resources.new(8_000, 1000)
    assert_equal(d.cpu_limit(cap), _u64(8_800))
    assert_equal(d.mem_limit(cap), _u64(1000))
    assert_equal(d.floor_of(1_500), _u64(1_500))


def test_limits_floor_and_window_arithmetic() raises:
    # Catches: limits computed with the slack on the wrong resource,
    # overflowing, or the floor rounded down (an under-charge).
    var cfg = LoadConfig()
    var cap = Resources.new(88_000, 1000)
    assert_equal(cfg.cpu_limit(cap), _u64(96_800))
    assert_equal(cfg.mem_limit(cap), _u64(1000))
    var loose = cfg
    loose.s_mem_permille = 500
    loose.s_cpu_permille = 0
    assert_equal(loose.mem_limit(cap), _u64(1500))
    # 0 is 1.0x.
    assert_equal(loose.cpu_limit(cap), _u64(88_000))
    assert_equal(cfg.cpu_limit(Resources.new(UInt64.MAX, 0)), UInt64.MAX)
    var three_quarters = cfg
    three_quarters.cpu_floor_permille = 750
    assert_equal(three_quarters.floor_of(1000), _u64(750))
    # Rounded up.
    assert_equal(three_quarters.floor_of(1), _u64(1))
    assert_equal(
        three_quarters.floor_of(UInt64.MAX), UInt64(13_835_058_055_282_163_712)
    )
    assert_equal(cfg.floor_of(1000), _u64(1000))
    assert_equal(cfg.floor_of(UInt64.MAX), UInt64.MAX)
    assert_equal(cfg.window_usec(), _u64(5_000_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(4_999)), _u64(0))
    assert_equal(cfg.window_index(FarmTime.from_millis(5_000)), _u64(1))


def test_the_score_flags_parse_into_their_fields() raises:
    # Catches: a score flag parsed into the wrong field, a value out of range
    # clamped silently instead of refused (a typo would run), a failed parse
    # changing the config, and a `%` suffix on the key share not accepted.
    var cfg = LoadConfig()
    assert_true(_accepts(cfg, "--placement-score-balance", "3"))
    assert_true(_accepts(cfg, "--placement-score-slack-tol-ppm", "2500"))
    assert_true(_accepts(cfg, "--placement-key-share", "40%"))
    assert_equal(cfg.score_balance, _u32(3))
    assert_equal(cfg.score_slack_tol_ppm, _u64(2_500))
    assert_equal(cfg.key_share_percent, _u32(40))
    assert_true(_accepts(cfg, "--placement-cpu-slack", "250"))
    assert_equal(cfg.s_cpu_permille, _u32(250))
    assert_true(_accepts(cfg, "placement-cpu-slack", "0"))
    assert_equal(cfg.s_cpu_permille, _u32(0))
    assert_true(_accepts(cfg, "placement-cpu-slack", "1000"))
    assert_equal(cfg.s_cpu_permille, _u32(1000))
    assert_true(_accepts(cfg, "placement-key-share", "100"))
    assert_equal(cfg.key_share_percent, _u32(100))
    var before = cfg
    assert_true(_refuses(cfg, "--placement-score-balance", "5"))
    assert_true(_refuses(cfg, "--placement-score-balance", "-1"))
    assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", "1%"))
    assert_true(_refuses(cfg, "--placement-key-share", "101"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "1001"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "-1"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "10%"))
    assert_true(_refuses(cfg, "--placement-key-share", ""))
    var unknown = _try_flag(cfg, "--placement-s-cpu", "100")
    assert_true(Bool(unknown))
    assert_true(unknown.value().is_unknown())
    assert_true(unknown.value() == FlagError.Unknown("--placement-s-cpu"))
    assert_true(cfg == before)
    var wild = LoadConfig()
    wild.s_cpu_permille = 5_000
    assert_equal(wild.normalised().s_cpu_permille, MAX_CPU_SLACK_PERMILLE)
    assert_equal(
        String(FlagError.Unknown("--placement-s-cpu")),
        "unknown placement flag --placement-s-cpu",
    )
    assert_equal(
        String(FlagError.Invalid("--placement-key-share", "101")),
        '--placement-key-share: invalid value "101"',
    )


def test_the_pack_limit_flag_parses_in_thousandths() raises:
    # Behaviour: `--placement-pack-limit` sets `pack_limit_permille` in
    # thousandths (with or without the dashes) from 0 to 1000; a value above
    # 1000, not a number, negative or a fraction is refused with the flag and
    # the value as given, and the config is left as it was; `normalised`
    # brings a field set past 1000 down to it; the default is 500.
    # Catches: a typo such as 1001 clamped and run, a failed parse changing
    # the limit, and the limit not reaching the score.
    var cfg = LoadConfig()
    assert_equal(cfg.pack_limit_permille, _u32(500))
    assert_true(_accepts(cfg, "--placement-pack-limit", "650"))
    assert_equal(cfg.pack_limit_permille, _u32(650))
    assert_true(_accepts(cfg, "--placement-pack-limit", "800"))
    assert_equal(cfg.pack_limit_permille, _u32(800))
    assert_true(_accepts(cfg, "--placement-pack-limit", "0"))
    assert_equal(cfg.pack_limit_permille, _u32(0))
    assert_true(_accepts(cfg, "placement-pack-limit", "1000"))
    assert_equal(cfg.pack_limit_permille, _u32(1000))
    var before = cfg
    assert_true(_refuses(cfg, "--placement-pack-limit", "1001"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "abc"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "-1"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "0.8"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "80%"))
    assert_true(_refuses(cfg, "--placement-pack-limit", ""))
    # A refused value changes nothing.
    assert_true(cfg == before)
    var err = _try_flag(cfg, "--placement-pack-limit", "abc")
    assert_equal(
        String(err.value()), '--placement-pack-limit: invalid value "abc"'
    )
    var wild = LoadConfig()
    wild.pack_limit_permille = 5_000
    assert_equal(wild.normalised().pack_limit_permille, _u32(1000))
    var within = LoadConfig()
    within.pack_limit_permille = 640
    assert_equal(within.normalised().pack_limit_permille, _u32(640))
    assert_equal(LoadConfig().pack_limit_permille, _u32(500))


def test_every_default_field() raises:
    # Catches: a default that differs from Rust's in any one field, and
    # `LoadConfig()` and `default()` that disagree.
    var d = LoadConfig()
    assert_true(d.mode == PlacementLoad.On)
    assert_equal(d.window_ns, _u64(5_000_000_000))
    assert_equal(d.cpu_floor_permille, _u32(1000))
    assert_equal(d.s_cpu_permille, _u32(100))
    assert_equal(d.s_mem_permille, _u32(0))
    assert_false(Bool(d.cold_per_window))
    assert_equal(d.file_share_permille, _u32(250))
    assert_true(d.profile)
    assert_true(d.profile_memory)
    assert_equal(d.profile_floor_permille, _u32(750))
    assert_equal(d.flat_memory_slack_permille.value(), _u32(0))
    assert_equal(d.expected_life_delta_minutes.value(), _u32(2))
    assert_equal(d.score_balance, _u32(1))
    assert_equal(d.score_slack_tol_ppm, _u64(10_000))
    assert_equal(d.key_share_percent, _u32(25))
    assert_equal(d.pack_limit_permille, DEFAULT_PACK_LIMIT_PERMILLE)
    assert_true(LoadConfig.default() == LoadConfig())


def test_the_constants() raises:
    # Catches: a bound of a setting that differs from Rust's.
    assert_equal(MAX_CPU_SLACK_PERMILLE, _u32(1000))
    assert_equal(MAX_BALANCE, _u32(4))
    assert_equal(MAX_PACK_LIMIT_PERMILLE, _u32(1000))


def test_placement_load_equality() raises:
    # Catches: the two modes comparing equal, or a mode unequal to itself.
    assert_true(PlacementLoad.On == PlacementLoad.On)
    assert_true(PlacementLoad.Off == PlacementLoad.Off)
    assert_false(PlacementLoad.On == PlacementLoad.Off)
    assert_true(PlacementLoad.On != PlacementLoad.Off)
    assert_true(PlacementLoad.default() == PlacementLoad.On)


def test_normalised_window_bound() raises:
    # Catches: a window below a millisecond kept, or one at a millisecond or
    # above changed.
    var cfg = LoadConfig()
    cfg.window_ns = 999_999
    assert_equal(cfg.normalised().window_ns, _u64(1_000_000))
    cfg.window_ns = 1_000_000
    assert_equal(cfg.normalised().window_ns, _u64(1_000_000))
    cfg.window_ns = 1_000_001
    assert_equal(cfg.normalised().window_ns, _u64(1_000_001))
    cfg.window_ns = UInt64.MAX
    assert_equal(cfg.normalised().window_ns, UInt64.MAX)


def test_normalised_floor_bounds() raises:
    # Catches: the CPU floor clamped at the wrong end, or off by one at 500
    # and 1000.
    var cfg = LoadConfig()
    cfg.cpu_floor_permille = 499
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(500))
    cfg.cpu_floor_permille = 500
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(500))
    cfg.cpu_floor_permille = 501
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(501))
    cfg.cpu_floor_permille = 1000
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(1000))
    cfg.cpu_floor_permille = 1001
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(1000))
    cfg.cpu_floor_permille = 0
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(500))
    cfg.cpu_floor_permille = UInt32.MAX
    assert_equal(cfg.normalised().cpu_floor_permille, _u32(1000))


def test_normalised_profile_floor_bounds() raises:
    # Catches: the profile floor clamped to a fixed top instead of the
    # clamped `f`, or off by one at 500 and at `f`.
    assert_equal(_with_floors(800, 499).profile_floor_permille, _u32(500))
    assert_equal(_with_floors(800, 500).profile_floor_permille, _u32(500))
    assert_equal(_with_floors(800, 799).profile_floor_permille, _u32(799))
    assert_equal(_with_floors(800, 800).profile_floor_permille, _u32(800))
    assert_equal(_with_floors(800, 801).profile_floor_permille, _u32(800))
    assert_equal(_with_floors(500, 900).profile_floor_permille, _u32(500))
    assert_equal(_with_floors(5_000, 1_001).profile_floor_permille, _u32(1000))


def test_normalised_cold_per_window() raises:
    # Catches: an unset cold cap turned into a number, a cap of 1 or more
    # changed, a cap of 0 kept.
    var cfg = LoadConfig()
    assert_false(Bool(cfg.normalised().cold_per_window))
    cfg.cold_per_window = Optional[UInt32](_u32(0))
    assert_equal(cfg.normalised().cold_per_window.value(), _u32(1))
    cfg.cold_per_window = Optional[UInt32](_u32(1))
    assert_equal(cfg.normalised().cold_per_window.value(), _u32(1))
    cfg.cold_per_window = Optional[UInt32](_u32(2))
    assert_equal(cfg.normalised().cold_per_window.value(), _u32(2))
    cfg.cold_per_window = Optional[UInt32](UInt32.MAX)
    assert_equal(cfg.normalised().cold_per_window.value(), UInt32.MAX)


def test_normalised_upper_bounds() raises:
    # Catches: a cap applied to the wrong field, off by one at the bound, or
    # a value within the bound changed: file share and CPU slack and pack
    # limit at 1000, score balance at 4, key share at 100.
    var cfg = LoadConfig()
    cfg.file_share_permille = 1000
    cfg.s_cpu_permille = 1000
    cfg.pack_limit_permille = 1000
    cfg.score_balance = 4
    cfg.key_share_percent = 100
    var at = cfg.normalised()
    assert_equal(at.file_share_permille, _u32(1000))
    assert_equal(at.s_cpu_permille, _u32(1000))
    assert_equal(at.pack_limit_permille, _u32(1000))
    assert_equal(at.score_balance, _u32(4))
    assert_equal(at.key_share_percent, _u32(100))
    cfg.file_share_permille = 1001
    cfg.s_cpu_permille = 1001
    cfg.pack_limit_permille = 1001
    cfg.score_balance = 5
    cfg.key_share_percent = 101
    var over = cfg.normalised()
    assert_equal(over.file_share_permille, _u32(1000))
    assert_equal(over.s_cpu_permille, _u32(1000))
    assert_equal(over.pack_limit_permille, _u32(1000))
    assert_equal(over.score_balance, _u32(4))
    assert_equal(over.key_share_percent, _u32(100))
    cfg.file_share_permille = 999
    cfg.s_cpu_permille = 999
    cfg.pack_limit_permille = 999
    cfg.score_balance = 3
    cfg.key_share_percent = 99
    var under = cfg.normalised()
    assert_equal(under.file_share_permille, _u32(999))
    assert_equal(under.s_cpu_permille, _u32(999))
    assert_equal(under.pack_limit_permille, _u32(999))
    assert_equal(under.score_balance, _u32(3))
    assert_equal(under.key_share_percent, _u32(99))


def test_normalised_leaves_the_other_fields_alone() raises:
    # Catches: `normalised` resetting or changing a field it does not clamp:
    # the mode, the memory slack, the switches, the guard, the expected life
    # and the slack tolerance.
    var cfg = LoadConfig()
    cfg.mode = PlacementLoad.Off
    cfg.s_mem_permille = 5_000
    cfg.profile = False
    cfg.profile_memory = False
    cfg.flat_memory_slack_permille = Optional[UInt32](_u32(7_000))
    cfg.expected_life_delta_minutes = Optional[UInt32](_u32(99))
    cfg.score_slack_tol_ppm = 123_456_789
    var n = cfg.normalised()
    assert_true(n == cfg)
    assert_true(n.mode == PlacementLoad.Off)
    assert_equal(n.s_mem_permille, _u32(5_000))
    assert_false(n.profile)
    assert_false(n.profile_memory)
    assert_equal(n.flat_memory_slack_permille.value(), _u32(7_000))
    assert_equal(n.expected_life_delta_minutes.value(), _u32(99))
    assert_equal(n.score_slack_tol_ppm, _u64(123_456_789))
    cfg.flat_memory_slack_permille = None
    cfg.expected_life_delta_minutes = None
    n = cfg.normalised()
    assert_false(Bool(n.flat_memory_slack_permille))
    assert_false(Bool(n.expected_life_delta_minutes))


def test_apply_flag_every_arm_with_each_dash_count() raises:
    # Catches: an arm that reads the wrong field, a flag accepted only with
    # its dashes or only without, and a count of dashes that matters.
    var cfg = LoadConfig()
    assert_true(_accepts(cfg, "placement-score-balance", "2"))
    assert_equal(cfg.score_balance, _u32(2))
    assert_true(_accepts(cfg, "-placement-score-balance", "4"))
    assert_equal(cfg.score_balance, _u32(4))
    assert_true(_accepts(cfg, "--placement-score-balance", "0"))
    assert_equal(cfg.score_balance, _u32(0))
    assert_true(_accepts(cfg, "---placement-score-balance", "1"))
    assert_equal(cfg.score_balance, _u32(1))
    assert_true(_accepts(cfg, "placement-score-slack-tol-ppm", "7"))
    assert_equal(cfg.score_slack_tol_ppm, _u64(7))
    assert_true(_accepts(cfg, "-placement-score-slack-tol-ppm", "0"))
    assert_equal(cfg.score_slack_tol_ppm, _u64(0))
    assert_true(_accepts(cfg, "--placement-score-slack-tol-ppm", "18446744073709551615"))
    assert_equal(cfg.score_slack_tol_ppm, UInt64.MAX)
    assert_true(_accepts(cfg, "-placement-cpu-slack", "10"))
    assert_equal(cfg.s_cpu_permille, _u32(10))
    assert_true(_accepts(cfg, "--placement-pack-limit", "10"))
    assert_equal(cfg.pack_limit_permille, _u32(10))
    assert_true(_accepts(cfg, "-placement-pack-limit", "20"))
    assert_equal(cfg.pack_limit_permille, _u32(20))
    assert_true(_accepts(cfg, "-placement-key-share", "30"))
    assert_equal(cfg.key_share_percent, _u32(30))
    assert_true(_accepts(cfg, "--placement-key-share", "0"))
    assert_equal(cfg.key_share_percent, _u32(0))
    assert_true(_accepts(cfg, "--placement-key-share", "0%"))
    assert_equal(cfg.key_share_percent, _u32(0))
    assert_true(_accepts(cfg, "--placement-key-share", "100%"))
    assert_equal(cfg.key_share_percent, _u32(100))
    # An arm sets only its own field.
    assert_equal(cfg.score_balance, _u32(1))
    assert_equal(cfg.s_cpu_permille, _u32(10))
    assert_equal(cfg.pack_limit_permille, _u32(20))


def test_apply_flag_unknown_flags() raises:
    # Catches: an unknown flag accepted, a prefix or suffix of a known flag
    # accepted, an unknown flag reported as invalid, the flag text altered
    # (the dashes stripped in the error), or the settings changed.
    var cfg = LoadConfig()
    var before = cfg
    var names = List[String]()
    names.append("")
    names.append("--")
    names.append("placement")
    names.append("--placement-")
    names.append("--placement-score")
    names.append("--placement-score-balanced")
    names.append("--Placement-Score-Balance")
    names.append("--placement-score-balance ")
    names.append(" --placement-score-balance")
    names.append("--placement_score_balance")
    names.append("x--placement-score-balance")
    names.append("--placement-s-cpu")
    for i in range(len(names)):
        var err = _try_flag(cfg, names[i], "1")
        assert_true(Bool(err))
        assert_true(err.value().is_unknown())
        assert_equal(err.value().flag, names[i])
        assert_true(err.value() == FlagError.Unknown(names[i]))
        assert_equal(String(err.value()), "unknown placement flag " + names[i])
        assert_true(cfg == before)


def test_apply_flag_integer_syntax() raises:
    # Catches: a number syntax other than Rust's `str::parse`: an optional
    # single leading plus, then ASCII digits only, no spaces, signs after
    # the first character, separators or radix prefixes; a plus accepted
    # where Rust refuses it, or refused where Rust takes it.
    var cfg = LoadConfig()
    assert_true(_accepts(cfg, "--placement-score-balance", "+3"))
    assert_equal(cfg.score_balance, _u32(3))
    assert_true(_accepts(cfg, "--placement-score-balance", "0003"))
    assert_equal(cfg.score_balance, _u32(3))
    assert_true(_accepts(cfg, "--placement-score-balance", "+0"))
    assert_equal(cfg.score_balance, _u32(0))
    assert_true(_accepts(cfg, "--placement-score-balance", "00000000000000000000000000004"))
    assert_equal(cfg.score_balance, _u32(4))
    assert_true(_accepts(cfg, "--placement-score-slack-tol-ppm", "+9"))
    assert_equal(cfg.score_slack_tol_ppm, _u64(9))
    assert_true(_accepts(cfg, "--placement-key-share", "+40%"))
    assert_equal(cfg.key_share_percent, _u32(40))
    var bad = List[String]()
    bad.append("")
    bad.append("+")
    bad.append("-")
    bad.append("++1")
    bad.append("+-1")
    bad.append("-+1")
    bad.append("--1")
    bad.append("-0")
    bad.append("1+")
    bad.append("1-")
    bad.append(" 1")
    bad.append("1 ")
    bad.append("1 2")
    bad.append("\t1")
    bad.append("1\n")
    bad.append("1_0")
    bad.append("1,0")
    bad.append("1.0")
    bad.append(".5")
    bad.append("0x1")
    bad.append("1e1")
    bad.append("one")
    bad.append("1a")
    bad.append("a1")
    bad.append("1%")
    bad.append("٣")
    for i in range(len(bad)):
        assert_true(_refuses(cfg, "--placement-score-balance", bad[i]))
        assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", bad[i]))
        assert_true(_refuses(cfg, "--placement-cpu-slack", bad[i]))
        assert_true(_refuses(cfg, "--placement-pack-limit", bad[i]))


def test_apply_flag_integer_overflow() raises:
    # Catches: a value past the width of its field wrapped or clamped
    # instead of refused: 32 bits for the balance, the CPU slack, the pack
    # limit and the key share; 64 bits for the slack tolerance.
    var cfg = LoadConfig()
    assert_true(_refuses(cfg, "--placement-score-balance", "4294967296"))
    assert_true(_refuses(cfg, "--placement-score-balance", "4294967295"))
    assert_true(_refuses(cfg, "--placement-score-balance", "99999999999999999999999"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "4294967296"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "4294967297"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "4294967296"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "4294967295"))
    assert_true(_refuses(cfg, "--placement-key-share", "4294967296"))
    assert_true(_refuses(cfg, "--placement-key-share", "4294967296%"))
    assert_true(_refuses(cfg, "--placement-key-share", "4294967295"))
    assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", "18446744073709551616"))
    assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", "99999999999999999999999"))
    assert_true(_accepts(cfg, "--placement-score-slack-tol-ppm", "18446744073709551615"))
    assert_equal(cfg.score_slack_tol_ppm, UInt64.MAX)
    assert_true(_accepts(cfg, "--placement-score-slack-tol-ppm", "4294967296"))
    assert_equal(cfg.score_slack_tol_ppm, _u64(4_294_967_296))


def test_apply_flag_range_bounds() raises:
    # Catches: a range bound off by one on either side, in each flag: the
    # balance 0 to 4, the CPU slack 0 to 1000, the pack limit 0 to 1000 and
    # the key share 0 to 100.
    var cfg = LoadConfig()
    assert_true(_accepts(cfg, "--placement-score-balance", "4"))
    assert_true(_refuses(cfg, "--placement-score-balance", "5"))
    assert_true(_accepts(cfg, "--placement-cpu-slack", "1000"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "1001"))
    assert_true(_accepts(cfg, "--placement-pack-limit", "1000"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "1001"))
    assert_true(_accepts(cfg, "--placement-key-share", "100"))
    assert_true(_accepts(cfg, "--placement-key-share", "100%"))
    assert_true(_refuses(cfg, "--placement-key-share", "101"))
    assert_true(_refuses(cfg, "--placement-key-share", "101%"))
    assert_equal(cfg.score_balance, _u32(4))
    assert_equal(cfg.s_cpu_permille, _u32(1000))
    assert_equal(cfg.pack_limit_permille, _u32(1000))
    assert_equal(cfg.key_share_percent, _u32(100))


def test_apply_flag_key_share_percent_suffix() raises:
    # Catches: a `%` accepted on a flag other than the key share, accepted
    # twice, alone, in front or inside the number, or after a space; and the
    # suffix not stripped on the key share.
    var cfg = LoadConfig()
    assert_true(_accepts(cfg, "--placement-key-share", "50%"))
    assert_equal(cfg.key_share_percent, _u32(50))
    assert_true(_accepts(cfg, "--placement-key-share", "51"))
    assert_equal(cfg.key_share_percent, _u32(51))
    assert_true(_refuses(cfg, "--placement-key-share", "%"))
    assert_true(_refuses(cfg, "--placement-key-share", "50%%"))
    assert_true(_refuses(cfg, "--placement-key-share", "%50"))
    assert_true(_refuses(cfg, "--placement-key-share", "5%0"))
    assert_true(_refuses(cfg, "--placement-key-share", "50 %"))
    assert_true(_refuses(cfg, "--placement-key-share", "-5%"))
    assert_true(_refuses(cfg, "--placement-key-share", "+%"))
    assert_true(_refuses(cfg, "--placement-score-balance", "3%"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "3%"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "3%"))
    assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", "3%"))
    assert_equal(cfg.key_share_percent, _u32(51))


def test_a_refused_value_changes_nothing() raises:
    # Catches: a flag that sets its field before it checks the range, and a
    # refusal of one flag touching another field.
    var cfg = LoadConfig()
    cfg.score_balance = 2
    cfg.score_slack_tol_ppm = 77
    cfg.s_cpu_permille = 33
    cfg.pack_limit_permille = 44
    cfg.key_share_percent = 55
    var before = cfg
    assert_true(_refuses(cfg, "--placement-score-balance", "9"))
    assert_true(_refuses(cfg, "--placement-score-slack-tol-ppm", "x"))
    assert_true(_refuses(cfg, "--placement-cpu-slack", "2000"))
    assert_true(_refuses(cfg, "--placement-pack-limit", "2000"))
    assert_true(_refuses(cfg, "--placement-key-share", "200"))
    assert_true(cfg == before)
    assert_equal(cfg.score_balance, _u32(2))
    assert_equal(cfg.score_slack_tol_ppm, _u64(77))
    assert_equal(cfg.s_cpu_permille, _u32(33))
    assert_equal(cfg.pack_limit_permille, _u32(44))
    assert_equal(cfg.key_share_percent, _u32(55))


def test_flag_error_text_by_exact_equality() raises:
    # Catches: an error text that differs from Rust's `Display`, and a value
    # quoted other than as Rust quotes a string: a backslash, a double quote,
    # a newline, a carriage return and a tab escaped, a single quote and
    # other characters left as they are.
    assert_equal(
        String(FlagError.Unknown("--nope")),
        "unknown placement flag --nope",
    )
    assert_equal(String(FlagError.Unknown("")), "unknown placement flag ")
    assert_equal(
        String(FlagError.Invalid("--f", "")), '--f: invalid value ""'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "x")), '--f: invalid value "x"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "a\\b")), '--f: invalid value "a\\\\b"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", 'a"b')), '--f: invalid value "a\\"b"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "a\nb")), '--f: invalid value "a\\nb"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "a\rb")), '--f: invalid value "a\\rb"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "a\tb")), '--f: invalid value "a\\tb"'
    )
    assert_equal(
        String(FlagError.Invalid("--f", "it's")), "--f: invalid value \"it's\""
    )
    # Control characters as Rust's `{:?}` writes them: NUL as `\0`, the rest
    # as `\u{..}` in lowercase hex, one digit or two.
    assert_equal(
        String(FlagError.Invalid("--f", "a" + chr(0) + "b")),
        '--f: invalid value "a\\0b"',
    )
    assert_equal(
        String(FlagError.Invalid("--f", chr(1) + chr(0x1B) + chr(0x7F))),
        '--f: invalid value "\\u{1}\\u{1b}\\u{7f}"',
    )
    assert_equal(
        String(FlagError.Invalid("--f", "\\\"\n\r\t")),
        '--f: invalid value "\\\\\\"\\n\\r\\t"',
    )
    assert_equal(
        String(FlagError.Invalid("--f", "10%")), '--f: invalid value "10%"'
    )


def test_flag_error_fields_and_equality() raises:
    # Catches: `is_unknown` wrong for either kind, a field not readable, and
    # an equality that ignores the kind, the flag or the value.
    var unknown = FlagError.Unknown("--a")
    var invalid = FlagError.Invalid("--a", "1")
    assert_true(unknown.is_unknown())
    assert_false(invalid.is_unknown())
    assert_equal(unknown.flag, "--a")
    assert_equal(invalid.flag, "--a")
    assert_equal(invalid.value, "1")
    assert_true(unknown == FlagError.Unknown("--a"))
    assert_true(invalid == FlagError.Invalid("--a", "1"))
    assert_false(unknown == FlagError.Unknown("--b"))
    assert_false(unknown == invalid)
    assert_false(invalid == unknown)
    assert_false(invalid == FlagError.Invalid("--b", "1"))
    assert_false(invalid == FlagError.Invalid("--a", "2"))
    assert_true(unknown != FlagError.Unknown("--b"))
    assert_false(unknown != FlagError.Unknown("--a"))
    assert_true(unknown != invalid)


def test_window_helpers() raises:
    # Catches: a window of under a millisecond giving a zero divisor, the
    # microseconds not the milliseconds times a thousand, a window index that
    # rounds up or divides by the wrong unit, and a window in nanoseconds
    # truncated wrongly to milliseconds.
    var cfg = LoadConfig()
    assert_equal(cfg.window_usec(), _u64(5_000_000))
    cfg.window_ns = 0
    assert_equal(cfg.window_usec(), _u64(1_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(0)), _u64(0))
    assert_equal(cfg.window_index(FarmTime.from_millis(12_345)), _u64(12_345))
    cfg.window_ns = 999_999
    assert_equal(cfg.window_usec(), _u64(1_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(7)), _u64(7))
    cfg.window_ns = 1_999_999
    assert_equal(cfg.window_usec(), _u64(1_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(7)), _u64(7))
    cfg.window_ns = 2_000_000
    assert_equal(cfg.window_usec(), _u64(2_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(7)), _u64(3))
    cfg.window_ns = 5_000_000_000
    assert_equal(cfg.window_index(FarmTime.from_millis(0)), _u64(0))
    assert_equal(cfg.window_index(FarmTime.from_millis(9_999)), _u64(1))
    assert_equal(cfg.window_index(FarmTime.from_millis(10_000)), _u64(2))
    assert_equal(cfg.window_index(FarmTime.from_millis(UInt64.MAX)), UInt64.MAX // 5_000)
    cfg.window_ns = UInt64.MAX
    assert_equal(cfg.window_usec(), _u64(18_446_744_073_709_000))
    assert_equal(cfg.window_index(FarmTime.from_millis(18_446_744_073_709)), _u64(1))
    assert_equal(cfg.window_index(FarmTime.from_millis(18_446_744_073_708)), _u64(0))


def test_cold_cap_rounding_and_clamps() raises:
    # Catches: the default cap rounding down or at the wrong boundary (a
    # core over a multiple of 32 adds one), a cap beyond 32 bits wrapped, a
    # set cap of 0 kept, and a set cap changed by the capacity.
    var cfg = LoadConfig()
    assert_equal(cfg.cold_cap(Resources.new(0, 0)), _u32(1))
    assert_equal(cfg.cold_cap(Resources.new(1, 0)), _u32(1))
    assert_equal(cfg.cold_cap(Resources.new(32_000, 0)), _u32(1))
    assert_equal(cfg.cold_cap(Resources.new(32_001, 0)), _u32(2))
    assert_equal(cfg.cold_cap(Resources.new(63_999, 0)), _u32(2))
    assert_equal(cfg.cold_cap(Resources.new(64_000, 0)), _u32(2))
    assert_equal(cfg.cold_cap(Resources.new(64_001, 0)), _u32(3))
    # The quotient is the largest that fits 32 bits, and one past it.
    assert_equal(cfg.cold_cap(Resources.new(UInt64(4_294_967_295) * 32_000, 0)), UInt32.MAX)
    assert_equal(cfg.cold_cap(Resources.new(UInt64(4_294_967_295) * 32_000 + 1, 0)), UInt32.MAX)
    assert_equal(cfg.cold_cap(Resources.new(UInt64(4_294_967_294) * 32_000 + 1, 0)), UInt32.MAX)
    assert_equal(cfg.cold_cap(Resources.new(UInt64.MAX, 0)), UInt32.MAX)
    var set = cfg
    set.cold_per_window = Optional[UInt32](_u32(0))
    assert_equal(set.cold_cap(Resources.new(88_000, 0)), _u32(1))
    set.cold_per_window = Optional[UInt32](_u32(1))
    assert_equal(set.cold_cap(Resources.new(88_000, 0)), _u32(1))
    set.cold_per_window = Optional[UInt32](_u32(5))
    assert_equal(set.cold_cap(Resources.new(0, 0)), _u32(5))
    assert_equal(set.cold_cap(Resources.new(UInt64.MAX, 0)), _u32(5))
    set.cold_per_window = Optional[UInt32](UInt32.MAX)
    assert_equal(set.cold_cap(Resources.new(0, 0)), UInt32.MAX)


def test_limits_and_floors_at_their_edges() raises:
    # Catches: the CPU slack applied to memory or the memory slack to CPU,
    # a limit that wraps instead of saturating, a floor that truncates, and
    # a floor computed on the wrong permille.
    var cfg = LoadConfig()
    cfg.s_cpu_permille = 1000
    cfg.s_mem_permille = 1000
    var cap = Resources.new(3, 3)
    assert_equal(cfg.cpu_limit(cap), _u64(6))
    assert_equal(cfg.mem_limit(cap), _u64(6))
    cfg.s_cpu_permille = 2
    cfg.s_mem_permille = 0
    # Rounded down: 1002 * 999 / 1000 is 1000.998.
    assert_equal(cfg.cpu_limit(Resources.new(999, 999)), _u64(1000))
    assert_equal(cfg.mem_limit(Resources.new(999, 999)), _u64(999))
    cfg.s_cpu_permille = 0
    cfg.s_mem_permille = 1000
    assert_equal(cfg.cpu_limit(Resources.new(UInt64.MAX, UInt64.MAX)), UInt64.MAX)
    assert_equal(cfg.mem_limit(Resources.new(UInt64.MAX, UInt64.MAX)), UInt64.MAX)
    assert_equal(cfg.mem_limit(Resources.new(0, UInt64.MAX // 2 + 1)), UInt64.MAX)
    assert_equal(cfg.mem_limit(Resources.new(0, UInt64.MAX // 2)), UInt64.MAX - 1)
    cfg.cpu_floor_permille = 500
    assert_equal(cfg.floor_of(0), _u64(0))
    assert_equal(cfg.floor_of(1), _u64(1))
    assert_equal(cfg.floor_of(3), _u64(2))
    assert_equal(cfg.floor_of(4), _u64(2))
    cfg.cpu_floor_permille = 1
    assert_equal(cfg.floor_of(1), _u64(1))
    assert_equal(cfg.floor_of(1000), _u64(1))
    assert_equal(cfg.floor_of(1001), _u64(2))


def test_scale_rounds_down_and_saturates() raises:
    # Catches: `scale` rounding up, wrapping on a product past 64 bits, or
    # not saturating a quotient past 64 bits.
    assert_equal(scale(0, 5, 3), _u64(0))
    assert_equal(scale(10, 3, 2), _u64(15))
    assert_equal(scale(7, 1, 2), _u64(3))
    assert_equal(scale(7, 0, 2), _u64(0))
    assert_equal(scale(1000, 1100, 1000), _u64(1100))
    assert_equal(scale(UInt64.MAX, 1, 1), UInt64.MAX)
    assert_equal(scale(UInt64.MAX, 1, 2), UInt64.MAX // 2)
    assert_equal(scale(UInt64.MAX, 2, 2), UInt64.MAX)
    # The product needs 128 bits and the quotient fits.
    assert_equal(scale(UInt64.MAX, UInt64.MAX, UInt64.MAX), UInt64.MAX)
    assert_equal(scale(UInt64.MAX, 1000, 1001), UInt64(18_428_315_757_951_600_014))
    # The quotient is past 64 bits.
    assert_equal(scale(UInt64.MAX, 2, 1), UInt64.MAX)
    assert_equal(scale(UInt64.MAX, UInt64.MAX, 1), UInt64.MAX)
    assert_equal(scale(UInt64.MAX // 2 + 1, 2, 1), UInt64.MAX)
    assert_equal(scale(UInt64.MAX // 2, 2, 1), UInt64.MAX - 1)


def test_scale_up_rounds_up_and_saturates() raises:
    # Catches: `scale_up` rounding down, rounding up an exact quotient,
    # wrapping on a product past 64 bits, or not saturating a quotient past
    # 64 bits.
    assert_equal(scale_up(0, 5, 3), _u64(0))
    assert_equal(scale_up(7, 1, 2), _u64(4))
    assert_equal(scale_up(8, 1, 2), _u64(4))
    assert_equal(scale_up(10, 3, 2), _u64(15))
    assert_equal(scale_up(1, 1, 1000), _u64(1))
    assert_equal(scale_up(1000, 750, 1000), _u64(750))
    assert_equal(scale_up(7, 0, 2), _u64(0))
    assert_equal(scale_up(UInt64.MAX, 1, 1), UInt64.MAX)
    assert_equal(scale_up(UInt64.MAX, 1, 2), UInt64.MAX // 2 + 1)
    assert_equal(scale_up(UInt64.MAX, UInt64.MAX, UInt64.MAX), UInt64.MAX)
    # The quotient is past 64 bits.
    assert_equal(scale_up(UInt64.MAX, 1001, 1000), UInt64.MAX)
    assert_equal(scale_up(UInt64.MAX, 2, 1), UInt64.MAX)
    assert_equal(scale_up(UInt64.MAX, UInt64.MAX, 1), UInt64.MAX)
    assert_equal(scale_up(UInt64.MAX // 2, 2, 1), UInt64.MAX - 1)
    assert_equal(scale_up(UInt64.MAX // 2 + 1, 2, 1), UInt64.MAX)


def test_load_config_equality_in_each_field() raises:
    # Catches: an equality that ignores one field: each of the sixteen is
    # changed alone and must make the settings unequal.
    var base = LoadConfig()
    assert_true(base == LoadConfig())
    assert_false(base != LoadConfig())
    var a = base
    a.mode = PlacementLoad.Off
    assert_false(a == base)
    var b = base
    b.window_ns = 5_000_000_001
    assert_false(b == base)
    var c = base
    c.cpu_floor_permille = 999
    assert_false(c == base)
    var d = base
    d.s_cpu_permille = 101
    assert_false(d == base)
    var e = base
    e.s_mem_permille = 1
    assert_false(e == base)
    var f = base
    f.cold_per_window = Optional[UInt32](_u32(1))
    assert_false(f == base)
    var g = base
    g.file_share_permille = 251
    assert_false(g == base)
    var h = base
    h.profile = False
    assert_false(h == base)
    var i = base
    i.profile_memory = False
    assert_false(i == base)
    var j = base
    j.profile_floor_permille = 751
    assert_false(j == base)
    var k = base
    k.flat_memory_slack_permille = Optional[UInt32](_u32(1))
    assert_false(k == base)
    var k2 = base
    k2.flat_memory_slack_permille = None
    assert_false(k2 == base)
    var l = base
    l.expected_life_delta_minutes = Optional[UInt32](_u32(3))
    assert_false(l == base)
    var l2 = base
    l2.expected_life_delta_minutes = None
    assert_false(l2 == base)
    var m = base
    m.score_balance = 2
    assert_false(m == base)
    var n = base
    n.score_slack_tol_ppm = 10_001
    assert_false(n == base)
    var o = base
    o.key_share_percent = 26
    assert_false(o == base)
    var p = base
    p.pack_limit_permille = 501
    assert_false(p == base)
    assert_true(p != base)
    var q = base
    q.cold_per_window = Optional[UInt32](_u32(1))
    var r = base
    r.cold_per_window = Optional[UInt32](_u32(2))
    assert_false(q == r)


def main() raises:
    test_settings_are_brought_into_range()
    test_the_profile_floor_stays_between_a_half_and_the_flat_floor()
    test_the_cold_cap_is_one_per_32_cores_rounded_up()
    test_the_defaults_place_by_load_with_the_guard_and_expected_life_on()
    test_limits_floor_and_window_arithmetic()
    test_the_score_flags_parse_into_their_fields()
    test_the_pack_limit_flag_parses_in_thousandths()
    test_every_default_field()
    test_the_constants()
    test_placement_load_equality()
    test_normalised_window_bound()
    test_normalised_floor_bounds()
    test_normalised_profile_floor_bounds()
    test_normalised_cold_per_window()
    test_normalised_upper_bounds()
    test_normalised_leaves_the_other_fields_alone()
    test_apply_flag_every_arm_with_each_dash_count()
    test_apply_flag_unknown_flags()
    test_apply_flag_integer_syntax()
    test_apply_flag_integer_overflow()
    test_apply_flag_range_bounds()
    test_apply_flag_key_share_percent_suffix()
    test_a_refused_value_changes_nothing()
    test_flag_error_text_by_exact_equality()
    test_flag_error_fields_and_equality()
    test_window_helpers()
    test_cold_cap_rounding_and_clamps()
    test_limits_and_floors_at_their_edges()
    test_scale_rounds_down_and_saturates()
    test_scale_up_rounds_up_and_saturates()
    test_load_config_equality_in_each_field()
    print("test_admission_config: PASS")
