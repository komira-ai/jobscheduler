# =============================================================================
# test_env.mojo: the environment names a bundle and a job may set.
#
# Ports crates/js-bundle/tests/env.rs:
#   names_are_refused_by_the_shared_reserved_list,
#   name_length_is_capped_at_the_shared_limit and
#   bundle_rules_are_refused_by_the_shared_reserved_list,
# and `env_names_are_checked` of crates/js-bundle/tests/vocab.rs.
#
# The reserved list is the one of `js_types.env`; its three lists are private
# there, so they are written out here from the Rust arrays, in the order of the
# Rust file, and held to the shared lengths (a list that grew in `js_types`
# without a row here fails the length checks).
# =============================================================================

from js_types.env import MAX_ENV_NAME_LEN, OWNED_ENV_NAMES_LEN, RESERVED_ENV_PREFIXES_LEN, SHELL_ENV_NAMES_LEN
from std.testing import assert_equal, assert_true

from js_bundle import BundleConfig, ConfigError, Defect, EnvNameError, check_env_name
from js_bundle._testing import edited, parse_text, rep, replaced


def _prefixes() -> List[String]:
    return ["DYLD_", "LD_", "SANDBOX_", "JS_", "__XPC_", "MALLOC", "Malloc", "OBJC_", "BASH_FUNC_"]


def _shell_names() -> List[String]:
    return ["SHELLOPTS", "BASHOPTS", "BASH_ENV", "ENV", "PS4", "PROMPT_COMMAND", "IFS", "CDPATH"]


def _owned_names() -> List[String]:
    return ["HOME", "TMPDIR", "CFFIXED_USER_HOME", "XDG_CACHE_HOME", "CLANG_MODULE_CACHE_PATH", "DEVELOPER_DIR"]


def _refusal(name: String) raises -> Optional[EnvNameError]:
    """The refusal of `check_env_name`, or none when the name is accepted."""
    try:
        check_env_name(name)
    except e:
        return Optional[EnvNameError](e.copy())
    return Optional[EnvNameError](None)


def _is(name: String, want: EnvNameError) raises -> Bool:
    var got = _refusal(name)
    return Bool(got) and got.value() == want


def _accepted(name: String) raises -> Bool:
    return not Bool(_refusal(name))


def test_names_are_refused_by_the_shared_reserved_list() raises:
    var names: List[String] = [
        "MallocStackLogging", "MALLOC_CONF", "OBJC_DEBUG", "__XPC_X", "JS_FOO", "DYLD_INSERT_LIBRARIES", "HOME", "TMPDIR"
    ]
    for name in names:
        assert_true(_is(name, EnvNameError.forbidden()), name)
    assert_equal(len(_prefixes()), RESERVED_ENV_PREFIXES_LEN)
    for prefix in _prefixes():
        var name = prefix + "X"
        assert_true(_is(name, EnvNameError.forbidden()), name)
    assert_equal(len(_owned_names()), OWNED_ENV_NAMES_LEN)
    for name in _owned_names():
        assert_true(_is(name, EnvNameError.forbidden()), name)
    assert_equal(len(_shell_names()), SHELL_ENV_NAMES_LEN)
    for name in _shell_names():
        assert_true(_is(name, EnvNameError.forbidden()), name)
    for name in ["PATH", "LDX", "JS", "OBJC", "_A9"]:
        assert_true(_accepted(name), name)


def test_name_length_is_capped_at_the_shared_limit() raises:
    assert_true(_accepted(rep("A", MAX_ENV_NAME_LEN)))
    assert_true(_is(rep("A", MAX_ENV_NAME_LEN + 1), EnvNameError.too_long(MAX_ENV_NAME_LEN)))
    assert_true(_is(rep("A", 100_000), EnvNameError.too_long(MAX_ENV_NAME_LEN)))


def test_bundle_rules_are_refused_by_the_shared_reserved_list() raises:
    for name in ["MallocStackLogging", "OBJC_DEBUG", "__XPC_X", "JS_FOO"]:
        var refused = False
        var text = replaced('"name":"PATH"', '"name":"' + name + '"')
        try:
            _ = parse_text(text)
        except e:
            refused = e == ConfigError.invalid("env[0].name", Defect.env_name(EnvNameError.forbidden()))
        assert_true(refused, name)


def test_env_names_are_checked() raises:
    for ok in ["PATH", "_X", "a1", "ZIG_LIB_DIR", "LDX", "DYLD", "HOMEX", "JS"]:
        assert_true(_accepted(ok), ok)
    for bad in ["", "1A", "A-B", "A B", "A=B", "\u00e9"]:
        assert_true(_is(bad, EnvNameError.malformed()), bad)
    for forbidden in [
        "DYLD_FALLBACK_LIBRARY_PATH",
        "LD_PRELOAD",
        "SANDBOX_FOO",
        "JS_ANYTHING",
        "HOME",
        "TMPDIR",
        "CFFIXED_USER_HOME",
        "XDG_CACHE_HOME",
        "CLANG_MODULE_CACHE_PATH",
        "DEVELOPER_DIR",
    ]:
        assert_true(_is(forbidden, EnvNameError.forbidden()), forbidden)


def test_the_messages_of_the_env_name_errors() raises:
    assert_equal(String(EnvNameError.malformed()), "not a valid environment name")
    assert_equal(String(EnvNameError.forbidden()), "the name is reserved")
    assert_equal(String(EnvNameError.too_long(128)), "the name is longer than 128 bytes")
    assert_true(EnvNameError.too_long(1) != EnvNameError.too_long(2))
    assert_true(EnvNameError.malformed() != EnvNameError.forbidden())


def main() raises:
    test_names_are_refused_by_the_shared_reserved_list()
    test_name_length_is_capped_at_the_shared_limit()
    test_bundle_rules_are_refused_by_the_shared_reserved_list()
    test_env_names_are_checked()
    test_the_messages_of_the_env_name_errors()
    print("test_env: PASS")
