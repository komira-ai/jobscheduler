# =============================================================================
# test_config.mojo: the settings of a provider: every default is the safe one,
# and a setting outside its bounds is refused with the sentence of its rule.
#
# The port of an_ssh_key_name_is_one_to_sixty_four_printable_characters
# (crates/js-provider-lambdalabs/tests/offline/config.rs) and of the config
# tests of tests/offline/host_prep.rs (the_scratch_size_is_bounded,
# a_region_list_is_region_codes, a_configuration_error_names_its_rule). The
# builders of the Rust `ElasticConfig` take `self` and return it; here each
# builder returns a changed copy and leaves the receiver as it was.
# `max_machines` is an `Int` that must be above 0 (the Rust type is
# `NonZeroUsize`), so 0 is refused as `ConfigError.MAX_MACHINES`. The Rust
# default-launch-interval test goes through the provider and is in
# test_acquire_gates.mojo; the Rust clock tests test komira's clocks.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import SchedulerId

from js_provider_lambdalabs.config import (
    DEFAULT_SCRATCH_GIB,
    MAX_SCRATCH_GIB,
    MIN_SCRATCH_GIB,
    ConfigError,
    ElasticConfig,
    Mode,
)


def _scheduler() raises -> SchedulerId:
    return SchedulerId.new("s")


def _made(key: String, max_machines: Int) raises -> Optional[ConfigError]:
    """The error `ElasticConfig.new` raises for `key`, none when it accepts
    it."""
    var scheduler = _scheduler()
    try:
        _ = ElasticConfig.new(scheduler^, key, max_machines)
    except e:
        return Optional[ConfigError](e^)
    return None


def _config(max_machines: Int = 1) raises -> ElasticConfig:
    return ElasticConfig.new(_scheduler(), "k", max_machines)


def _scratch(config: ElasticConfig, gib: UInt32) -> Optional[ConfigError]:
    """The error of `config.scratch_gib(gib)`, none when it is accepted."""
    try:
        _ = config.scratch_gib(gib)
    except e:
        return Optional[ConfigError](e^)
    return None


def _regions(config: ElasticConfig, codes: List[String]) -> Optional[ConfigError]:
    """The error of `config.regions(codes)`, none when it is accepted."""
    try:
        _ = config.regions(codes)
    except e:
        return Optional[ConfigError](e^)
    return None


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_an_ssh_key_name_is_one_to_sixty_four_printable_characters() raises:
    """A key name of 1 and of 64 printable ASCII bytes is accepted; an empty
    one, one with a space, a tab or a non-ASCII letter, and one of 65 bytes are
    `ConfigError.SSH_KEY`, whose sentence names the ssh key."""
    assert_false(Bool(_made("k", 1)))
    assert_false(Bool(_made(_repeat("k", 64), 1)))
    var bad: List[String] = ["", "two words", "tab\t", "é"]
    for key in bad:
        var err = _made(key, 1)
        assert_true(Bool(err), key)
        assert_equal(err.value().kind, ConfigError.SSH_KEY)
    var long = _made(_repeat("k", 65), 1)
    assert_true(Bool(long))
    assert_equal(long.value().kind, ConfigError.SSH_KEY)
    assert_true(String(ConfigError.SshKey()).find("ssh key").or_else(-1) >= 0)


def test_the_scratch_size_is_bounded() raises:
    """10, 200 and 4096 GiB are accepted and the config keeps the size; 0, 9,
    4097 and `UInt32.MAX` are `ScratchSize` of the size asked for."""
    var config = _config(5)
    assert_equal(MIN_SCRATCH_GIB, 10)
    assert_equal(DEFAULT_SCRATCH_GIB, 200)
    assert_equal(MAX_SCRATCH_GIB, 4096)
    var good: List[UInt32] = [MIN_SCRATCH_GIB, 200, MAX_SCRATCH_GIB]
    for gib in good:
        assert_false(Bool(_scratch(config, gib)), String(gib))
        assert_equal(config.scratch_gib(gib).scratch_size_gib, gib)
    var bad: List[UInt32] = [0, MIN_SCRATCH_GIB - 1, MAX_SCRATCH_GIB + 1, UInt32.MAX]
    for gib in bad:
        var err = _scratch(config, gib)
        assert_true(Bool(err), String(gib))
        assert_equal(err.value().kind, ConfigError.SCRATCH_SIZE)
        assert_true(err.value() == ConfigError.ScratchSize(gib), String(gib))


