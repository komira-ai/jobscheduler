# =============================================================================
# test_env_api.mojo: the reserved environment names (`js_types.env`): every
# prefix and owned name is pinned, so a change to the list is a visible change
# to this table.
#
# The port of the tests of crates/js-types/tests/env.rs. The three lists are
# private in Mojo, each with a `_LEN` constant: a list is pinned here by its
# length and by every entry of the Rust list being reserved, and a near miss
# of each entry not being.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.env import (
    MAX_ENV_NAME_LEN,
    OWNED_ENV_NAMES_LEN,
    RESERVED_ENV_PREFIXES_LEN,
    SHELL_ENV_NAMES_LEN,
    env_name_reserved,
)


def _prefixes() -> List[String]:
    var out: List[String] = [
        "DYLD_",
        "LD_",
        "SANDBOX_",
        "JS_",
        "__XPC_",
        "MALLOC",
        "Malloc",
        "OBJC_",
        "BASH_FUNC_",
    ]
    return out^


def _shell_names() -> List[String]:
    var out: List[String] = [
        "SHELLOPTS",
        "BASHOPTS",
        "BASH_ENV",
        "ENV",
        "PS4",
        "PROMPT_COMMAND",
        "IFS",
        "CDPATH",
    ]
    return out^


def _owned_names() -> List[String]:
    var out: List[String] = [
        "HOME",
        "TMPDIR",
        "CFFIXED_USER_HOME",
        "XDG_CACHE_HOME",
        "CLANG_MODULE_CACHE_PATH",
        "DEVELOPER_DIR",
    ]
    return out^


def test_the_reserved_lists_are_pinned() raises:
    assert_equal(RESERVED_ENV_PREFIXES_LEN, 9)
    assert_equal(len(_prefixes()), RESERVED_ENV_PREFIXES_LEN)
    assert_equal(SHELL_ENV_NAMES_LEN, 8)
    assert_equal(len(_shell_names()), SHELL_ENV_NAMES_LEN)
    assert_equal(OWNED_ENV_NAMES_LEN, 6)
    assert_equal(len(_owned_names()), OWNED_ENV_NAMES_LEN)
    assert_equal(MAX_ENV_NAME_LEN, 128)
    # Each entry of the three lists is reserved, so the lists hold at least
    # these names (their lengths say they hold no more).
    for p in _prefixes():
        assert_true(env_name_reserved(p), msg=p)
    for s in _shell_names():
        assert_true(env_name_reserved(s), msg=s)
    for o in _owned_names():
        assert_true(env_name_reserved(o), msg=o)


def test_reserved_names_are_refused_and_near_misses_are_not() raises:
    var reserved: List[String] = [
        "DYLD_INSERT_LIBRARIES",
        "DYLD_",
        "LD_PRELOAD",
        "SANDBOX_X",
        "JS_AGENT_RUN",
        "JS_FOO",
        "JS_",
        "__XPC_X",
        "__XPC_DYLD_LIBRARY_PATH",
        "MALLOC_CONF",
        "MALLOCX",
        "MallocStackLogging",
        "MallocLogFile",
        "OBJC_DEBUG",
        "OBJC_PRINT_IMAGES",
        "HOME",
        "TMPDIR",
        "CFFIXED_USER_HOME",
        "XDG_CACHE_HOME",
        "CLANG_MODULE_CACHE_PATH",
        "DEVELOPER_DIR",
        "SHELLOPTS",
        "BASHOPTS",
        "BASH_ENV",
        "ENV",
        "PS4",
        "PROMPT_COMMAND",
        "IFS",
        "CDPATH",
        "BASH_FUNC_ulimit%%",
        "BASH_FUNC_",
    ]
    for name in reserved:
        assert_true(env_name_reserved(name), msg=name)
    var free: List[String] = [
        "PATH",
        "ZIG_LIB_DIR",
        "LDX",
        "LIBRARY_PATH",
        "dyld_lower",
        "JS",
        "JSX",
        "__X",
        "MALLO",
        "malloc_conf",
        "OBJC",
        "HOMEX",
        "XHOME",
        "home",
        "TMPDIRS",
        "DEVELOPER_DIRS",
        "ENVIRONMENT",
        "PS1",
        "PS44",
        "BASH",
        "BASH_FUNC",
        "shellopts",
        "",
    ]
    for name in free:
        assert_false(env_name_reserved(name), msg=name)


def test_every_listed_entry_is_reserved() raises:
    for prefix in _prefixes():
        assert_true(env_name_reserved(prefix), msg=prefix)
        assert_true(env_name_reserved(prefix + "X"), msg=prefix + "X")
    for name in _owned_names():
        assert_true(env_name_reserved(name), msg=name)


def test_every_shell_name_is_reserved() raises:
    for name in _shell_names():
        assert_true(env_name_reserved(name), msg=name)


# ---- the cases the ported tests leave out -----------------------------------


def test_a_prefix_without_its_last_character_or_in_other_case_is_free() raises:
    var free: List[String] = [
        "DYLD",
        "LD",
        "SANDBOX",
        "__XPC",
        "OBJC",
        "ld_x",
        "js_x",
        "Dyld_X",
    ]
    for name in free:
        assert_false(env_name_reserved(name), msg=name)


def test_a_prefix_is_matched_at_the_start_only() raises:
    var free: List[String] = ["XLD_PRELOAD", "A_JS_X", " HOME", "HOME ", "MY_MALLOC", "xOBJC_X"]
    for name in free:
        assert_false(env_name_reserved(name), msg=name)


def test_the_malloc_prefix_covers_both_spellings_only() raises:
    assert_true(env_name_reserved("MALLOC"))
    assert_true(env_name_reserved("Malloc"))
    assert_true(env_name_reserved("MallocScribble"))
    assert_false(env_name_reserved("MaLLOC_X"))
    assert_false(env_name_reserved("malloc"))


def main() raises:
    test_the_reserved_lists_are_pinned()
    test_reserved_names_are_refused_and_near_misses_are_not()
    test_every_listed_entry_is_reserved()
    test_every_shell_name_is_reserved()
    test_a_prefix_without_its_last_character_or_in_other_case_is_free()
    test_a_prefix_is_matched_at_the_start_only()
    test_the_malloc_prefix_covers_both_spellings_only()
    print("test_env_api: PASS")
