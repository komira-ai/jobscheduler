# =============================================================================
# test_adopt_checks.mojo: the checks that decide whether a lease of an earlier
# process is adopted, over sidecars built in memory and directories made for
# the test: the fields, the labels, the scratch directory, the cgroup (its
# earlier layout too), the places, and the helpers that read the host
# (`is_dir`, `in_cgroup`, `named_in`) and compare paths.
#
# Ports: the tests of crates/js-agent/src/crun/adopt_tests.rs
#   a_running_sidecar_with_a_field_missing_is_refused_naming_it,
#   labels_that_disagree_with_the_record_are_refused_naming_the_key,
#   a_process_is_found_in_a_cgroup_or_below_it_and_nowhere_else,
#   only_a_real_directory_is_a_directory,
#   the_names_a_scan_gives_are_the_entries_with_the_marker_less_the_marker and
#   a_scratch_directory_is_the_runs_own_by_name_and_by_place;
# and from crates/js-agent/tests/crun_stand_in/earlier_layout.rs
#   a_recorded_cgroup_that_is_not_a_lease_cgroup_of_an_earlier_layout_is_refused
#   and the accept half of a_run_in_the_cgroup_of_an_earlier_layout_is_adopted_there;
# and the order of `places` from
#   every_check_of_an_adoption_can_fail_and_the_lease_is_removed_with_its_reason
#   (crates/js-agent/tests/crun_stand_in/adopt.rs).
#
# Differences from the Rust tests: the entries and directories are built by
# `js_agent_crun.fake.Node`, whose tree is the layout the fixtures name
# (leases beside the runs, cgroups under `js.slice/actions`); the checks raise
# a `Refused` that holds the reason, so the tests compare reasons, not texts;
# the path helpers are tested by themselves (the Rust ones are `Path`'s). Not
# ported: a directory whose name is not UTF-8 (a Mojo `String` holds UTF-8).
#
# Catches: see the line before each test.
# =============================================================================

