# =============================================================================
# test_pins.mojo: the pinned upstream tools and the pins file parser.
#
# Ports the tests of crates/js-mdm-core/tests/pins.rs, in its order:
# the_built_in_pins_parse_and_name_every_tool,
# a_pin_moved_in_part_or_a_bad_line_is_refused (the 14 rows) and
# tools_are_named_and_their_members_carry_the_version. The built-in pins are the text of
# crates/js-mdm-core/pins.txt, which test_embedded.mojo holds to the file.
#
# Tests with no Rust counterpart: a_pin_is_four_words_in_any_white_space and
# the_sha256_of_a_pin_is_the_bytes_of_its_hex.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import BUILT_IN, Packing, Pins, PinsError, Tool

comptime SUM = "286f2d7ed5fe6297ef48010ac6d7d921b90fe16e62367caaf18154ad649329cf"


def _line(tool: String, version: String, file: String) -> String:
    return tool + " " + version + " https://example.com/r/v" + version + "/" + file + " " + SUM + "\n"


def _all_but(skip: Tool) -> String:
    var out = String()
    var tools = Tool.all()
    for i in range(len(tools)):
        if tools[i] != skip:
            out += _line(tools[i].name(), "1.0", "a.zip")
    return out^


def _refusal(text: String) raises -> String:
    """The message `Pins.parse` refuses `text` with; fails the test when it is accepted."""
    try:
        _ = Pins.parse(text)
    except e:
        return String(e)
    raise Error("accepted a bad pins file")


def test_the_built_in_pins_parse_and_name_every_tool() raises:
    var pins = Pins.built_in()
    assert_true(pins == Pins.parse(BUILT_IN))
    var tools = Tool.all()
    var all = pins.all()
    assert_equal(len(all), len(tools))
    for i in range(len(tools)):
        assert_true(all[i].tool == tools[i])
    for i in range(len(all)):
        var pin = all[i].copy()
        assert_true(len(pin.members()) > 0, String(pin.tool))
        assert_equal(pin.url.host(), "github.com", String(pin.tool))
        assert_true(pins.get(pin.tool) == pin)
    var caddy = pins.get(Tool.Caddy)
    assert_true(caddy.packing == Packing.TarGz)
    assert_true(caddy.archive().startswith("caddy_"), caddy.archive())
    assert_true(pins.get(Tool.Nanohub).packing == Packing.Zip)
    assert_equal(pins.get(Tool.Nanohub).sha256_hex(), SUM)


def test_a_pin_moved_in_part_or_a_bad_line_is_refused() raises:
    var good = _all_but(Tool.Mdmctl)
    var head = "# pins\n\n" + good
    var texts = List[String]()
    var wants = List[String]()
    texts.append(head + _line("mdmctl", "1.0", "a.zip").replace("v1.0", "v0.9"))
    wants.append("line 8: https://example.com/r/v0.9/a.zip does not hold /v1.0/")
    texts.append(head + _line("mdmctl", "1.0", "a.zip").replace("28", ""))
    wants.append("line 8: sha256")
    texts.append(head + _line("mdmctl", "1.0", "a.zip").replace("286f", "286F"))
    wants.append("line 8: sha256")
    texts.append(head + _line("mdmctl", "1.0", "a.zip").replace("286f", "286g"))
    wants.append("line 8: sha256")
    texts.append(head + _line("mdmctl", "1.x", "a.zip"))
    wants.append('line 8: version "1.x"')
    texts.append(head + _line("mdmctl", "1..0", "a.zip"))
    wants.append('line 8: version "1..0"')
    texts.append(head + _line("mdmctl", "1.0", "a.tar.xz"))
    wants.append("does not end in a .zip or .tar.gz")
    texts.append(head + _line("mdmctl", "1.0", "a%20b.zip"))
    wants.append("does not end in a .zip or .tar.gz")
    texts.append(head + _line("mdmctl", "1.0", ".zip"))
    wants.append("does not end in a .zip or .tar.gz")
    texts.append(head + _line("mdmctl", "1.0", "a.zip").replace("https", "http"))
    wants.append("is not an https:// URL")
    texts.append(head + _line("mdmtcl", "1.0", "a.zip"))
    wants.append('line 8: "mdmtcl" is not a pinned tool')
    texts.append(head + "mdmctl 1.0 https://example.com/v1.0/a.zip\n")
    wants.append("line 8: 3 fields, not 4")
    texts.append(head + _line("lego", "1.0", "a.zip"))
    wants.append("line 8: lego is already pinned on line 7")
    texts.append(good)
    wants.append("the pins have no mdmctl")
    assert_equal(len(texts), 14)
    for i in range(len(texts)):
        var got = _refusal(texts[i])
        assert_true(got.find(wants[i]).or_else(-1) >= 0, got + " lacks " + wants[i])
    var ok = Pins.parse(head + _line("mdmctl", "1.0", "b.tar.gz"))
    assert_true(ok.get(Tool.Mdmctl).packing == Packing.TarGz)
    var missing = False
    try:
        _ = Pins.parse(good)
    except e:
        missing = e == PinsError.missing(Tool.Mdmctl)
    assert_true(missing)


