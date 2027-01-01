# =============================================================================
# test_contract_args.mojo: the command line of `js-lease-server update-hook`
# (js_server_update_hook.args).
#
# The ported tests of crates/js-lease-server/tests/update_hook/contract.rs
# (section args.rs): `the_command_line_refusals_say_exactly_what_is_wrong`,
# `a_flag_without_value_twice_or_relative_is_refused`,
# `a_unit_with_a_slash_or_a_leading_dash_is_refused`,
# `the_unit_defaults_when_the_flag_is_absent`,
# `the_healthz_address_is_plain_http_to_the_loopback_only`,
# `a_good_command_line_parses_into_flags_step_artifact_and_params`.
#
# Not ported: `a_flag_word_that_is_not_utf8_is_refused_and_paths_keep_their_bytes`.
# The words of a Mojo command line are `String`s, which are text: there is no
# word that is not UTF-8 to refuse, so that test has nothing to hold here.
#
# Differences from the Rust tests: the errors are one struct with a `kind`
# (`ArgsError.UNKNOWN_STEP`, ...) and the word they carry, and a test compares
# the struct and its text; the healthz address is kept as the text after
# `http://`, which is what a socket address prints as.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from js_server_update_hook.args import (
    DEFAULT_UNIT,
    ArgsError,
    Flags,
    Invocation,
    healthz_address,
)


def _words(text: String) -> List[String]:
    """The words of `text`, split at each space (no word holds one)."""
    var out = List[String]()
    if text.byte_length() == 0:
        return out^
    for word in text.split(" "):
        out.append(String(word))
    return out^


def _refusal(text: String) raises -> ArgsError:
    """The refusal of the command line `text`, which must be refused."""
    try:
        _ = Invocation.parse(_words(text))
    except e:
        return e.copy()
    raise Error("the command line was accepted: " + text)


def _parse(text: String) raises -> Invocation:
    """The invocation of `text`, which must be accepted."""
    try:
        return Invocation.parse(_words(text))
    except e:
        raise Error("refused: " + text + ": " + String(e))


def _check(text: String, expected: ArgsError, words: String) raises:
    """`text` is refused as `expected`, in exactly `words`."""
    var got = _refusal(text)
    assert_true(got == expected, text + ": " + String(got))
    assert_equal(String(got), words, text)


def test_the_command_line_refusals_say_exactly_what_is_wrong() raises:
    """Each refusal of the command line is its kind and its exact words: nothing after the verb, an unknown step, `prepare` without its directory, an extra argument, `--params` last, twice, or absent."""
    _check("", ArgsError.missing_step(), "no step given")
    _check("frob", ArgsError.unknown_step("frob"), 'unknown step "frob"')
    _check(
        "prepare --params p",
        ArgsError.missing_artifact(),
        "prepare needs the staged release directory",
    )
    _check(
        "cutover extra --params p",
        ArgsError.unexpected("extra"),
        'unexpected argument "extra"',
    )
    _check(
        "prepare /a /b --params p",
        ArgsError.unexpected("/b"),
        'unexpected argument "/b"',
    )
    _check(
        "cleanup --params",
        ArgsError.missing_params_file(),
        "--params needs a file",
    )
    _check(
        "cleanup --params a --params b",
        ArgsError.duplicate_params(),
        "--params given twice",
    )
    _check("cleanup", ArgsError.missing_params(), "--params <file> is required")
    _check(
        "--bogus=1 cleanup --params p",
        ArgsError.unknown_flag("--bogus=1"),
        'unknown flag "--bogus=1" before the step',
    )
    _check(
        "--nope cleanup",
        ArgsError.unknown_flag("--nope"),
        'unknown flag "--nope" before the step',
    )
    # The kinds are told apart, not only the words.
    assert_false(ArgsError.missing_step() == ArgsError.missing_params())
    assert_false(ArgsError.unexpected("a") == ArgsError.unexpected("b"))
    assert_true(ArgsError.unexpected("a") != ArgsError.unexpected("b"))


def test_a_word_is_quoted_as_rust_quotes_a_debug_string() raises:
    """A word with a quote, a backslash or a control character is shown escaped, so the line a person reads is one line."""
    assert_equal(
        String(ArgsError.unexpected('a"b\\c')), 'unexpected argument "a\\"b\\\\c"'
    )
    assert_equal(
        String(ArgsError.unexpected("a\nb\tc")), 'unexpected argument "a\\nb\\tc"'
    )


def test_a_flag_without_value_twice_or_relative_is_refused() raises:
    """A flag with no `=value` or an empty one, one given twice, and a path flag that is relative are each refused with their exact words."""
    var no_value = _refusal("--unit= cleanup --params p")
    assert_true(no_value == ArgsError.flag_value("--unit"))
    assert_equal(
        String(no_value), "--unit needs a value, written --unit=<value>"
    )
    # A flag word with no `=` at all.
    assert_true(
        _refusal("--store cleanup --params p") == ArgsError.flag_value("--store")
    )
    var twice = _refusal("--unit=a --unit=b cleanup --params p")
    assert_true(twice == ArgsError.duplicate_flag("--unit"))
    assert_equal(String(twice), "--unit given twice")
    for name in ["--release-link", "--store"]:
        var relative = _refusal(
            String(name) + "=relative/path cleanup --params p"
        )
        assert_equal(
            String(relative), String(name) + " must be an absolute path"
        )
    assert_true(
        _refusal("--release-link=/a --release-link=/b cleanup --params p")
        == ArgsError.duplicate_flag("--release-link")
    )
    assert_true(
        _refusal("--store=/a --store=/b cleanup --params p")
        == ArgsError.duplicate_flag("--store")
    )
    assert_true(
        _refusal(
            "--healthz-url=http://127.0.0.1:1 --healthz-url=http://127.0.0.1:2"
            " cleanup --params p"
        )
        == ArgsError.duplicate_flag("--healthz-url")
    )


