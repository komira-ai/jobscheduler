# =============================================================================
# test_materialise_env.mojo: the environment of a materialised bundle: its
# order, the operations, the system path, locks and reserved names in a job's
# own values, placeholders, and the bound on its size.
#
# Ports crates/js-bundle/tests/materialise.rs:
#   env_order_is_base_bundle_developer_dir_job,
#   operations_combine_with_the_existing_value, system_path_follows_the_flag,
#   job_env_respects_locks_and_reserved_names,
#   job_values_with_bad_placeholders_are_refused,
#   developer_dir_needs_a_selected_xcode,
#   job_env_names_use_the_shared_reserved_list,
#   materialised_environment_is_bounded and
#   base_environment_counts_toward_the_bound.
#
# What differs from Rust: the job's environment is a list of pairs that
# `materialise` takes in name order (the Rust map's order), so a test gives it
# sorted, and the environment is compared as a whole list.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    EnvNameError,
    EnvPair,
    ExpandError,
    MAX_ENV_BYTES,
    MaterialiseError,
    NamedPath,
    SYSTEM_PATH,
    TemplateError,
    TreeName,
)
from js_bundle._testing import MatRun, dir_of, golden, minimal, parse_text, rep, replace_between, rule_text, two_tree_text


def _pair(name: String, value: String) -> EnvPair:
    return EnvPair(name, value)


def _with_env(rules: String) raises -> String:
    """The golden document with the env rules `rules` (a JSON array text) and no system path."""
    var text = replace_between(two_tree_text(), '"env":', ',"system_path"', rules)
    return text.replace('"system_path":true', '"system_path":false')


def _rule(name: String, op: String, values: String, locked: Bool) -> String:
    var text = rule_text(name, op, values)
    if locked:
        text = text.replace('"locked":false', '"locked":true')
    return text


def _get(env: List[EnvPair], name: String) -> Optional[String]:
    for pair in env:
        if pair.name == name:
            return Optional[String](pair.value)
    return Optional[String](None)


def test_env_order_is_base_bundle_developer_dir_job() raises:
    var config = parse_text(
        _with_env(
            "[" + _rule("A", "set", '["from-bundle"]', False) + "," + _rule("B", "set", '["${developer_dir}/b"]', False) + "]"
        )
    )
    var run = MatRun()
    run.base.append(_pair("TMPDIR", "/t"))
    run.developer_dir = Optional[String]("/Xcode/Developer")
    run.job_env.append(_pair("A", "from-job"))
    run.job_env.append(_pair("Z", "${tree:job}/z"))
    var got = run.go(config)
    var want = List[EnvPair](
        _pair("TMPDIR", "/t"),
        _pair("A", "from-job"),
        _pair("B", "/Xcode/Developer/b"),
        _pair("DEVELOPER_DIR", "/Xcode/Developer"),
        _pair("Z", dir_of("/store", "a") + "/z"),
    )
    assert_true(got.env == want, "the order or a value differs")


def test_operations_combine_with_the_existing_value() raises:
    var rules = List[String]()
    rules.append(_rule("SET", "set", '["new"]', False))
    rules.append(_rule("DEF_PRESENT", "default", '["new"]', False))
    rules.append(_rule("DEF_ABSENT", "default", '["new"]', False))
    rules.append(_rule("PRE", "prepend", '["p1","p2"]', False))
    rules.append(_rule("PRE_EMPTY", "prepend", '["p"]', False))
    rules.append(_rule("PRE_ABSENT", "prepend", '["p"]', False))
    rules.append(_rule("APP", "append", '["a"]', False))
    rules.append(_rule("APP_ABSENT", "append", '["a"]', False))
    var array = String("[")
    for i in range(len(rules)):
        if i > 0:
            array += ","
        array += rules[i]
    array += "]"
    var config = parse_text(_with_env(array))
    var run = MatRun()
    run.base.append(_pair("SET", "old"))
    run.base.append(_pair("DEF_PRESENT", "old"))
    run.base.append(_pair("PRE", "old"))
    run.base.append(_pair("PRE_EMPTY", ""))
    run.base.append(_pair("APP", "old"))
    var env = run.env(config)
    assert_equal(len(env), 8)
    var want = List[EnvPair](
        _pair("SET", "new"),
        _pair("DEF_PRESENT", "old"),
        _pair("DEF_ABSENT", "new"),
        _pair("PRE", "p1:p2:old"),
        _pair("PRE_EMPTY", "p"),
        _pair("PRE_ABSENT", "p"),
        _pair("APP", "old:a"),
        _pair("APP_ABSENT", "a"),
    )
    for w in want:
        var got = _get(env, w.name)
        assert_true(Bool(got) and got.value() == w.value, w.name)


def test_system_path_follows_the_flag() raises:
    var with_path = parse_text(replace_between(two_tree_text(), '"env":', ',"system_path"', "[]"))
    var run = MatRun()
    var env = run.env(with_path)
    assert_true(env == List[EnvPair](_pair("PATH", String(SYSTEM_PATH))))
    run.base.append(_pair("PATH", "/base"))
    assert_true(run.env(with_path) == List[EnvPair](_pair("PATH", "/base:" + String(SYSTEM_PATH))))
    var without = parse_text(_with_env("[]"))
    assert_equal(len(MatRun().env(without)), 0)


