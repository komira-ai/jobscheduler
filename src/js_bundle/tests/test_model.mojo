# =============================================================================
# test_model.mojo: the in-memory tree an extraction builds before it writes,
# and the walker that judges every symlink against it.
#
# The Rust `Tree` is crate-private and its tests run through the extractor
# (crates/js-bundle/tests/unpack_hostile.rs); here the model is called
# directly with the same cases:
#   duplicate_and_case_colliding_paths_are_refused,
#   a_child_before_its_parent_is_refused,
#   a_symlink_made_earlier_in_the_archive_is_not_written_through (the model's half),
#   a_symlink_that_leaves_the_tree_is_refused,
#   a_symlink_that_stays_inside_is_admitted,
#   a_symlink_chain_that_climbs_through_another_symlink_is_refused,
#   the_walker_follows_the_kernel_through_dangling_files_and_loops,
#   a_tree_that_costs_the_walker_too_much_is_refused and
#   a_tree_model_past_its_cap_is_refused.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    DEFAULT_MODEL_BYTES,
    EntryDefect,
    LinkDefect,
    MAX_HOPS,
    MODEL_ENTRY_OVERHEAD,
    Node,
    Tree,
    TreeRefusal,
    WALK_BASE_STEPS,
    WALK_STEPS_PER_LINK,
)
from js_bundle._testing import rep


def _roomy() -> Tree:
    return Tree(DEFAULT_MODEL_BYTES)


def _add_refusal(mut tree: Tree, path: String, node: Node) raises -> TreeRefusal:
    """The refusal of `add`; raises `Error` when the entry is admitted."""
    try:
        tree.add(path, node)
    except e:
        return e.copy()
    raise Error("admitted " + path)


def _links_refusal(tree: Tree) raises -> TreeRefusal:
    """The refusal of `check_links`; raises `Error` when every link passes."""
    try:
        tree.check_links()
    except e:
        return e.copy()
    raise Error("every link passed")


def _entry(path: String, defect: EntryDefect) -> TreeRefusal:
    return TreeRefusal.entry(path, defect)


def test_the_constants_are_the_documented_numbers() raises:
    assert_equal(MAX_HOPS, 8)
    assert_equal(WALK_BASE_STEPS, UInt64(65536))
    assert_equal(WALK_STEPS_PER_LINK, UInt64(64))
    assert_equal(MODEL_ENTRY_OVERHEAD, UInt64(192))


def test_a_path_that_appears_twice_is_refused() raises:
    var tree = _roomy()
    tree.add("a", Node.file())
    assert_true(_add_refusal(tree, "a", Node.file()) == _entry("a", EntryDefect.Duplicate))
    var other = _roomy()
    other.add("a", Node.dir())
    assert_true(_add_refusal(other, "a", Node.file()) == _entry("a", EntryDefect.Duplicate))


def test_a_path_that_differs_only_in_ascii_case_is_refused() raises:
    var tree = _roomy()
    tree.add("a", Node.file())
    assert_true(_add_refusal(tree, "A", Node.file()) == _entry("A", EntryDefect.CaseCollision))
    var nested = _roomy()
    nested.add("d", Node.dir())
    nested.add("d/X", Node.file())
    assert_true(_add_refusal(nested, "d/x", Node.file()) == _entry("d/x", EntryDefect.CaseCollision))
    # the same path stays a duplicate, not a collision
    assert_true(_add_refusal(nested, "d/X", Node.file()) == _entry("d/X", EntryDefect.Duplicate))


def test_an_entry_needs_an_earlier_directory_as_its_parent() raises:
    var tree = _roomy()
    assert_true(_add_refusal(tree, "d/f", Node.file()) == _entry("d/f", EntryDefect.ParentMissing))
    tree.add("a", Node.dir())
    assert_true(_add_refusal(tree, "a/b/c", Node.file()) == _entry("a/b/c", EntryDefect.ParentMissing))
    tree.add("f", Node.file())
    assert_true(_add_refusal(tree, "f/x", Node.file()) == _entry("f/x", EntryDefect.ParentNotDirectory))
    tree.add("link", Node.link("../outside"))
    assert_true(_add_refusal(tree, "link/pwned", Node.file()) == _entry("link/pwned", EntryDefect.ParentNotDirectory))
    tree.add("a/ok", Node.file())


def test_a_symlink_that_leaves_the_tree_is_refused() raises:
    var rows = List[Tuple[String, String]]()
    rows.append(("link", "../outside"))
    rows.append(("d/link", "../.."))
    rows.append(("d/up", "../../x"))
    for row in rows:
        var tree = _roomy()
        tree.add("d", Node.dir())
        tree.add(row[0], Node.link(row[1]))
        assert_true(_links_refusal(tree) == TreeRefusal.link(row[0], LinkDefect.Escapes), row[0])


def test_a_symlink_that_stays_inside_is_admitted() raises:
    var tree = _roomy()
    tree.add("d", Node.dir())
    tree.add("f", Node.file())
    tree.add("d/up", Node.link(".."))
    tree.add("d/f", Node.link("../f"))
    tree.check_links()


