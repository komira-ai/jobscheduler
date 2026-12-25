# =============================================================================
# test_env.mojo: the one environment check (`check_env`).
#
# The port of crates/js-agent-wire/tests/env.rs. The Rust tests reach the check
# through a job start and a native body, which are not ported yet; here the
# same table of environments runs through `check_env` directly under two
# different field names.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import TextMap
from js_wire.env import check_env
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_ENV, MAX_ENV_KEY_LEN, MAX_ENV_TOTAL_BYTES, MAX_ENV_VALUE_LEN
from js_wire.refusal import INVALID_ENV


def _long(n: Int) -> String:
    return String("a") * n


def _map1(key: String, value: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(key.copy(), value.copy())
    return m^


def _entries(n: Int, value: String) -> TextMap:
    var m = TextMap()
    for i in range(n):
        _ = m.insert(String("V") + String(i), value.copy())
    return m^


def _fault(field: StaticString, env: TextMap) -> Optional[ValidationError]:
    try:
        check_env(field, env)
    except e:
        return Optional[ValidationError](e)
    return None


def _passes(env: TextMap) raises:
    assert_true(not Bool(_fault("env", env)))


def _refused(env: TextMap, rule: Rule) raises:
    var fault = _fault("env", env)
    assert_true(Bool(fault))
    var e = fault.value()
    assert_equal(String(e.field), "env")
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(INVALID_ENV))


def test_an_env_above_the_bounds_is_refused() raises:
    """Every bound of an environment is accepted at its value and refused one
    past it: the count, the name length, the value length and the total of
    names and values (made of entries each within the value bound), and the
    refusal is `invalid-env` naming the field given."""
    _passes(TextMap())
    _passes(_entries(MAX_ENV, "x"))
    _refused(_entries(MAX_ENV + 1, "x"), Rule.TooMany)
    _passes(_map1(_long(MAX_ENV_KEY_LEN), "x"))
    _refused(_map1(_long(MAX_ENV_KEY_LEN + 1), "x"), Rule.TooLong)
    _passes(_map1("A", _long(MAX_ENV_VALUE_LEN)))
    _refused(_map1("A", _long(MAX_ENV_VALUE_LEN + 1)), Rule.TooLong)

    var full = _long(MAX_ENV_VALUE_LEN)
    var per_entry = 2 + MAX_ENV_VALUE_LEN
    var fits = MAX_ENV_TOTAL_BYTES // per_entry
    var used = fits * per_entry
    var at_total = _entries(fits, full)
    _ = at_total.insert("Z", _long(MAX_ENV_TOTAL_BYTES - used - 1))
    _passes(at_total)
    var over_total = _entries(fits, full)
    _ = over_total.insert("Z", _long(MAX_ENV_TOTAL_BYTES - used))
    _refused(over_total, Rule.TooLong)


def test_names_and_values_follow_their_grammar() raises:
    """A NUL in a value, an empty name, a name led by a digit, a name with a
    dash, an equals sign or a non-ASCII character, and a reserved name are
    each refused with their rule; names led by a letter of either case or an
    underscore pass, and so does a value holding what a shell or a flag parser
    reads."""
    _refused(_map1("A", String("x") + chr(0) + "y"), Rule.BadChars)
    _refused(_map1("", "x"), Rule.Empty)
    _refused(_map1("1A", "x"), Rule.BadChars)
    _refused(_map1("A-B", "x"), Rule.BadChars)
    _refused(_map1("A=B", "x"), Rule.BadChars)
    _refused(_map1("A\u00e9", "x"), Rule.BadChars)
    _refused(_map1("LD_PRELOAD", "x"), Rule.Reserved)
    _passes(_map1("_A1", "x"))
    _passes(_map1("a1", "x"))
    _passes(_map1("Z9_", "x"))
    _passes(_map1("A", "-x=y\n$(z)"))


def test_one_table_gets_one_verdict_under_every_field() raises:
    """The same environment is refused with the same rule and code under any
    field name, and the error names the field it was given, so a run's, a
    native body's and a job start's environments share one check."""
    _same_verdict("env")
    _same_verdict("native.env")
    _same_verdict("run.env")
    _same_verdict("x")


def _same_verdict(field: StaticString) raises:
    var fault = _fault(field, _map1("A-B", "x"))
    assert_true(Bool(fault))
    assert_equal(String(fault.value().field), String(field))
    assert_true(fault.value().rule == Rule.BadChars)
    assert_equal(String(fault.value().code), String(INVALID_ENV))
    assert_true(not Bool(_fault(field, _map1("A", "x"))))


def test_a_reserved_env_name_is_refused() raises:
    """The loader's `LD_PRELOAD`, the agent's own `JS_AGENT_TOKEN`, and a name
    under each reserved prefix of `js_types` are refused `invalid-env` as
    reserved."""
    var names: List[String] = [
        "LD_PRELOAD",
        "JS_AGENT_TOKEN",
        "DYLD_X",
        "LD_X",
        "SANDBOX_X",
        "JS_X",
        "__XPC_X",
        "MALLOCX",
        "MallocX",
        "OBJC_X",
        "BASH_FUNC_X",
        "HOME",
    ]
    for name in names:
        _refused(_map1(name, "v"), Rule.Reserved)


def test_the_error_never_holds_a_name_or_a_value() raises:
    """A refusal's text is the field and the rule alone: it repeats neither
    the offending name nor the value."""
    var fault = _fault("env", _map1("SECRET-NAME", "v"))
    assert_equal(String(fault.value()), "env holds a character that is not allowed")
    var nul = _fault("env", _map1("A", String("SECRET") + chr(0)))
    assert_equal(String(nul.value()), "env holds a character that is not allowed")


def main() raises:
    test_an_env_above_the_bounds_is_refused()
    test_names_and_values_follow_their_grammar()
    test_one_table_gets_one_verdict_under_every_field()
    test_a_reserved_env_name_is_refused()
    test_the_error_never_holds_a_name_or_a_value()
    print("test_env: PASS")