def test_tools_are_named_and_their_members_carry_the_version() raises:
    var tools = Tool.all()
    for i in range(len(tools)):
        var tool = tools[i]
        assert_true(Tool.named(tool.name()).value() == tool)
        assert_equal(String(tool), tool.name())
        assert_true(len(tool.members("1.2.3")) > 0)
    assert_false(Bool(Tool.named("nanohubs")))
    var members = Tool.Nanodep.members("0.7.0")
    assert_equal(len(members), 2)
    assert_equal(members[0].installed, "depserver")
    assert_equal(members[1].installed, "depsyncer")
    assert_equal(members[0].path, "nanodep-linux-amd64-v0.7.0/depserver-linux-amd64")
    var installed = List[String]()
    for i in range(len(tools)):
        var each = tools[i].members("1")
        for j in range(len(each)):
            installed.append(each[j].installed)
    var want: List[String] = ["nanohub", "depserver", "depsyncer", "scepserver", "caddy", "lego", "mdmctl"]
    assert_equal(len(installed), len(want))
    for i in range(len(want)):
        assert_equal(installed[i], want[i])


def test_a_pin_is_four_words_in_any_white_space() raises:
    var tabs = "# pins\n" + _all_but(Tool.Mdmctl) + "mdmctl\t1.0 \t https://example.com/r/v1.0/a.zip\t" + SUM + "\n"
    assert_equal(Pins.parse(tabs).get(Tool.Mdmctl).version, "1.0")
    var crlf = _all_but(Tool.Mdmctl).replace("\n", "\r\n") + _line("mdmctl", "1.0", "a.zip").replace("\n", "\r\n")
    assert_equal(len(Pins.parse(crlf).all()), 6)
    var blank = "   \n\n" + _all_but(Tool.Mdmctl) + _line("mdmctl", "1.0", "a.zip")
    assert_equal(len(Pins.parse(blank).all()), 6)
    var indented_comment = "  # not a comment\n" + _all_but(Tool.Mdmctl) + _line("mdmctl", "1.0", "a.zip")
    assert_true(_refusal(indented_comment).startswith("pins line 1: "))


def test_the_sha256_of_a_pin_is_the_bytes_of_its_hex() raises:
    var pin = Pins.built_in().get(Tool.Nanohub)
    assert_equal(len(pin.sha256), 32)
    assert_equal(pin.sha256[0], UInt8(0x28))
    assert_equal(pin.sha256[1], UInt8(0x6F))
    assert_equal(pin.sha256[31], UInt8(0xCF))
    assert_equal(pin.sha256_hex(), SUM)
    assert_equal(String(PinsError.missing(Tool.Lego)), "the pins have no lego")
    assert_equal(String(PinsError.line(3, "x")), "pins line 3: x")


def main() raises:
    test_the_built_in_pins_parse_and_name_every_tool()
    test_a_pin_moved_in_part_or_a_bad_line_is_refused()
    test_tools_are_named_and_their_members_carry_the_version()
    test_a_pin_is_four_words_in_any_white_space()
    test_the_sha256_of_a_pin_is_the_bytes_of_its_hex()
    print("test_pins: PASS")