def test_a_chain_that_climbs_through_another_symlink_is_refused() raises:
    var first = _roomy()
    first.add("d", Node.dir())
    first.add("d/s", Node.link(".."))
    first.check_links()
    var tree = _roomy()
    tree.add("d", Node.dir())
    tree.add("d/s", Node.link(".."))
    tree.add("t", Node.link("d/s/.."))
    assert_true(_links_refusal(tree) == TreeRefusal.link("t", LinkDefect.Escapes))


def test_the_first_failing_link_in_path_order_is_the_one_named() raises:
    var tree = _roomy()
    tree.add("b", Node.link("../x"))
    tree.add("a", Node.link("../y"))
    assert_true(_links_refusal(tree) == TreeRefusal.link("a", LinkDefect.Escapes))


def test_the_walker_follows_the_kernel_through_dangling_files_and_loops() raises:
    var dangling_ok = _roomy()
    dangling_ok.add("a", Node.link("missing/x"))
    dangling_ok.check_links()
    var to_file = _roomy()
    to_file.add("f", Node.file())
    to_file.add("s", Node.link("f"))
    to_file.check_links()
    var here = _roomy()
    here.add("here", Node.link("."))
    here.check_links()

    var dangling = _roomy()
    dangling.add("a", Node.link("missing/.."))
    assert_true(_links_refusal(dangling) == TreeRefusal.link("a", LinkDefect.Dangling))
    var through_file = _roomy()
    through_file.add("f", Node.file())
    through_file.add("s", Node.link("f/x"))
    assert_true(_links_refusal(through_file) == TreeRefusal.link("s", LinkDefect.NotDirectory))
    var loop = _roomy()
    loop.add("a", Node.link("b"))
    loop.add("b", Node.link("a"))
    assert_true(_links_refusal(loop) == TreeRefusal.link("a", LinkDefect.TooManyHops))


def _chain(hops: Int) raises -> Tree:
    """`l0 -> l1 -> ... -> f` with `hops` links on a file `f`."""
    var tree = _roomy()
    tree.add("f", Node.file())
    for i in range(hops):
        var next = String("f")
        if i + 1 != hops:
            next = "l" + String(i + 1)
        tree.add("l" + String(i), Node.link(next))
    return tree^


def test_a_chain_of_nine_links_passes_and_ten_do_not() raises:
    _chain(9).check_links()
    var long = _chain(10)
    var refusal = _links_refusal(long)
    assert_true(refusal.kind == TreeRefusal.LINK)
    assert_true(refusal.link_defect == LinkDefect.TooManyHops)
    assert_equal(refusal.path_text, "l0")


def _costly_target() -> String:
    return rep("a/../", 190) + "a"


def test_a_tree_that_costs_the_walker_too_much_is_refused() raises:
    var under = _roomy()
    under.add("a", Node.dir())
    for i in range(100):
        under.add("l" + rep("0", 3 - String(i).byte_length()) + String(i), Node.link(_costly_target()))
    under.check_links()
    var over = _roomy()
    over.add("a", Node.dir())
    for i in range(300):
        over.add("l" + rep("0", 3 - String(i).byte_length()) + String(i), Node.link(_costly_target()))
    var refusal = _links_refusal(over)
    assert_true(refusal.kind == TreeRefusal.LINK)
    assert_true(refusal.link_defect == LinkDefect.OverBudget)


def test_the_model_has_a_byte_cap_of_its_own() raises:
    var tight = Tree(20)
    assert_true(_add_refusal(tight, "aaaa", Node.dir()) == _entry("aaaa", EntryDefect.ModelTooLarge))
    # short names still cost the per-entry overhead: two entries fit 400 bytes, three do not
    var small = Tree(400)
    small.add("a", Node.dir())
    small.add("b", Node.dir())
    assert_true(_add_refusal(small, "c", Node.dir()) == _entry("c", EntryDefect.ModelTooLarge))
    # a target is charged once: 192 + 2 * 1 + 90 for the link, after 192 + 2 * 4 for the directory
    var with_link = Tree(20)
    assert_true(
        _add_refusal(with_link, "l", Node.link(rep("t", 90))) == _entry("l", EntryDefect.ModelTooLarge)
    )
    var exact = Tree(192 + 2 * 4 + 192 + 2 * 1 + 90)
    exact.add("aaaa", Node.dir())
    exact.add("l", Node.link(rep("t", 90)))
    var one_less = Tree(192 + 2 * 4 + 192 + 2 * 1 + 90 - 1)
    one_less.add("aaaa", Node.dir())
    assert_true(_add_refusal(one_less, "l", Node.link(rep("t", 90))) == _entry("l", EntryDefect.ModelTooLarge))


def main() raises:
    test_the_constants_are_the_documented_numbers()
    test_a_path_that_appears_twice_is_refused()
    test_a_path_that_differs_only_in_ascii_case_is_refused()
    test_an_entry_needs_an_earlier_directory_as_its_parent()
    test_a_symlink_that_leaves_the_tree_is_refused()
    test_a_symlink_that_stays_inside_is_admitted()
    test_a_chain_that_climbs_through_another_symlink_is_refused()
    test_the_first_failing_link_in_path_order_is_the_one_named()
    test_the_walker_follows_the_kernel_through_dangling_files_and_loops()
    test_a_chain_of_nine_links_passes_and_ten_do_not()
    test_a_tree_that_costs_the_walker_too_much_is_refused()
    test_the_model_has_a_byte_cap_of_its_own()
    print("test_model: PASS")
