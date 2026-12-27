# =============================================================================
# test_plist.mojo: every property list this package writes parses with komira's XML reader, and says what the
# package means it to say.
#
# Tests with no Rust counterpart (the Rust tests compare the text with golden files; this reads it as XML, which
# the Rust tests do not): test_the_agents_plist_parses_and_names_its_label_and_program,
# test_the_pf_daemons_plist_parses_and_names_its_label_interval_and_arguments,
# test_the_golden_files_parse_to_the_same_trees_as_the_rendered_text and
# test_xml_characters_in_a_program_and_an_argument_read_back_as_they_were_given.
#
# The golden files are staged by BUCK `test_data` as `golden/agent.plist` and `golden/pf-pool.plist`.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_true

from xml import XmlNode, parse_xml
from js_mac_provision import Daemon, pf_pool_plist
from js_mac_provision.launchd import render_plist


def _dict_of(text: String) raises -> XmlNode:
    """The `dict` inside the `plist` root of `text`, read with the doctype skipped."""
    var root = parse_xml(text, skip_doctype=True)
    assert_equal(root.local, "plist")
    assert_equal(root.attr("version"), "1.0")
    return root.first_child("dict")


def _value_of(dict: XmlNode, key: String) raises -> XmlNode:
    """The value that follows the `key` element named `key` in a `dict`."""
    for i in range(len(dict.children)):
        if dict.children[i].local == "key" and dict.children[i].trimmed_text() == key:
            return dict.children[i + 1].copy()
    raise Error("no key " + key)


def _strings(array: XmlNode) -> List[String]:
    """The text of every `string` of an `array`."""
    var out = List[String]()
    for i in range(len(array.children)):
        out.append(array.children[i].trimmed_text())
    return out^


def test_the_agents_plist_parses_and_names_its_label_and_program() raises:
    """The agent's plist reads as a `plist` whose dictionary names the label `js-agent`, the program and its
    arguments in order, the user `root`, and `RunAtLoad` false."""
    var dict = _dict_of(Daemon.agent().render())
    assert_equal(_value_of(dict, "Label").trimmed_text(), "js-agent")
    var args = _strings(_value_of(dict, "ProgramArguments"))
    assert_equal(len(args), 7)
    assert_equal(args[0], "/Library/Application Support/js-agent/bin/js-agent")
    assert_equal(args[1], "--flags-file")
    assert_equal(args[2], "/etc/js-agent/flags")
    assert_equal(_value_of(dict, "UserName").trimmed_text(), "root")
    assert_equal(_value_of(dict, "RunAtLoad").local, "false")
    assert_equal(_value_of(dict, "ThrottleInterval").trimmed_text(), "30")
    assert_equal(_value_of(dict, "Nice").trimmed_text(), "-10")
    var soft = _value_of(dict, "SoftResourceLimits")
    assert_equal(_value_of(soft, "NumberOfFiles").trimmed_text(), "65536")


def test_the_pf_daemons_plist_parses_and_names_its_label_interval_and_arguments() raises:
    """The pf daemon's plist reads as a `plist` whose dictionary names its label, the agent's `__pf-anchor` verb
    with the flags file, `RunAtLoad` true and the interval of 30 seconds."""
    var dict = _dict_of(pf_pool_plist())
    assert_equal(_value_of(dict, "Label").trimmed_text(), "js-agent.pf-pool")
    var args = _strings(_value_of(dict, "ProgramArguments"))
    assert_equal(len(args), 4)
    assert_equal(args[0], "/Library/Application Support/js-agent/bin/js-agent")
    assert_equal(args[1], "__pf-anchor")
    assert_equal(args[2], "--flags-file")
    assert_equal(args[3], "/etc/js-agent/flags")
    assert_equal(_value_of(dict, "RunAtLoad").local, "true")
    assert_equal(_value_of(dict, "StartInterval").trimmed_text(), "30")
    assert_equal(_value_of(dict, "StandardErrorPath").trimmed_text(), "/var/log/js-agent.pf-pool.log")


def test_the_golden_files_parse_to_the_same_trees_as_the_rendered_text() raises:
    """Each golden file and the text rendered from the code have the same keys, in the same order."""
    var pairs = List[Tuple[String, String]]()
    pairs.append((Path("golden/agent.plist").read_text(), Daemon.agent().render()))
    pairs.append((Path("golden/pf-pool.plist").read_text(), pf_pool_plist()))
    for p in range(len(pairs)):
        var golden = _dict_of(pairs[p][0])
        var rendered = _dict_of(pairs[p][1])
        assert_equal(len(golden.children), len(rendered.children))
        for i in range(len(golden.children)):
            assert_equal(golden.children[i].local, rendered.children[i].local)
            assert_equal(golden.children[i].trimmed_text(), rendered.children[i].trimmed_text())


def test_xml_characters_in_a_program_and_an_argument_read_back_as_they_were_given() raises:
    """A program and arguments with `&`, `<` and `>` in them read back from the parsed plist exactly as given."""
    var args: List[String] = ["x>y", "a&b<c", "plain"]
    var dict = _dict_of(render_plist("/a&b/<p>", args, 60))
    var read = _strings(_value_of(dict, "ProgramArguments"))
    assert_equal(len(read), 4)
    assert_equal(read[0], "/a&b/<p>")
    assert_equal(read[1], "x>y")
    assert_equal(read[2], "a&b<c")
    assert_equal(read[3], "plain")
    assert_equal(_value_of(dict, "StartInterval").trimmed_text(), "60")


def main() raises:
    test_the_agents_plist_parses_and_names_its_label_and_program()
    test_the_pf_daemons_plist_parses_and_names_its_label_interval_and_arguments()
    test_the_golden_files_parse_to_the_same_trees_as_the_rendered_text()
    test_xml_characters_in_a_program_and_an_argument_read_back_as_they_were_given()
    print("test_plist: PASS")