def test_job_env_respects_locks_and_reserved_names() raises:
    var run = MatRun()
    run.job_env = List[EnvPair](_pair("ZIG_LIB_DIR", "/evil"))
    assert_true(run.refusal(golden()) == MaterialiseError.locked("ZIG_LIB_DIR"))
    run.job_env = List[EnvPair](_pair("HOME", "/evil"))
    assert_true(run.refusal(golden()) == MaterialiseError.job_env_name("HOME", EnvNameError.forbidden()))
    run.job_env = List[EnvPair](_pair("1BAD", "x"))
    assert_true(run.refusal(golden()) == MaterialiseError.job_env_name("1BAD", EnvNameError.malformed()))
    run.job_env = List[EnvPair](_pair("PATH", "/job/bin"))
    var got = _get(run.env(golden()), "PATH")
    assert_true(Bool(got) and got.value() == "/job/bin")


def test_job_values_with_bad_placeholders_are_refused() raises:
    var cases = List[(String, Bool, TemplateError)]()
    cases.append(("${tree:job}/../x", True, TemplateError.parent_dir()))
    cases.append(("${tree:job}/../x", False, TemplateError.parent_dir()))
    cases.append(("a\nb", True, TemplateError.newline()))
    for case in cases:
        var run = MatRun()
        var what = String("arg 1")
        if case[1]:
            run.job_env = List[EnvPair](_pair("X", case[0]))
            what = "env X"
        else:
            run.job_args = List[String]("ok", case[0])
        var want = MaterialiseError.expand(what, ExpandError.template(case[2]))
        assert_true(run.refusal(golden()) == want, case[0])
    var unknown = MatRun()
    unknown.job_args = List[String]("${tree:nope}/x")
    assert_true(
        unknown.refusal(golden())
        == MaterialiseError.expand("arg 0", ExpandError.unknown_tree(TreeName.parse("nope")))
    )


def test_developer_dir_needs_a_selected_xcode() raises:
    var config = parse_text(_with_env("[" + _rule("SDK", "set", '["${developer_dir}/sdk"]', False) + "]"))
    assert_true(
        MatRun().refusal(config) == MaterialiseError.expand("env SDK", ExpandError.no_developer_dir())
    )
    var run = MatRun()
    run.job_args = List[String]("${developer_dir}")
    var got = run.refusal(golden())
    assert_true(got.kind == MaterialiseError.EXPAND)
    assert_true(got.expand_error.value() == ExpandError.no_developer_dir())


def test_job_env_names_use_the_shared_reserved_list() raises:
    for name in List[String]("MallocStackLogging", "OBJC_DEBUG", "__XPC_X", "JS_FOO"):
        var run = MatRun()
        run.job_env = List[EnvPair](_pair(name, "1"))
        assert_true(run.refusal(golden()) == MaterialiseError.job_env_name(name, EnvNameError.forbidden()), name)


def _writable_tool_run() -> MatRun:
    var run = MatRun()
    run.writable.append(NamedPath("tool", "/run/c"))
    return run^


def test_materialised_environment_is_bounded() raises:
    var run = _writable_tool_run()
    # 63 names of 4 bytes with 4096-byte values, then one more sized to the limit exactly:
    # every name and value counts, and an `=` and a NUL for each
    var env = List[EnvPair]()
    var used = 0
    for i in range(63):
        var name = "K" + rep("0", 3 - String(i).byte_length()) + String(i)
        env.append(_pair(name, rep("v", 4096)))
        used += name.byte_length() + 4096 + 2
    var last = MAX_ENV_BYTES - used - 2 - 2
    assert_true(last <= 4096)
    var at_limit = env.copy()
    at_limit.append(_pair("KZ", rep("v", last)))
    run.job_env = at_limit^
    assert_equal(len(run.go(minimal()).env), 64)

    var over = env.copy()
    over.append(_pair("KZ", rep("v", last + 1)))
    run.job_env = over^
    assert_true(run.refusal(minimal()) == MaterialiseError.env_too_large(MAX_ENV_BYTES + 1, MAX_ENV_BYTES))


def test_base_environment_counts_toward_the_bound() raises:
    var run = _writable_tool_run()
    run.base.append(_pair("BIG", rep("b", MAX_ENV_BYTES)))
    assert_true(run.refusal(minimal()).kind == MaterialiseError.ENV_TOO_LARGE)


def main() raises:
    test_env_order_is_base_bundle_developer_dir_job()
    test_operations_combine_with_the_existing_value()
    test_system_path_follows_the_flag()
    test_job_env_respects_locks_and_reserved_names()
    test_job_values_with_bad_placeholders_are_refused()
    test_developer_dir_needs_a_selected_xcode()
    test_job_env_names_use_the_shared_reserved_list()
    test_materialised_environment_is_bounded()
    test_base_environment_counts_toward_the_bound()
    print("test_materialise_env: PASS")
