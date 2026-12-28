# =============================================================================
# test_xcode_survey.mojo: the Xcode catalog: the four questions in order, the
# states, what is advertised and granted, and the trust walk over the app's real
# path. The questions are answered by a script; the survey itself reads only the
# file system, to resolve each app.
#
# Ports these tests of crates/js-mac-pool/tests/xcode.rs, in its order:
# a_ready_xcode_is_asked_four_questions_in_order_and_then_its_components,
# the_xcodebuild_asked_is_the_one_inside_the_app,
# the_first_question_that_is_not_a_yes_decides_the_state_and_stops_the_survey,
# an_answer_that_is_not_an_xcode_version_fails_the_xcode,
# a_beta_version_and_extra_words_are_read_by_their_first_token,
# an_app_that_does_not_resolve_fails_without_a_question,
# a_linked_app_is_granted_by_its_real_path,
# an_app_whose_developer_dir_is_too_long_fails,
# an_app_whose_real_path_is_not_text_fails,
# only_ready_xcodes_are_advertised_and_granted_in_the_order_of_the_flags,
# a_reason_is_cut_to_a_budget_at_a_character_boundary,
# a_question_carries_exactly_developer_dir_as_its_environment,
# a_compiler_found_outside_the_xcode_does_not_make_it_ready,
# a_component_found_outside_the_xcode_is_left_out and
# an_app_that_someone_else_can_change_is_never_asked_anything.
#
# Differences from the Rust tests: the questions are answered by `ScriptedAsk`
# (a fixture answer, with overrides and one question failed by its position);
# the owner is the uid of the scratch directory (`owner_of`); the non-UTF-8
# directory is made by name bytes; the last test states its reason and returns
# when the test runs as root, where the trust walk cannot refuse.
# =============================================================================

from libc.at_calls import at_cwd, mkdirat
from std.testing import assert_equal, assert_false, assert_true

from js_bundle import DottedVersion, XcodeComponent
from js_mac_pool import Catalog, Reply, State, XCRUN, XcodeFlag
from js_mac_pool.testing import Override, Scratch, ScriptedAsk, VERSION_TEXT, fixture_answers, owner_of, strs


def _flag(build: String, app: String) raises -> XcodeFlag:
    return XcodeFlag.parse(build + "=" + app)


def _app(scratch: Scratch, name: String) raises -> String:
    """A scratch app: `<name>/Contents/Developer`."""
    _ = scratch.dir(name + "/Contents/Developer")
    return scratch.root + "/" + name


def _one(scratch: Scratch, flag: XcodeFlag, mut ask: ScriptedAsk) raises -> Catalog:
    var flags = List[XcodeFlag]()
    flags.append(flag.copy())
    return Catalog.survey(flags, owner_of(scratch.root), ask)


def test_a_ready_xcode_is_asked_four_questions_in_order_and_then_its_components() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode_15.4.app")
    var ask = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", dir), ask)
    var developer_dir = dir + "/Contents/Developer"
    assert_true(
        ask.log
        == strs(
            "xcodebuild -version",
            "xcodebuild -license check",
            "xcodebuild -checkFirstLaunchStatus",
            "xcrun --find clang",
            "xcrun --find swiftc",
            "xcrun --find metal",
            "xcrun --find simctl",
        )
    )
    for i in range(len(ask.dirs)):
        assert_equal(ask.dirs[i], developer_dir)
    assert_true(catalog.advertised() == strs("15F31d"))
    var xcode = catalog.all()[0].copy()
    assert_true(xcode.state == State.Ready)
    assert_equal(xcode.reason, "")
    var host = catalog.host("15F31d").value().copy()
    assert_equal(host.build(), "15F31d")
    assert_true(host.version() == DottedVersion.parse("15.4"))
    assert_equal(host.app().as_str(), dir)
    assert_equal(host.developer_dir().as_str(), developer_dir)
    var components = host.components()
    assert_equal(len(components), 3)
    assert_true(components[0] == XcodeComponent.Clang)
    assert_true(components[1] == XcodeComponent.Swift)
    assert_true(components[2] == XcodeComponent.Simctl)


def test_the_xcodebuild_asked_is_the_one_inside_the_app() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var ask = ScriptedAsk()
    _ = _one(scratch, _flag("15F31d", dir), ask)
    var inside = dir + "/Contents/Developer/usr/bin/xcodebuild"
    assert_equal(ask.programs[0], inside)
    assert_equal(ask.programs[1], inside)
    assert_equal(ask.programs[2], inside)
    assert_equal(ask.programs[3], XCRUN)


