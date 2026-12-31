# =============================================================================
# test_embedded.mojo: the templates and the pins that the package carries as text are the
# files of the Rust crate.
#
# The Rust crate compiles `templates/*` and `pins.txt` in with `include_str!`; Mojo has no
# such embed here, so the package holds each as a literal (`_templates.mojo`) and this test
# holds every literal to its file, which BUCK stages from crates/js-mdm-core
# (`golden/templates/<name>`, `golden/pins.txt`). A template edited in the crate and not in
# the package fails here, and so does the reverse. No Rust counterpart.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import BUILT_IN, template_names, template_text


def _file(name: String) raises -> String:
    return Path("golden/" + name).read_text()


def test_every_embedded_template_is_the_text_of_its_file() raises:
    var names = template_names()
    assert_equal(len(names), 11)
    for i in range(len(names)):
        var on_disk = _file("templates/" + names[i])
        assert_true(on_disk.byte_length() > 0, names[i])
        assert_equal(template_text(names[i]), on_disk, names[i])


def test_the_templates_are_the_eleven_files_of_the_crate() raises:
    var want: List[String] = [
        "slice",
        "scep.service",
        "nanohub.service",
        "depserver.service",
        "depsyncer.service",
        "proxy.service",
        "cert.service",
        "cert.timer",
        "proxy-reload.path",
        "proxy-reload.service",
        "Caddyfile",
    ]
    var got = template_names()
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_the_built_in_pins_are_the_text_of_pins_txt() raises:
    var on_disk = _file("pins.txt")
    assert_true(on_disk.byte_length() > 0)
    assert_equal(BUILT_IN, on_disk)


def test_a_name_that_is_not_a_template_is_refused_and_a_changed_copy_differs() raises:
    var refused = False
    try:
        _ = template_text("nothing.service")
    except e:
        refused = String(e).find("nothing.service").or_else(-1) >= 0
    assert_true(refused)
    assert_false(template_text("slice") + " " == _file("templates/slice"))
    assert_false(String("x") + BUILT_IN == _file("pins.txt"))


def main() raises:
    test_every_embedded_template_is_the_text_of_its_file()
    test_the_templates_are_the_eleven_files_of_the_crate()
    test_the_built_in_pins_are_the_text_of_pins_txt()
    test_a_name_that_is_not_a_template_is_refused_and_a_changed_copy_differs()
    print("test_embedded: PASS")
