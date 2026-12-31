# =============================================================================
# test_config.mojo: the configuration file of js-watch.
#
# The port of the configuration cases of crates/js-watch/tests/cli.rs:
# `the_timing_keys_default_and_refuse_zero`, `a_bad_file_is_refused_by_name`
# and `a_configuration_error_names_the_key_and_the_type_and_never_the_value`,
# with the table and type rules of section 4.1 of the port plan, which the
# Rust program gets from `serde` and `toml`. Files are made in the run's
# scratch directory.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_watch import Config, ConfigError

comptime _HOOK: String = "https://hook.example.org/x"
comptime _SECOND: UInt64 = 1_000_000_000


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/watch_config_" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _file(dir: String, name: String, text: String, mode: Int) raises -> String:
    """A file `name` in `dir` holding `text`, with exactly `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(text.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _replace_first(text: String, old: String, new: String) raises -> String:
    var at = text.find(old).or_else(-1)
    if at < 0:
        raise Error(String(old, " not found"))
    return String(text[byte=0:at], new, text[byte = at + old.byte_length() : text.byte_length()])


def _config(dir: String, hook: String, extra: String) raises -> String:
    """The configuration of `sched-one` with unreachable cloud and status
    addresses, `extra` lines after `status_url`, and `hook` as the webhook."""
    var key = _file(dir, "key", "fixture-key\n", 0o600)
    var token = _file(dir, "token", "hook-token\n", 0o600)
    var text = String(
        'scheduler_id = "sched-one"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n',
        extra,
        '\n[lambda]\napi_key_file = "',
        key,
        '"\napi_url = "http://127.0.0.1:2"\n\n[alerts]\nwebhook_url = "',
        hook,
        '"\nwebhook_token_file = "',
        token,
        '"\n',
    )
    return _file(dir, "watch.toml", text, 0o600)


def _load_error(path: String) raises -> ConfigError:
    """The error `Config.load` refuses the file at `path` with."""
    try:
        _ = Config.load(path)
    except e:
        return e^
    raise Error(String(path, ": the file was accepted"))


def _said(path: String) raises -> String:
    return String(_load_error(path))


def test_the_timing_keys_default_and_refuse_zero() raises:
    var dir = _dir("timing")
    var plain = Config.load(_config(dir, _HOOK, ""))
    var settings = plain.settings()
    assert_equal(plain.interval_ns(), 60 * _SECOND)
    assert_equal(settings.stale_after_ns, 300 * _SECOND)
    assert_equal(settings.confirm_ticks, 2)
    assert_equal(settings.sweep_every_ns, 1800 * _SECOND)
    assert_equal(settings.repeat_after_ns, 3600 * _SECOND)
    var extra = String(
        "interval_secs = 5\nstale_after_secs = 6\nconfirm_ticks = 3\nsweep_every_secs = 7\nrepeat_after_secs = 8"
    )
    var set = Config.load(_config(dir, _HOOK, extra))
    assert_equal(set.interval_ns(), 5 * _SECOND)
    assert_equal(set.settings().stale_after_ns, 6 * _SECOND)
    assert_equal(set.settings().confirm_ticks, 3)
    assert_equal(set.settings().sweep_every_ns, 7 * _SECOND)
    assert_equal(set.settings().repeat_after_ns, 8 * _SECOND)
    var keys: List[String] = [
        "interval_secs",
        "stale_after_secs",
        "confirm_ticks",
        "sweep_every_secs",
        "repeat_after_secs",
    ]
    for i in range(len(keys)):
        var error = _load_error(_config(dir, _HOOK, String(keys[i], " = 0")))
        assert_equal(error.kind, ConfigError.ZERO)
        assert_equal(String(error), String(keys[i], " must be at least 1"))


def test_the_first_zero_in_the_order_of_the_keys_is_the_one_named() raises:
    var dir = _dir("zero_order")
    var extra = String("repeat_after_secs = 0\nsweep_every_secs = 0\nconfirm_ticks = 0\nstale_after_secs = 0\ninterval_secs = 0")
    assert_equal(_said(_config(dir, _HOOK, extra)), "interval_secs must be at least 1")
    var later = String("repeat_after_secs = 0\nsweep_every_secs = 0\nconfirm_ticks = 0")
    assert_equal(_said(_config(dir, _HOOK, later)), "confirm_ticks must be at least 1")


def test_a_bad_file_is_refused_by_name() raises:
    var dir = _dir("file")
    var none = dir + "/none.toml"
    var missing = _load_error(none)
    assert_equal(missing.kind, ConfigError.READ)
    assert_true(String(missing).startswith(none + ": cannot be read: "), String(missing))

    var typo = _config(dir, _HOOK, "stale_after_sec = 1")
    var refused = _load_error(typo)
    assert_equal(refused.kind, ConfigError.SYNTAX)
    assert_true("stale_after_sec" in String(refused), String(refused))

    var bare = _file(
        dir,
        "bare.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n[alerts]\nwebhook_url = "https://h.example.org"\n',
        0o600,
    )
    var nourl = _file(
        dir,
        "nourl.toml",
        'scheduler_id = "s"\ncloud = "lambda"\n[alerts]\nwebhook_url = "https://h.example.org"\n',
        0o600,
    )
    var absent = _said(nourl)
    assert_true("missing field `status_url`" in absent, absent)
    var config = Config.load(bare)
    var no_table = String()
    var kind = -1
    try:
        _ = config.lambda_table()
    except e:
        no_table = String(e)
        kind = e.kind
    assert_equal(kind, ConfigError.NO_LAMBDA)
    assert_equal(no_table, "[lambda] is required")


def test_a_key_the_file_does_not_know_is_named_with_its_line_and_the_keys_it_knows() raises:
    var dir = _dir("unknown")
    var said = _said(_config(dir, _HOOK, "stale_after_sec = 1"))
    var head = String(dir, "/watch.toml: line 4: unknown field `stale_after_sec`, expected one of ")
    assert_true(said.startswith(head), said)
    var known = String(
        "`scheduler_id`, `cloud`, `status_url`, `interval_secs`, `stale_after_secs`, `confirm_ticks`, `sweep_every_secs`, `repeat_after_secs`, `lambda`, `alerts`"
    )
    assert_equal(said, head + known)


def test_the_two_tables_refuse_a_key_they_do_not_know_and_a_key_they_need() raises:
    var dir = _dir("tables")
    var good = _config(dir, _HOOK, "")
    var text = String()
    with open(good, "r") as f:
        text = f.read()
    var lambda_typo = _file(dir, "l1.toml", _replace_first(text, "api_url", "api_urll"), 0o600)
    var said = _said(lambda_typo)
    assert_equal(
        said,
        String(
            lambda_typo,
            ": line 7: unknown field `api_urll`, expected `api_key_file` or `api_url`",
        ),
    )
    var alerts_typo = _file(dir, "a1.toml", _replace_first(text, "webhook_token_file", "webhook_token"), 0o600)
    said = _said(alerts_typo)
    assert_equal(
        said,
        String(
            alerts_typo,
            ": line 11: unknown field `webhook_token`, expected `webhook_url` or `webhook_token_file`",
        ),
    )
    var no_key = _file(dir, "l2.toml", _replace_first(text, "api_key_file", "api_file"), 0o600)
    assert_true("unknown field `api_file`" in _said(no_key))
    var no_alerts = _file(
        dir,
        "a2.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n',
        0o600,
    )
    assert_true("missing field `alerts`" in _said(no_alerts))
    var no_hook = _file(
        dir,
        "a3.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n[alerts]\n',
        0o600,
    )
    assert_true("missing field `webhook_url`" in _said(no_hook))


def test_the_tables_hold_the_values_the_file_gives() raises:
    var dir = _dir("values")
    var config = Config.load(_config(dir, _HOOK, ""))
    assert_equal(config.scheduler_id, "sched-one")
    assert_equal(config.cloud, "lambda")
    assert_equal(config.status_url, "http://127.0.0.1:1")
    var table = config.lambda_table()
    assert_equal(table.api_key_file, dir + "/key")
    assert_equal(table.api_url.value(), "http://127.0.0.1:2")
    assert_equal(config.alerts.webhook_url, _HOOK)
    assert_equal(config.alerts.webhook_token_file.value(), dir + "/token")
    var bare = _file(
        dir,
        "bare.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "u"\n[lambda]\napi_key_file = "k"\n[alerts]\nwebhook_url = "w"\n',
        0o600,
    )
    var minimal = Config.load(bare)
    assert_false(minimal.lambda_table().api_url)
    assert_false(minimal.alerts.webhook_token_file)


def test_a_cloud_other_than_lambda_is_refused() raises:
    var dir = _dir("cloud")
    var good = _config(dir, _HOOK, "")
    var text = String()
    with open(good, "r") as f:
        text = f.read()
    var words: List[String] = ["Lambda", "nowhere", ""]
    for i in range(len(words)):
        var file = _file(dir, "c.toml", _replace_first(text, 'cloud = "lambda"', String('cloud = "', words[i], '"')), 0o600)
        var error = _load_error(file)
        assert_equal(error.kind, ConfigError.SYNTAX)
        assert_equal(
            String(error),
            String(file, ': line 2: "cloud" has a wrong type or form, expected `lambda`'),
        )


def test_a_configuration_error_names_the_key_and_the_type_and_never_the_value() raises:
    var dir = _dir("scrub")
    var wrong = _config(dir, _HOOK, 'interval_secs = "http://SECRET-VALUE"')
    var said = _said(wrong)
    assert_true('"interval_secs" has a wrong type or form' in said, said)
    assert_true("expected u64" in said, said)
    assert_false("SECRET" in said, said)

    var junk = _file(dir, "junk.toml", "scheduler_id = SECRET-VALUE !\n", 0o600)
    said = _said(junk)
    assert_true("line 1" in said, said)
    assert_false("SECRET" in said, said)

    var table = _config(dir, _HOOK, 'lambda = "SECRET-VALUE"')
    said = _said(table)
    assert_false("SECRET" in said, said)


def test_a_number_that_does_not_fit_its_type_is_refused_without_its_value() raises:
    var dir = _dir("numbers")
    var cases: List[String] = [
        "interval_secs = -1",
        "confirm_ticks = 4294967296",
        "stale_after_secs = 1.5",
        "sweep_every_secs = true",
        'repeat_after_secs = "SECRET-VALUE"',
    ]
    var keys: List[String] = [
        "interval_secs",
        "confirm_ticks",
        "stale_after_secs",
        "sweep_every_secs",
        "repeat_after_secs",
    ]
    var types: List[String] = ["u64", "u32", "u64", "u64", "u64"]
    for i in range(len(cases)):
        var file = _config(dir, _HOOK, cases[i])
        var error = _load_error(file)
        assert_equal(error.kind, ConfigError.SYNTAX, cases[i])
        assert_equal(
            String(error),
            String(file, ': line 4: "', keys[i], '" has a wrong type or form, expected ', types[i]),
        )


def main() raises:
    test_the_timing_keys_default_and_refuse_zero()
    test_the_first_zero_in_the_order_of_the_keys_is_the_one_named()
    test_a_bad_file_is_refused_by_name()
    test_a_key_the_file_does_not_know_is_named_with_its_line_and_the_keys_it_knows()
    test_the_two_tables_refuse_a_key_they_do_not_know_and_a_key_they_need()
    test_the_tables_hold_the_values_the_file_gives()
    test_a_cloud_other_than_lambda_is_refused()
    test_a_configuration_error_names_the_key_and_the_type_and_never_the_value()
    test_a_number_that_does_not_fit_its_type_is_refused_without_its_value()
    print("test_config: PASS")