def test_the_first_question_that_is_not_a_yes_decides_the_state_and_stops_the_survey() raises:
    var indexes = List[Int]()
    var replies = List[Reply]()
    var states = List[State]()
    indexes.append(0)
    replies.append(Reply.refused("no xcodebuild"))
    states.append(State.Failed)
    indexes.append(1)
    replies.append(Reply.refused("license"))
    states.append(State.LicenseNotAccepted)
    indexes.append(2)
    replies.append(Reply.refused("first launch"))
    states.append(State.FirstLaunchNotRun)
    indexes.append(3)
    replies.append(Reply.refused("no clang"))
    states.append(State.Failed)
    for i in range(4):
        indexes.append(i)
        replies.append(Reply.no_answer("hung"))
        states.append(State.Failed)
    for k in range(len(indexes)):
        var scratch = Scratch()
        var dir = _app(scratch, "Xcode.app")
        var ask = ScriptedAsk()
        ask.fail_index = indexes[k]
        ask.fail_reply = replies[k].copy()
        var catalog = _one(scratch, _flag("15F31d", dir), ask)
        var xcode = catalog.all()[0].copy()
        assert_true(xcode.state == states[k], String(indexes[k]) + " " + replies[k].text)
        assert_equal(xcode.reason, replies[k].text)
        assert_false(Bool(xcode.host))
        assert_equal(ask.count, indexes[k] + 1, "no question after the first failure")
        assert_equal(len(catalog.advertised()), 0)
        assert_false(Bool(catalog.host("15F31d")))


def test_an_answer_that_is_not_an_xcode_version_fails_the_xcode() raises:
    var shown = List[String]()
    var reasons = List[String]()
    shown.append("")
    reasons.append("no build in xcodebuild -version")
    shown.append("Xcode 15.4\n")
    reasons.append("no build in xcodebuild -version")
    shown.append("Xcode 15.4\nBuild version \n")
    reasons.append("no build in xcodebuild -version")
    shown.append("Xcode 15.4\nBuild version 15F 31d\n")
    reasons.append("no build in xcodebuild -version")
    shown.append("Build version 15F31d\n")
    reasons.append("no version in xcodebuild -version")
    shown.append("Xcode 15\nBuild version 15F31d\n")
    reasons.append("no version in xcodebuild -version")
    shown.append("Xcode\nBuild version 15F31d\n")
    reasons.append("no version in xcodebuild -version")
    shown.append("Xcode 15.4\nBuild version 15F99z\n")
    reasons.append("flagged as build 15F31d, but xcodebuild says 15F99z")
    for i in range(len(shown)):
        var scratch = Scratch()
        var dir = _app(scratch, "Xcode.app")
        var ask = ScriptedAsk()
        ask.overrides.append(Override("-version", "", Reply.ok(shown[i])))
        var catalog = _one(scratch, _flag("15F31d", dir), ask)
        var xcode = catalog.all()[0].copy()
        assert_true(xcode.state == State.Failed, shown[i])
        assert_true(xcode.reason.startswith(reasons[i]), shown[i] + ": " + xcode.reason)
        assert_false(Bool(xcode.host))
    assert_true("15F31d" in VERSION_TEXT)


def test_a_beta_version_and_extra_words_are_read_by_their_first_token() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode-beta.app")
    var ask = ScriptedAsk()
    ask.overrides.append(Override("-version", "", Reply.ok("Xcode 16.0 Beta 3\nBuild version 16A5171c\n")))
    var catalog = _one(scratch, _flag("16A5171c", dir), ask)
    var host = catalog.host("16A5171c").value().copy()
    assert_true(host.version() == DottedVersion.parse("16.0"))


def test_an_app_that_does_not_resolve_fails_without_a_question() raises:
    var scratch = Scratch()
    var missing = scratch.root + "/Xcode_gone.app"
    var ask = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", missing), ask)
    var xcode = catalog.all()[0].copy()
    assert_true(xcode.state == State.Failed)
    assert_true("Xcode_gone.app" in xcode.reason, xcode.reason)
    assert_equal(ask.count, 0)


