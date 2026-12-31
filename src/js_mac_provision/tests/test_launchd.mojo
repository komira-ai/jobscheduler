# =============================================================================
# test_launchd.mojo: the property list of a daemon that runs a program at boot and every interval.
#
# Ports the tests of crates/js-mac-provision/src/launchd.rs, in its order:
# the_plist_runs_its_program_at_boot_and_every_interval and
# xml_characters_in_an_argument_are_escaped.
#
# Tests with no Rust counterpart: escape_replaces_the_ampersand_first_and_only_once.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision.launchd import escape, render_plist


def test_the_plist_runs_its_program_at_boot_and_every_interval() raises:
    """The plist of a program with five arguments is the golden text, byte for byte."""
    var args: List[String] = ["install", "--uid-start", "600", "--uid-count", "100"]
    var golden = String('<?xml version="1.0" encoding="UTF-8"?>\n')
    golden += '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    golden += '<plist version="1.0">\n<dict>\n'
    golden += "\t<key>Label</key>\n\t<string>js-agent.pf-pool</string>\n"
    golden += "\t<key>ProgramArguments</key>\n\t<array>\n"
    golden += "\t\t<string>/usr/local/bin/js-mac-provision</string>\n"
    golden += "\t\t<string>install</string>\n\t\t<string>--uid-start</string>\n\t\t<string>600</string>\n"
    golden += "\t\t<string>--uid-count</string>\n\t\t<string>100</string>\n\t</array>\n"
    golden += "\t<key>RunAtLoad</key>\n\t<true/>\n"
    golden += "\t<key>StartInterval</key>\n\t<integer>300</integer>\n"
    golden += "\t<key>StandardErrorPath</key>\n\t<string>/var/log/js-agent.pf-pool.log</string>\n"
    golden += "</dict>\n</plist>\n"
    assert_equal(render_plist("/usr/local/bin/js-mac-provision", args, 300), golden)


def test_xml_characters_in_an_argument_are_escaped() raises:
    """`&`, `<` and `>` in the program and an argument are written as entities, and no raw `<p>` is left."""
    var args: List[String] = ["x>y"]
    var text = render_plist("/a&b/<p>", args, 60)
    assert_true(text.find("<string>/a&amp;b/&lt;p&gt;</string>").or_else(-1) >= 0)
    assert_true(text.find("<string>x&gt;y</string>").or_else(-1) >= 0)
    assert_equal(text.find("<p>").or_else(-1), -1)
    assert_true(text.find("<integer>60</integer>").or_else(-1) >= 0)


def test_escape_replaces_the_ampersand_first_and_only_once() raises:
    """An `&` in the text is escaped once, not again by the entities after it, and text without the three characters
    is unchanged."""
    assert_equal(escape("a&lt;b"), "a&amp;lt;b")
    assert_equal(escape("<&>"), "&lt;&amp;&gt;")
    assert_equal(escape("plain /path"), "plain /path")
    assert_equal(escape(""), "")


def main() raises:
    test_the_plist_runs_its_program_at_boot_and_every_interval()
    test_xml_characters_in_an_argument_are_escaped()
    test_escape_replaces_the_ampersand_first_and_only_once()
    print("test_launchd: PASS")