from std.os import makedirs, symlink
from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.adopt_checks import Refused, agree, fields_of, lease_cgroup, places, scratch_fits
from js_agent_crun.fake import Node
from js_agent_crun.labels import (
    LABEL_AGENT,
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from js_agent_crun.ledger_types import Booked, Entry, Reason
from js_agent_crun.paths import (
    file_name,
    file_stem,
    in_cgroup,
    is_dir,
    join_path,
    named_in,
    parent_of,
    removed,
    same_path,
    strip_prefix,
)


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _fields_why(entry: Entry) -> String:
    """`ok`, or the text of the reason `fields_of` refuses `entry` with."""
    try:
        _ = fields_of(entry)
        return "ok"
    except e:
        return String(e.reason)


def _agree_why(entry: Entry) -> String:
    """`ok`, or the text of the reason `agree` refuses `entry` with."""
    try:
        var fields = fields_of(entry)
        agree(entry, fields)
        return "ok"
    except e:
        return String(e.reason)


def _places_why(node: Node, entry: Entry) -> String:
    """`ok`, or the text of the reason `places` refuses `entry` with."""
    try:
        var fields = fields_of(entry)
        _ = places(node.layout(), entry, fields)
        return "ok"
    except e:
        return String(e.reason)


def _without(entry: Entry, which: Int) -> Entry:
    """`entry` with its `which`th version 2 field taken away."""
    var broken = entry.copy()
    if which == 0:
        broken.allocation = None
    elif which == 1:
        broken.booked = None
    elif which == 2:
        broken.started_wall_ms = None
    elif which == 3:
        broken.wall_ms = None
    elif which == 4:
        broken.lease_dir = None
    elif which == 5:
        broken.cgroup = None
    elif which == 6:
        broken.scratch = None
    elif which == 7:
        broken.exit_record = None
    elif which == 8:
        broken.image_digest = None
    else:
        broken.supervisor = None
    return broken^


# Catches: an adoption that goes on with a field of the sidecar missing (a part of the record that was never written
# would be read as a default): each of the ten fields left out is refused with its name, first missing first.
def test_a_running_sidecar_with_a_field_missing_is_refused_naming_it() raises:
    var node = Node()
    var entry = node.entry("r1")
    assert_equal(_fields_why(entry), "ok", "every field is there")
    var names: List[String] = [
        "lease id",
        "booking",
        "start",
        "wall-time limit",
        "lease directory",
        "cgroup",
        "scratch directory",
        "exit record",
        "image",
        "supervisor",
    ]
    for which in range(len(names)):
        assert_equal(
            _fields_why(_without(entry, which)),
            String(Reason.inconsistent("its " + names[which] + " is not recorded")),
            names[which],
        )
    var none = _without(_without(entry, 9), 3)
    assert_equal(_fields_why(none), "its record does not hold: its wall-time limit is not recorded", "the first that is missing")
    node.remove()


# Catches: an adoption of a run whose labels are not the ones its record says it was made with (the lifecycle books a run
# by its labels): each of the nine labels changed, or left out, is refused with its key, and a disk label with no disk
# booked is refused until it is gone.
def test_labels_that_disagree_with_the_record_are_refused_naming_the_key() raises:
    var node = Node()
    var entry = node.entry("r1")
    assert_equal(_agree_why(entry), "ok")
    var keys = List[String]()
    keys.append(String(LABEL_RUN))
    keys.append(String(LABEL_LEASE))
    keys.append(String(LABEL_AGENT))
    keys.append(String(LABEL_WALL_MS))
    keys.append(String(LABEL_CPU_MILLIS))
    keys.append(String(LABEL_MEMORY_BYTES))
    keys.append(String(LABEL_DISK_BYTES))
    keys.append(String(LABEL_GPUS))
    keys.append(String(LABEL_SLOT))
    for i in range(len(keys)):
        var changed = entry.copy()
        _ = changed.labels.insert(keys[i].copy(), "other")
        var want = String(Reason.inconsistent("the label " + keys[i] + " disagrees with the record"))
        assert_equal(_agree_why(changed), want, "changed " + keys[i])
        var gone = entry.copy()
        _ = gone.labels.remove(keys[i])
        assert_equal(_agree_why(gone), want, "removed " + keys[i])
    var no_disk = entry.copy()
    var booked = no_disk.booked.value().copy()
    booked.disk_bytes = None
    no_disk.booked = Optional[Booked](booked^)
    assert_equal(
        _agree_why(no_disk),
        String(Reason.inconsistent("the label " + String(LABEL_DISK_BYTES) + " disagrees with the record")),
        "a label for no booking",
    )
    _ = no_disk.labels.remove(String(LABEL_DISK_BYTES))
    assert_equal(_agree_why(no_disk), "ok", "neither is there")
    var no_gpus = entry.copy()
    var none_booked = no_gpus.booked.value().copy()
    none_booked.gpus = List[UInt32]()
    no_gpus.booked = Optional[Booked](none_booked^)
    assert_equal(
        _agree_why(no_gpus),
        String(Reason.inconsistent("the label " + String(LABEL_GPUS) + " disagrees with the record")),
        "no GPU booked but the label names two",
    )
    _ = no_gpus.labels.insert(String(LABEL_GPUS), "")
    assert_equal(_agree_why(no_gpus), "ok", "an empty booking needs the label there and empty")
    node.remove()


# Catches: a container whose init is not in the lease's cgroup being taken for the lease's: the pid is found in the
# `cgroup.procs` of the cgroup itself or of one below it, however deep, and not found in a cgroup that lists others,
# lists nothing, has no file, or has a link where a child is.
def test_a_process_is_found_in_a_cgroup_or_below_it_and_nowhere_else() raises:
    var node = Node()
    var root = node.root
    makedirs(root + "/top", exist_ok=True)
    _write(root + "/top/cgroup.procs", "1\n2\n")
    makedirs(root + "/deep/a/b", exist_ok=True)
    _write(root + "/deep/a/b/cgroup.procs", "40\n41\n")
    _write(root + "/deep/a/cgroup.procs", "")
    makedirs(root + "/other", exist_ok=True)
    _write(root + "/other/cgroup.procs", "9\n")
    makedirs(root + "/bare", exist_ok=True)
    _write(root + "/top/not-a-cgroup", "41\n")
    symlink(root + "/deep", root + "/other/link")
    assert_true(in_cgroup(root + "/top", 2))
    assert_false(in_cgroup(root + "/top", 3))
    assert_true(in_cgroup(root + "/deep", 41))
    assert_false(in_cgroup(root + "/deep", 9))
    assert_false(in_cgroup(root + "/bare", 1))
    assert_false(in_cgroup(root + "/missing", 1))
    assert_false(in_cgroup(root + "/other", 40), "a link is not followed")
    node.remove()


# Catches: a directory check that follows a link (a lease directory replaced by a link would be adopted): a directory is
# one, a link to it, a file and a missing path are not.
def test_only_a_real_directory_is_a_directory() raises:
    var node = Node()
    var root = node.root
    makedirs(root + "/real", exist_ok=True)
    _write(root + "/file", "x")
    symlink(root + "/real", root + "/link")
    assert_true(is_dir(root + "/real"))
    assert_false(is_dir(root + "/file"), "file")
    assert_false(is_dir(root + "/link"), "link")
    assert_false(is_dir(root + "/missing"), "missing")
    node.remove()


# Catches: a scan for the leases nothing records that takes names it should not: only the entries that start with the
# marker give a run id (what follows it), whether they are directories or not, and a directory that cannot be listed
# gives none.
def test_the_names_a_scan_gives_are_the_entries_with_the_marker_less_the_marker() raises:
    var node = Node()
    var root = node.root
    makedirs(root + "/scan", exist_ok=True)
    makedirs(root + "/scan/.lease-js-x-r1", exist_ok=True)
    makedirs(root + "/scan/.lease-js-x-r2", exist_ok=True)
    makedirs(root + "/scan/js-x-r3", exist_ok=True)
    _write(root + "/scan/other", "")
    var runs = named_in(root + "/scan", ".lease-js-x-")
    assert_equal(len(runs), 2)
    assert_equal(runs[0], "r1")
    assert_equal(runs[1], "r2")
    assert_equal(len(named_in(root + "/none", "js-")), 0, "an unlistable directory")
    node.remove()


# Catches: a run adopted on a scratch directory that is not its own (the job would be handed another run's files): the
# directory must be named for the run and, when the leases are made beside the runs, be in the same directory as the
# lease.
def test_a_scratch_directory_is_the_runs_own_by_name_and_by_place() raises:
    var runs = Optional[String]("/runs")
    assert_true(scratch_fits("/runs/r1", "r1", None))
    assert_true(scratch_fits("/elsewhere/r1", "r1", None))
    assert_false(scratch_fits("/runs/r2", "r1", None))
    assert_true(scratch_fits("/runs/r1", "r1", runs))
    assert_false(scratch_fits("/elsewhere/r1", "r1", runs))
    assert_false(scratch_fits("/runs/r2", "r1", runs))
    assert_true(scratch_fits("/runs//r1/", "r1", Optional[String]("/runs/.")), "components, not text")
    assert_false(scratch_fits("/runs/..", "r1", None), "a name that ends in `..` is no name")


# Catches: two paths compared as text (a doubled or a trailing slash, a `.` component) or a `..` resolved (a lease
# directory outside the runs taken for one inside): the comparison is by components and resolves nothing, and the parts
# of a path are read as Rust's `Path` reads them.
def test_paths_are_compared_by_components_and_resolve_nothing() raises:
    assert_true(same_path("/a//b/./c/", "/a/b/c"))
    assert_false(same_path("/a/b/../c", "/a/c"))
    assert_false(same_path("/a/b", "a/b"))
    assert_equal(file_name("/a/b/").value(), "b")
    assert_false(Bool(file_name("/")))
    assert_false(Bool(file_name("/a/..")))
    assert_equal(parent_of("/a/b").value(), "/a")
    assert_equal(parent_of("/a").value(), "/")
    assert_false(Bool(parent_of("/")))
    assert_equal(parent_of("a").value(), "")
    assert_equal(file_stem("/x/js-x-r4.json"), "js-x-r4")
    assert_equal(file_stem("/x/.json"), ".json")
    assert_equal(file_stem("/"), "")
    assert_equal(join_path("/a/", "b"), "/a/b")
    var rest = strip_prefix("/m/a/b", "/m/").value().copy()
    assert_equal(len(rest), 2)
    assert_false(Bool(strip_prefix("/m/a", "/n")))
    assert_false(Bool(strip_prefix("m/a", "/m")))
    assert_false(Bool(strip_prefix("/m", "/m/a")))


# Catches: a tree removal that follows a link out of the tree, leaves a directory behind, or fails for a path that is not
# there.
def test_a_tree_is_removed_with_its_links_left_unfollowed() raises:
    var node = Node()
    var root = node.root
    makedirs(root + "/keep", exist_ok=True)
    _write(root + "/keep/file", "x")
    makedirs(root + "/tree/a/b", exist_ok=True)
    _write(root + "/tree/a/b/file", "x")
    symlink(root + "/keep", root + "/tree/link")
    assert_false(Bool(removed(root + "/tree")))
    assert_false(is_dir(root + "/tree"))
    assert_true(is_dir(root + "/keep"), "the link's target is not followed")
    assert_false(Bool(removed(root + "/tree")), "gone is removed")
    node.remove()


# Catches: a cgroup of an earlier layout of the unit refused, or one that is not a lease cgroup accepted: the derived one
# is the layout's without a look at the host; an earlier one must be a real directory below the mount, named for the
# lease, in a cgroup named `actions`; a parent not named `actions`, a path outside the mount, another lease's leaf, a
# link, a missing directory, a `..` and the mount itself are all refused.
def test_a_recorded_cgroup_that_is_not_a_lease_cgroup_of_an_earlier_layout_is_refused() raises:
    var node = Node()
    var layout = node.layout()
    var name = node.name("r1")
    var mount = layout.mount
    var derived = lease_cgroup(layout, name, mount + "/js.slice/actions/" + name)
    assert_true(Bool(derived), "the derived cgroup needs no directory")
    assert_equal(derived.value().name(), "/js.slice/actions/" + name)
    makedirs(mount + "/old.slice/actions/" + name, exist_ok=True)
    var earlier = lease_cgroup(layout, name, mount + "/old.slice/actions/" + name)
    assert_true(Bool(earlier), "an earlier layout's cgroup")
    assert_equal(earlier.value().name(), "/old.slice/actions/" + name)
    assert_equal(earlier.value().dir(), mount + "/old.slice/actions/" + name)
    makedirs(mount + "/elsewhere/" + name, exist_ok=True)
    assert_false(Bool(lease_cgroup(layout, name, mount + "/elsewhere/" + name)), "the parent is not named actions")
    makedirs(node.root + "/outside/actions/" + name, exist_ok=True)
    assert_false(Bool(lease_cgroup(layout, name, node.root + "/outside/actions/" + name)), "outside the mount")
    makedirs(mount + "/old.slice/actions/other", exist_ok=True)
    assert_false(Bool(lease_cgroup(layout, name, mount + "/old.slice/actions/other")), "another lease's leaf")
    makedirs(mount + "/real/actions/" + name, exist_ok=True)
    symlink(mount + "/real/actions/" + name, mount + "/old.slice/actions/linked")
    assert_false(Bool(lease_cgroup(layout, "linked", mount + "/old.slice/actions/linked")), "a link")
    assert_false(Bool(lease_cgroup(layout, name, mount + "/gone.slice/actions/" + name)), "a missing directory")
    assert_false(Bool(lease_cgroup(layout, name, mount + "/old.slice/actions/../actions/" + name)), "a .. path")
    assert_false(Bool(lease_cgroup(layout, name, mount)), "the mount itself")
    assert_false(Bool(lease_cgroup(layout, name, String("/"))), "the root")
    node.remove()


# Catches: a lease whose paths are not the ones the layout names taken over, or the wrong one named: the checks run
# cgroup first, then the lease directory, the exit record and the scratch directory (not the one this agent makes), then
# the three directories (gone or a link), and a lease whose paths are all right and standing gives its cgroup.
def test_the_places_of_a_lease_are_checked_in_order() raises:
    var node = Node()
    var entry = node.entry("r1")
    assert_equal(
        _places_why(node, entry),
        String(Reason.inconsistent("the lease directory is gone or is a link")),
        "nothing made yet: the lease directory is named first",
    )
    node.stand(entry)
    assert_equal(_places_why(node, entry), "ok")
    var wrong_cgroup = entry.copy()
    wrong_cgroup.cgroup = Optional[String]("/elsewhere/" + node.name("r1"))
    wrong_cgroup.lease_dir = Optional[String]("/elsewhere/lease")
    assert_equal(
        _places_why(node, wrong_cgroup),
        String(Reason.inconsistent("the cgroup is not the one this agent makes")),
        "the cgroup is checked before the lease directory",
    )
    var wrong_lease = entry.copy()
    wrong_lease.lease_dir = Optional[String]("/elsewhere/lease")
    wrong_lease.exit_record = Optional[String]("/elsewhere/exit.json")
    assert_equal(
        _places_why(node, wrong_lease),
        String(Reason.inconsistent("the lease directory is not the one this agent makes")),
    )
    var wrong_record = entry.copy()
    wrong_record.exit_record = Optional[String]("/elsewhere/exit.json")
    wrong_record.scratch = Optional[String]("/elsewhere/r1")
    assert_equal(
        _places_why(node, wrong_record),
        String(Reason.inconsistent("the exit record is not the one this agent makes")),
    )
    var wrong_scratch = entry.copy()
    wrong_scratch.scratch = Optional[String]("/elsewhere/r1")
    assert_equal(
        _places_why(node, wrong_scratch),
        String(Reason.inconsistent("the scratch directory is not the one this agent makes")),
        "beside the runs means in the lease's directory",
    )
    _ = removed(entry.cgroup.value())
    assert_equal(
        _places_why(node, entry),
        String(Reason.inconsistent("the cgroup is gone or is a link")),
    )
    makedirs(entry.cgroup.value(), exist_ok=True)
    _ = removed(entry.scratch.value())
    symlink(node.root + "/cgroup", entry.scratch.value())
    assert_equal(
        _places_why(node, entry),
        String(Reason.inconsistent("the scratch directory is gone or is a link")),
        "a link in place of the scratch directory",
    )
    node.remove()


def main() raises:
    test_a_running_sidecar_with_a_field_missing_is_refused_naming_it()
    test_labels_that_disagree_with_the_record_are_refused_naming_the_key()
    test_a_process_is_found_in_a_cgroup_or_below_it_and_nowhere_else()
    test_only_a_real_directory_is_a_directory()
    test_the_names_a_scan_gives_are_the_entries_with_the_marker_less_the_marker()
    test_a_scratch_directory_is_the_runs_own_by_name_and_by_place()
    test_paths_are_compared_by_components_and_resolve_nothing()
    test_a_tree_is_removed_with_its_links_left_unfollowed()
    test_a_recorded_cgroup_that_is_not_a_lease_cgroup_of_an_earlier_layout_is_refused()
    test_the_places_of_a_lease_are_checked_in_order()
    print("test_adopt_checks: PASS")