def test_a_linked_app_is_granted_by_its_real_path() raises:
    var scratch = Scratch()
    var real = _app(scratch, "Xcode_15.4.app")
    scratch.link("Xcode.app", real)
    var ask = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", scratch.root + "/Xcode.app"), ask)
    var host = catalog.host("15F31d").value().copy()
    assert_equal(host.app().as_str(), real)
    assert_equal(host.developer_dir().as_str(), real + "/Contents/Developer")


def _long_app(scratch: Scratch, length: Int) raises -> String:
    """A run of directories under the scratch root whose real path is `length` bytes."""
    var relative = String()
    var current = scratch.root.byte_length()
    while length - current > 200:
        relative += "/" + String("d") * 199
        current += 200
    var rest = length - current - 1
    relative += "/" + String("e") * rest
    return scratch.dir(String(relative[byte=1:]))


def test_an_app_whose_developer_dir_is_too_long_fails() raises:
    var scratch = Scratch()
    var dir = _long_app(scratch, 1020)
    assert_equal(dir.byte_length(), 1020)
    var ask = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", dir), ask)
    var xcode = catalog.all()[0].copy()
    assert_true(xcode.state == State.Failed)
    assert_true("too long" in xcode.reason, xcode.reason)


def test_an_app_whose_real_path_is_not_text_fails() raises:
    var scratch = Scratch()
    var name = List[UInt8]()
    var base = (scratch.root + "/real").as_bytes()
    for i in range(len(base)):
        name.append(base[i])
    name.append(0xFF)
    name.append(46)
    name.append(97)
    name.append(112)
    name.append(112)
    var target = String(unsafe_from_utf8=name)
    _ = mkdirat(at_cwd(), target, 0o755)
    scratch.link("Xcode.app", target)
    var ask = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", scratch.root + "/Xcode.app"), ask)
    var xcode = catalog.all()[0].copy()
    assert_true(xcode.state == State.Failed)
    assert_true("UTF-8" in xcode.reason, xcode.reason)


def test_only_ready_xcodes_are_advertised_and_granted_in_the_order_of_the_flags() raises:
    var scratch = Scratch()
    var first = _app(scratch, "Xcode_15.4.app")
    var broken = _app(scratch, "Xcode_16.0.app")
    var third = _app(scratch, "Xcode_14.3.app")
    var flags = List[XcodeFlag]()
    flags.append(_flag("15F31d", first))
    flags.append(_flag("16A242d", broken))
    flags.append(_flag("14E222b", third))
    var ask = ScriptedAsk()
    ask.overrides.append(Override("-version", "16.0", Reply.ok("Xcode 16.0\nBuild version 16A242d\n")))
    ask.overrides.append(Override("-version", "14.3", Reply.ok("Xcode 14.3\nBuild version 14E222b\n")))
    ask.overrides.append(Override("-license check", "16.0", Reply.refused("license")))
    var catalog = Catalog.survey(flags, owner_of(scratch.root), ask)
    assert_true(catalog.advertised() == strs("15F31d", "14E222b"))
    assert_equal(len(catalog.all()), 3)
    assert_true(catalog.all()[1].state == State.LicenseNotAccepted)
    assert_false(Bool(catalog.host("16A242d")))
    assert_true(Bool(catalog.host("14E222b")))
    assert_false(Bool(catalog.host("nope")))


def test_a_reason_is_cut_to_a_budget_at_a_character_boundary() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var texts = List[String]()
    var lengths = List[Int]()
    texts.append(String("x") * 600)
    lengths.append(500)
    texts.append(String("€") * 200)
    lengths.append(498)
    texts.append("  short  ")
    lengths.append(5)
    for i in range(len(texts)):
        var ask = ScriptedAsk()
        ask.overrides.append(Override("-license check", "", Reply.refused(texts[i])))
        var catalog = _one(scratch, _flag("15F31d", dir), ask)
        assert_equal(catalog.all()[0].reason.byte_length(), lengths[i])


def test_a_question_carries_exactly_developer_dir_as_its_environment() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var ask = ScriptedAsk()
    _ = _one(scratch, _flag("15F31d", dir), ask)
    assert_equal(len(ask.envs), 7)
    for i in range(len(ask.envs)):
        assert_equal(len(ask.envs[i]), 1)
        assert_equal(ask.envs[i][0].name, "DEVELOPER_DIR")
        assert_equal(ask.envs[i][0].value, ask.dirs[i])


