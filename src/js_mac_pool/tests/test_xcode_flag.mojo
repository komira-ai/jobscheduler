# =============================================================================
# test_xcode_flag.mojo: the `--xcode BUILD=PATH` flag and the limits of a catalog:
# what a flag must look like, two flags of one build, and too many flags.
#
# Ports these tests of crates/js-mac-pool/tests/xcode.rs, in its order:
# a_catalog_refuses_two_flags_of_one_build_and_too_many_flags and
# a_flag_is_a_build_and_an_absolute_path.
#
# Differences from the Rust tests: the apps of the flags need not exist (the
# refusal comes before any app is resolved), so the flags name fixed paths.
#
# Tests with no Rust counterpart: a_flag_error_is_a_value.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool import Catalog, CatalogError, FlagError, MAX_BUILD_BYTES, MAX_LISTED, PathError, XcodeFlag
from js_mac_pool.testing import ScriptedAsk


def _flag(text: String) raises -> XcodeFlag:
    return XcodeFlag.parse(text)


def _refusal(flags: List[XcodeFlag]) raises -> CatalogError:
    var ask = ScriptedAsk()
    try:
        _ = Catalog.survey(flags, 0, ask)
    except e:
        return e^
    raise Error("the catalog was made")


def test_a_catalog_refuses_two_flags_of_one_build_and_too_many_flags() raises:
    var twice = List[XcodeFlag]()
    twice.append(_flag("15F31d=/Applications/Xcode_15.4.app"))
    twice.append(_flag("15F31d=/Applications/Xcode.app"))
    assert_true(_refusal(twice) == CatalogError.duplicate_build("15F31d"))
    var many = List[XcodeFlag]()
    for i in range(MAX_LISTED + 1):
        many.append(_flag("B" + String(i) + "=/Applications/Xcode_15.4.app"))
    assert_true(_refusal(many) == CatalogError.too_many())
    var ask = ScriptedAsk()
    var none = Catalog.survey(List[XcodeFlag](), 0, ask)
    assert_equal(len(none.all()), 0)
    assert_equal(len(none.advertised()), 0)
    assert_equal(ask.count, 0)
    assert_equal(String(CatalogError.too_many()), "too many --xcode flags")
    assert_equal(String(CatalogError.duplicate_build("X")), "build X is flagged twice")
    assert_true(CatalogError.too_many() != CatalogError.duplicate_build("X"))
    assert_true(CatalogError.duplicate_build("X") != CatalogError.duplicate_build("Y"))


def _flag_refusal(text: String) raises -> FlagError:
    try:
        _ = XcodeFlag.parse(text)
    except e:
        return e^
    raise Error("the flag was accepted: " + text)


def test_a_flag_is_a_build_and_an_absolute_path() raises:
    var ok = XcodeFlag.parse("15F31d=/Applications/Xcode.app")
    assert_equal(ok.build(), "15F31d")
    assert_equal(ok.app().as_str(), "/Applications/Xcode.app")
    var with_equals = XcodeFlag.parse("A1=/Applications/X=Y.app")
    assert_equal(with_equals.app().as_str(), "/Applications/X=Y.app")
    _ = XcodeFlag.parse(String("b") * MAX_BUILD_BYTES + "=/Applications/Xcode.app")

    var too_long = String("b") * (MAX_BUILD_BYTES + 1) + "=/Applications/Xcode.app"
    assert_true(_flag_refusal("15F31d") == FlagError.no_equals())
    assert_true(_flag_refusal("/Applications/Xcode.app") == FlagError.no_equals())
    assert_true(_flag_refusal("=/Applications/Xcode.app") == FlagError.bad_build())
    assert_true(_flag_refusal("a b=/Applications/Xcode.app") == FlagError.bad_build())
    assert_true(_flag_refusal("a\u00e9=/Applications/Xcode.app") == FlagError.bad_build())
    assert_true(_flag_refusal(too_long) == FlagError.bad_build())
    assert_true(_flag_refusal("15F31d=Xcode.app") == FlagError.path(PathError.not_absolute()))
    assert_true(_flag_refusal("15F31d=/Applications/../Xcode.app") == FlagError.path(PathError.not_normal()))
    assert_equal(String(FlagError.no_equals()), "expected BUILD=PATH")
    assert_equal(String(FlagError.bad_build()), "the build is not 1 to 32 ASCII letters and digits")
    assert_equal(String(FlagError.path(PathError.root())), "the path is not accepted: path is the root directory")


def test_a_flag_error_is_a_value() raises:
    assert_true(FlagError.no_equals() != FlagError.bad_build())
    assert_true(FlagError.path(PathError.root()) != FlagError.path(PathError.control()))
    assert_true(FlagError.path(PathError.root()) != FlagError.no_equals())
    assert_true(XcodeFlag.parse("A=/a") == XcodeFlag.parse("A=/a"))
    assert_true(XcodeFlag.parse("A=/a") != XcodeFlag.parse("B=/a"))
    assert_true(XcodeFlag.parse("A=/a") != XcodeFlag.parse("A=/b"))


def main() raises:
    test_a_catalog_refuses_two_flags_of_one_build_and_too_many_flags()
    test_a_flag_is_a_build_and_an_absolute_path()
    test_a_flag_error_is_a_value()
    print("test_xcode_flag: PASS")