def test_a_unit_with_a_slash_or_a_leading_dash_is_refused() raises:
    """`--unit` with a `/` or a leading `-` is refused as a bad unit, with its words, and another name is taken.

    Catches a unit name that `systemctl` would read as an option or a path."""
    for bad in ["a/b", "/etc/x.service", "-x.service", "--now"]:
        var got = _refusal("--unit=" + String(bad) + " cleanup --params p")
        assert_true(got == ArgsError.bad_unit(String(bad)), String(bad))
        assert_equal(
            String(got), "--unit \"" + String(bad) + "\" is not a unit name"
        )
    var ok = _parse("--unit=other.service cleanup --params p")
    assert_equal(ok.flags.unit_or_default(), "other.service")


def test_the_unit_defaults_when_the_flag_is_absent() raises:
    """The unit is the default with no flag and the flag's value with one."""
    assert_equal(Flags().unit_or_default(), DEFAULT_UNIT)
    assert_equal(String(DEFAULT_UNIT), "js-lease-server.service")
    var given = Flags()
    given.unit = Optional[String]("x.service")
    assert_equal(given.unit_or_default(), "x.service")


def test_the_healthz_address_is_plain_http_to_the_loopback_only() raises:
    """`healthz_address` takes `http://127.0.0.1:N` and `http://[::1]:N` and refuses https, another address, port 0, a host name, a suffix and the empty string, each with its words.

    Catches a health check that could be pointed off the machine."""
    assert_equal(healthz_address("http://127.0.0.1:7878"), "127.0.0.1:7878")
    assert_equal(healthz_address("http://127.2.3.4:9"), "127.2.3.4:9")
    assert_equal(healthz_address("http://[::1]:9"), "[::1]:9")
    for bad in [
        "https://127.0.0.1:7878",
        "http://192.0.2.1:7878",
        "http://[2001:db8::1]:7878",
        "http://[::2]:7878",
        "http://[::]:7878",
        "http://0.0.0.0:7878",
        "http://127.0.0.1:0",
        "http://localhost:7878",
        "http://127.0.0.1:7878/",
        "http://127.0.0.1:7878/healthz",
        "http://127.0.0.1",
        "127.0.0.1:7878",
        "",
    ]:
        var said = String()
        var accepted = False
        try:
            _ = healthz_address(String(bad))
            accepted = True
        except e:
            said = String(e)
        assert_false(accepted, "accepted: " + String(bad))
        assert_equal(
            said,
            "--healthz-url \""
            + String(bad)
            + "\" must be http:// and a loopback address and port, such as"
            " http://127.0.0.1:7878",
        )
    var through_flag = _refusal(
        "--healthz-url=https://127.0.0.1:1 verify --params p"
    )
    assert_true(
        through_flag == ArgsError.bad_healthz_url("https://127.0.0.1:1")
    )


def test_a_good_command_line_parses_into_flags_step_artifact_and_params() raises:
    """A full command line parses to its flags, step, artifact and params file, with the artifact on either side of `--params`, and the other steps take none."""
    var full = _parse(
        "--release-link=/opt/link --unit=u.service --store=/etc/store=x"
        " --healthz-url=http://[::1]:80 prepare /opt/releases/2.0.0 --params"
        " /run/p.toml"
    )
    assert_equal(full.flags.release_link.value(), "/opt/link")
    assert_equal(full.flags.unit.value(), "u.service")
    assert_equal(full.flags.store.value(), "/etc/store=x")
    assert_equal(full.flags.healthz.value(), "[::1]:80")
    assert_true(full.step == Step.PREPARE)
    assert_equal(full.artifact.value(), "/opt/releases/2.0.0")
    assert_equal(full.params, "/run/p.toml")

    var params_first = _parse("prepare --params p /art")
    assert_equal(params_first.artifact.value(), "/art")
    assert_false(Bool(params_first.flags.release_link))
    assert_false(Bool(params_first.flags.unit))
    assert_false(Bool(params_first.flags.store))
    assert_false(Bool(params_first.flags.healthz))
    for word in ["cutover", "verify", "rollback", "cleanup"]:
        var got = _parse(String(word) + " --params p")
        assert_equal(String(got.step.name()), String(word))
        assert_false(Bool(got.artifact))


def main() raises:
    test_the_command_line_refusals_say_exactly_what_is_wrong()
    test_a_word_is_quoted_as_rust_quotes_a_debug_string()
    test_a_flag_without_value_twice_or_relative_is_refused()
    test_a_unit_with_a_slash_or_a_leading_dash_is_refused()
    test_the_unit_defaults_when_the_flag_is_absent()
    test_the_healthz_address_is_plain_http_to_the_loopback_only()
    test_a_good_command_line_parses_into_flags_step_artifact_and_params()
    print("test_contract_args: PASS")
