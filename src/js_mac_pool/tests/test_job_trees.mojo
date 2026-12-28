# =============================================================================
# test_job_trees.mojo: the profile of a native job with trees on the store's
# mount: a golden per shape, the order of the trees' rule, and what refuses a
# tree or a mount grant.
#
# Ports these tests of crates/js-mac-pool/tests/job_profile.rs, in its order:
# a_job_with_two_trees_matches_its_golden,
# a_job_that_names_outbound_ports_matches_its_golden,
# a_job_with_trees_and_ports_matches_its_golden,
# a_job_reads_its_own_tree_and_not_another_on_the_same_mount,
# nothing_below_the_mount_is_executable_even_the_jobs_own_tree,
# a_job_without_trees_reads_nothing_on_the_mount,
# a_tree_not_strictly_below_the_mount_root_is_refused_by_its_path,
# a_tree_list_over_the_bound_is_refused_and_repeats_count_once,
# a_mount_grant_over_the_trees_root_is_refused and
# trees_are_refused_under_the_allow_read_model.
#
# The golden files are the Rust crate's (crates/js-mac-pool/tests/goldens/job_*.sb);
# BUCK stages them under `golden/`.
#
# Tests with no Rust counterpart: a_trees_error_is_a_value.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import AbsPath, Caps, MAX_LISTED, MountGrant, MountTrees, Net, Policy, PolicyError, ReadModel, TreesError
from js_mac_pool.testing import (
    JOB,
    MOUNT_ROOT,
    OUT,
    TREE_A,
    TREE_B,
    count_of,
    find_in,
    golden,
    job,
    job_trees,
    lines_of,
    param_pairs,
    strs,
    path,
    ports,
    position_of,
    profile_of,
    u16s,
)


def _trees_refusal(root: AbsPath, list: List[AbsPath]) raises -> TreesError:
    try:
        _ = MountTrees.new(root, list)
    except e:
        return e^
    raise Error("the trees were accepted")


def _params(list: List[String]) -> String:
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += "|"
        out += list[i]
    return out^


def test_a_job_with_two_trees_matches_its_golden() raises:
    var profile = profile_of(job(Optional[MountTrees](job_trees(strs(TREE_B, TREE_A))), List[MountGrant]()), Net.off())
    assert_equal(profile.text(), golden("job_trees.sb"))
    assert_equal(
        _params(param_pairs(profile)),
        "RUN=" + JOB + "|MOUNT=" + MOUNT_ROOT + "|MT_0=" + TREE_A + "|MT_1=" + TREE_B,
    )


def test_a_job_that_names_outbound_ports_matches_its_golden() raises:
    var profile = profile_of(
        job(Optional[MountTrees](), List[MountGrant]()), Net.remote(ports(u16s(8980, 443)))
    )
    assert_equal(profile.text(), golden("job_remote.sb"))
    assert_equal(_params(param_pairs(profile)), "RUN=" + JOB)


def test_a_job_with_trees_and_ports_matches_its_golden() raises:
    var profile = profile_of(
        job(Optional[MountTrees](job_trees(strs(TREE_A, TREE_B))), List[MountGrant]()),
        Net.remote(ports(u16s(443, 8980))),
    )
    assert_equal(profile.text(), golden("job_all.sb"))
    assert_equal(
        _params(param_pairs(profile)),
        "RUN=" + JOB + "|MOUNT=" + MOUNT_ROOT + "|MT_0=" + TREE_A + "|MT_1=" + TREE_B,
    )


def test_a_job_reads_its_own_tree_and_not_another_on_the_same_mount() raises:
    var profile = profile_of(job(Optional[MountTrees](job_trees(strs(TREE_A))), List[MountGrant]()), Net.off())
    var text = profile.text()
    var deny = find_in(text, '(deny file-read* (subpath (param "MOUNT")))')
    var allow = find_in(text, '(allow file-read* (subpath (param "MT_0")))')
    var walk = find_in(text, '(allow file-read-metadata (path-ancestors (param "MT_0")))')
    assert_true(deny >= 0 and allow >= 0 and walk >= 0, text)
    assert_true(deny < allow, text)
    assert_true(deny < walk, text)
    assert_false("MT_1" in text, text)
    var values = List[String]()
    for i in range(len(profile.params())):
        values.append(profile.params()[i].value)
    assert_equal(_params(values), JOB + "|" + MOUNT_ROOT + "|" + TREE_A)
    for i in range(len(values)):
        assert_true(values[i] != TREE_B)


def test_nothing_below_the_mount_is_executable_even_the_jobs_own_tree() raises:
    var profile = profile_of(job(Optional[MountTrees](job_trees(strs(TREE_A, TREE_B))), List[MountGrant]()), Net.off())
    var text = profile.text()
    var lines = lines_of(text)
    var exec_at = position_of(lines, '(deny process-exec* (subpath (param "MOUNT")))')
    var map_at = position_of(lines, '(deny file-map-executable (subpath (param "MOUNT")))')
    var grant = position_of(lines, '(allow file-read* (subpath (param "MT_0")))')
    assert_true(exec_at >= 0 and map_at >= 0 and grant >= 0, text)
    assert_true(exec_at < grant and map_at < grant, text)
    assert_false("(allow process-exec" in text, text)
    assert_false("(allow file-map-executable" in text, text)


def test_a_job_without_trees_reads_nothing_on_the_mount() raises:
    var profile = profile_of(job(Optional[MountTrees](job_trees(strs())), List[MountGrant]()), Net.off())
    assert_true('(deny file-read* (subpath (param "MOUNT")))\n(deny network*)' in profile.text())
    assert_equal(_params(param_pairs(profile)), "RUN=" + JOB + "|MOUNT=" + MOUNT_ROOT)