def test_a_region_list_is_region_codes() raises:
    """A list of `us-west-1` and `region-a` is accepted and kept in order; an
    empty list, an empty code, upper case, a space, an underscore and a code
    of 65 bytes are `Region`; a code of 64 bytes passes."""
    var config = _config(5)
    var good: List[String] = ["us-west-1", "region-a"]
    assert_false(Bool(_regions(config, good)))
    var kept = config.regions(good).region_codes.copy()
    assert_true(Bool(kept))
    assert_equal(len(kept.value()), 2)
    assert_equal(kept.value()[0], "us-west-1")
    assert_equal(kept.value()[1], "region-a")
    assert_false(Bool(_regions(config, [_repeat("r", 64)])))
    var cases = List[List[String]]()
    cases.append(List[String]())
    cases.append(["".copy()])
    cases.append(["US-West"])
    cases.append(["a b"])
    cases.append(["ok", "bad_one"])
    cases.append([_repeat("r", 65)])
    for codes in cases:
        var err = _regions(config, codes)
        assert_true(Bool(err), String(len(codes)))
        assert_true(err.value() == ConfigError.Region())
    assert_false(Bool(config.region_codes))


def test_a_configuration_error_names_its_rule() raises:
    """The sentences of the three rules, by exact text, and the one of the
    machine cap, which names `max_machines`."""
    assert_equal(String(ConfigError.ScratchSize(3)), "the scratch size must be 10 to 4096 GiB, not 3")
    assert_equal(String(ConfigError.Region()), "a region is 1 to 64 lower case letters, digits or '-'")
    assert_equal(String(ConfigError.SshKey()), "the ssh key name must be 1 to 64 printable ASCII characters")
    assert_true(String(ConfigError.MaxMachines()).find("max_machines").or_else(-1) >= 0)


def test_a_new_configuration_is_disabled_in_dry_run_with_the_safe_defaults() raises:
    """A new configuration is disabled and in dry run, with a 200 GiB scratch
    file system, one launch per 12 s, a 600 s hold on a launch with no answer
    and no region limit; it carries the ssh key it was given and its cap."""
    var config = _config(7)
    assert_false(config.enabled)
    assert_true(config.mode == Mode.DryRun)
    assert_equal(config.scratch_size_gib, 200)
    assert_equal(config.interval_ms, 12000)
    assert_equal(config.hold_ms, 600000)
    assert_false(Bool(config.region_codes))
    assert_equal(config.max_machines, 7)
    assert_equal(config.ssh_key.value(), "k")
    assert_equal(config.scheduler.as_str(), "s")
    var account = ElasticConfig.with_account_key(_scheduler(), 2)
    assert_false(Bool(account.ssh_key))
    assert_false(account.enabled)
    assert_true(account.mode == Mode.DryRun)
    assert_equal(account.max_machines, 2)
    assert_equal(account.scratch_size_gib, 200)


def test_a_builder_returns_a_changed_copy() raises:
    """`enable`, `live`, `launch_interval_ms` and `unknown_hold_ms` each give
    a changed copy and leave the configuration they were called on as it was."""
    var original = _config(3)
    var enabled = original.enable()
    assert_true(enabled.enabled)
    assert_false(original.enabled)
    var live = enabled.live()
    assert_true(live.mode == Mode.Live)
    assert_true(live.enabled)
    assert_true(enabled.mode == Mode.DryRun)
    var timed = live.launch_interval_ms(UInt64(5000)).unknown_hold_ms(UInt64(90000))
    assert_equal(timed.interval_ms, 5000)
    assert_equal(timed.hold_ms, 90000)
    assert_equal(live.interval_ms, 12000)
    assert_equal(live.hold_ms, 600000)
    assert_true(timed.enabled and timed.mode == Mode.Live)


def test_zero_machines_is_refused() raises:
    """A cap of 0 machines is `MAX_MACHINES`, for a named key; 1 is accepted."""
    var err = _made("k", 0)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ConfigError.MAX_MACHINES)
    assert_true(err.value() == ConfigError.MaxMachines())
    assert_false(Bool(_made("k", 1)))
    var negative = _made("k", -1)
    assert_true(Bool(negative))
    assert_equal(negative.value().kind, ConfigError.MAX_MACHINES)


def main() raises:
    test_an_ssh_key_name_is_one_to_sixty_four_printable_characters()
    test_the_scratch_size_is_bounded()
    test_a_region_list_is_region_codes()
    test_a_configuration_error_names_its_rule()
    test_a_new_configuration_is_disabled_in_dry_run_with_the_safe_defaults()
    test_a_builder_returns_a_changed_copy()
    test_zero_machines_is_refused()
    print("test_config: PASS")