def test_a_compiler_found_outside_the_xcode_does_not_make_it_ready() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var printed = List[String]()
    printed.append("/Library/Developer/CommandLineTools/usr/bin/clang\n")
    printed.append("")
    printed.append("relative/clang")
    printed.append(dir + "/Contents/Developer-other/usr/bin/clang")
    for i in range(len(printed)):
        var ask = ScriptedAsk()
        ask.overrides.append(Override("--find clang", "", Reply.ok(printed[i])))
        var catalog = _one(scratch, _flag("15F31d", dir), ask)
        var xcode = catalog.all()[0].copy()
        assert_true(xcode.state == State.Failed, printed[i])
        assert_true("outside the Xcode" in xcode.reason, xcode.reason)
        assert_false(Bool(xcode.host))
    var ask = ScriptedAsk()
    ask.overrides.append(Override("--find clang", "", Reply.ok("/a\nb\n")))
    var catalog = _one(scratch, _flag("15F31d", dir), ask)
    assert_equal(catalog.all()[0].reason, 'xcrun --find clang printed "/a\\nb", outside the Xcode')


def test_a_component_found_outside_the_xcode_is_left_out() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var ask = ScriptedAsk()
    ask.overrides.append(Override("--find swiftc", "", Reply.ok("/usr/bin/swiftc\n")))
    var catalog = _one(scratch, _flag("15F31d", dir), ask)
    var components = catalog.host("15F31d").value().components()
    assert_equal(len(components), 2)
    assert_true(components[0] == XcodeComponent.Clang)
    assert_true(components[1] == XcodeComponent.Simctl)


def _not_ready(scratch: Scratch, dir: String, owner: UInt32, why: String, mut ask: ScriptedAsk) raises:
    var flags = List[XcodeFlag]()
    flags.append(_flag("15F31d", dir))
    var catalog = Catalog.survey(flags, owner, ask)
    var xcode = catalog.all()[0].copy()
    assert_true(xcode.state == State.Failed, why)
    assert_true("others can write it" in xcode.reason, why + ": " + xcode.reason)
    assert_false(Bool(xcode.host))


def test_an_app_that_someone_else_can_change_is_never_asked_anything() raises:
    var scratch = Scratch()
    var dir = _app(scratch, "Xcode.app")
    var me = owner_of(scratch.root)
    if me == 0:
        print("test_xcode_survey: the trust walk is not tested as root: root owns every directory")
        return
    var ask = ScriptedAsk()
    _not_ready(scratch, dir, 0, "another owner", ask)
    scratch.mode(dir, 0o777)
    _not_ready(scratch, dir, me, "others can write the app", ask)
    scratch.mode(dir, 0o775)
    _not_ready(scratch, dir, me, "a group a pool user may be in can write the app", ask)
    scratch.mode(dir, 0o755)
    scratch.mode(scratch.root, 0o777)
    _not_ready(scratch, dir, me, "others can write a directory above the app", ask)
    scratch.mode(scratch.root, 0o755)
    assert_equal(ask.count, 0)
    var again = ScriptedAsk()
    var catalog = _one(scratch, _flag("15F31d", dir), again)
    assert_true(catalog.advertised() == strs("15F31d"))


def main() raises:
    test_a_ready_xcode_is_asked_four_questions_in_order_and_then_its_components()
    test_the_xcodebuild_asked_is_the_one_inside_the_app()
    test_the_first_question_that_is_not_a_yes_decides_the_state_and_stops_the_survey()
    test_an_answer_that_is_not_an_xcode_version_fails_the_xcode()
    test_a_beta_version_and_extra_words_are_read_by_their_first_token()
    test_an_app_that_does_not_resolve_fails_without_a_question()
    test_a_linked_app_is_granted_by_its_real_path()
    test_an_app_whose_developer_dir_is_too_long_fails()
    test_an_app_whose_real_path_is_not_text_fails()
    test_only_ready_xcodes_are_advertised_and_granted_in_the_order_of_the_flags()
    test_a_reason_is_cut_to_a_budget_at_a_character_boundary()
    test_a_question_carries_exactly_developer_dir_as_its_environment()
    test_a_compiler_found_outside_the_xcode_does_not_make_it_ready()
    test_a_component_found_outside_the_xcode_is_left_out()
    test_an_app_that_someone_else_can_change_is_never_asked_anything()
    print("test_xcode_survey: PASS")