def _refused_tree(tree: String) raises -> TreesError:
    var list = List[AbsPath]()
    list.append(path(TREE_A))
    list.append(path(tree))
    return _trees_refusal(path(MOUNT_ROOT), list^)


def test_a_tree_not_strictly_below_the_mount_root_is_refused_by_its_path() raises:
    assert_true(_refused_tree(MOUNT_ROOT) == TreesError.is_root(MOUNT_ROOT))
    var others = List[String]()
    others.append("/Volumes/store/fsx/t")
    others.append("/Volumes/store")
    others.append("/Volumes/other/t")
    for i in range(len(others)):
        assert_true(_refused_tree(others[i]) == TreesError.not_below(others[i], MOUNT_ROOT), others[i])
    assert_equal(String(TreesError.is_root(MOUNT_ROOT)), "the tree /Volumes/store/fs is the mount root itself")
    assert_equal(
        String(_refused_tree("/Volumes/store/fsx/t")),
        "the tree /Volumes/store/fsx/t is not below the mount root /Volumes/store/fs",
    )


def _many_trees(n: Int) raises -> List[AbsPath]:
    var out = List[AbsPath]()
    for i in range(n):
        out.append(path(MOUNT_ROOT + "/t/" + String(i)))
    return out^


def test_a_tree_list_over_the_bound_is_refused_and_repeats_count_once() raises:
    _ = MountTrees.new(path(MOUNT_ROOT), _many_trees(MAX_LISTED))
    assert_true(_trees_refusal(path(MOUNT_ROOT), _many_trees(MAX_LISTED + 1)) == TreesError.too_many())
    assert_equal(String(TreesError.too_many()), "too many trees")
    var twice_list = List[AbsPath]()
    twice_list.append(path(TREE_A))
    twice_list.append(path(TREE_A))
    var twice = MountTrees.new(path(MOUNT_ROOT), twice_list^)
    var profile = profile_of(job(Optional[MountTrees](twice^), List[MountGrant]()), Net.off())
    assert_equal(count_of(profile.text(), "MT_"), 2)


def _grant(at: String) raises -> MountGrant:
    return MountGrant(path(at), True, False)


def test_a_mount_grant_over_the_trees_root_is_refused() raises:
    var overlapping = List[String]()
    overlapping.append(MOUNT_ROOT)
    overlapping.append("/Volumes/store")
    overlapping.append(TREE_B)
    overlapping.append("/Volumes/store/fs/other")
    for i in range(len(overlapping)):
        var mounts = List[MountGrant]()
        mounts.append(_grant(overlapping[i]))
        var layout = job(Optional[MountTrees](job_trees(strs(TREE_A))), mounts^)
        var refused = PolicyError.not_allow_model()
        try:
            _ = Policy.base(layout^, Caps(Net.off(), ReadModel.Open))
        except e:
            refused = e^
        assert_true(refused == PolicyError.mount_over_trees(), overlapping[i])
    var beside = List[MountGrant]()
    beside.append(_grant(OUT))
    _ = Policy.base(
        job(Optional[MountTrees](job_trees(strs(TREE_A))), beside^), Caps(Net.off(), ReadModel.Open)
    )
    assert_equal(String(PolicyError.mount_over_trees()), "a mount grant overlaps the trees' mount root")


def test_trees_are_refused_under_the_allow_read_model() raises:
    var layout = job(Optional[MountTrees](job_trees(strs(TREE_A))), List[MountGrant]())
    var refused = PolicyError.not_allow_model()
    try:
        _ = Policy.base(layout^, Caps(Net.off(), ReadModel.Allow))
    except e:
        refused = e^
    assert_true(refused == PolicyError.trees_need_open_model())
    assert_equal(String(PolicyError.trees_need_open_model()), "trees on a mount need the open read model")


def test_a_trees_error_is_a_value() raises:
    assert_true(TreesError.too_many() == TreesError.too_many())
    assert_true(TreesError.too_many() != TreesError.is_root("/a"))
    assert_true(TreesError.is_root("/a") != TreesError.is_root("/b"))
    assert_true(TreesError.not_below("/a", "/b") != TreesError.not_below("/a", "/c"))
    var trees = job_trees(strs(TREE_B, TREE_A))
    assert_equal(trees.root().as_str(), MOUNT_ROOT)
    assert_equal(len(trees.trees()), 2)
    assert_equal(trees.trees()[0].as_str(), TREE_A)
    assert_true(trees == job_trees(strs(TREE_A, TREE_B)))
    assert_true(trees != job_trees(strs(TREE_A)))


def main() raises:
    test_a_job_with_two_trees_matches_its_golden()
    test_a_job_that_names_outbound_ports_matches_its_golden()
    test_a_job_with_trees_and_ports_matches_its_golden()
    test_a_job_reads_its_own_tree_and_not_another_on_the_same_mount()
    test_nothing_below_the_mount_is_executable_even_the_jobs_own_tree()
    test_a_job_without_trees_reads_nothing_on_the_mount()
    test_a_tree_not_strictly_below_the_mount_root_is_refused_by_its_path()
    test_a_tree_list_over_the_bound_is_refused_and_repeats_count_once()
    test_a_mount_grant_over_the_trees_root_is_refused()
    test_trees_are_refused_under_the_allow_read_model()
    test_a_trees_error_is_a_value()
    print("test_job_trees: PASS")
