# =============================================================================
# test_job_shapes.mojo: what holds in every shape of a job's profile: the
# floor last, the devices, the process information, and the read denies with
# their link and clone denies.
#
# Ports these tests of crates/js-mac-pool/tests/job_profile.rs, in its order:
# the_floor_is_last_in_every_job_shape,
# a_job_writes_no_device_but_dev_null_and_its_own_descriptors,
# a_job_is_denied_other_processes_information_before_its_own_is_allowed,
# read_denies_follow_every_allow_but_a_mount_grants_in_every_job_shape,
# every_read_deny_also_denies_links_and_clones_in_every_job_shape and
# a_mount_grant_at_or_above_a_read_deny_is_refused.
#
# Differences from the Rust tests: the shapes of a job (trees none, empty or two,
# with and without a read-write mount) are listed by `shapes`, and `Some(trees)`
# is an `Optional[MountTrees]`.
#
# Tests with no Rust counterpart: a_fence_deny_is_never_spelled_into_the_text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import AbsPath, Caps, MountGrant, MountTrees, Narrowing, Net, Policy, PolicyError, Profile, ReadModel, SlotLayout
from js_mac_pool.testing import (
    FENCE,
    FLOOR_TEXT,
    TREE_A,
    TREE_B,
    count_of,
    find_in,
    job,
    job_trees,
    lines_of,
    param_pairs,
    path,
    ports,
    position_of,
    profile_of,
    rw_mount,
    strs,
    u16s,
)


def _tree_options() raises -> List[Optional[MountTrees]]:
    """None, no tree, and two trees."""
    var out = List[Optional[MountTrees]]()
    out.append(Optional[MountTrees]())
    out.append(Optional[MountTrees](job_trees(strs())))
    out.append(Optional[MountTrees](job_trees(strs(TREE_A, TREE_B))))
    return out^


def _mount_options() raises -> List[List[MountGrant]]:
    var none = List[MountGrant]()
    var one = List[MountGrant]()
    one.append(rw_mount())
    var out = List[List[MountGrant]]()
    out.append(none^)
    out.append(one^)
    return out^


def _fenced(var layout: SlotLayout) raises -> SlotLayout:
    """`layout` with the privacy fence as read denies."""
    var places = FENCE()
    for i in range(len(places)):
        layout.read_denies.append(path(places[i]))
    return layout^


def test_the_floor_is_last_in_every_job_shape() raises:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.with_ports(ports(u16s(1))))
    nets.append(Net.loopback())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.remote(ports(u16s(80, 443, 8980))))
    nets.append(Net.on())
    var trees = _tree_options()
    var mounts = _mount_options()
    for n in range(len(nets)):
        for t in range(len(trees)):
            for m in range(len(mounts)):
                var profile = profile_of(job(trees[t].copy(), mounts[m].copy()), nets[n].copy())
                var text = profile.text()
                assert_true(text.endswith(FLOOR_TEXT), String(nets[n]) + ":\n" + text)
                assert_true(
                    "(deny file-mount)\n(deny process-info* (target others))\n" in text,
                    String(nets[n]) + ":\n" + text,
                )
                assert_equal(count_of(text, "(deny mach-register)"), 1)


def test_a_job_writes_no_device_but_dev_null_and_its_own_descriptors() raises:
    var grant = String(
        '(allow file-write* (subpath (param "RUN")) (literal "/dev/null") (subpath "/dev/fd"))\n'
    )
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.loopback())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    var mounts = _mount_options()
    for n in range(len(nets)):
        for m in range(len(mounts)):
            var layout = job(Optional[MountTrees](job_trees(strs(TREE_A))), mounts[m].copy())
            var text = profile_of(layout^, nets[n].copy()).text()
            assert_equal(count_of(text, grant), 1, String(nets[n]) + ":\n" + text)
            assert_false("/dev/zero" in text, text)
            assert_false("/dev/tty" in text, text)
            assert_false('(subpath "/dev")' in text, text)


def test_a_job_is_denied_other_processes_information_before_its_own_is_allowed() raises:
    var deny = String("(deny process-info* (target others))\n")
    var allow = String("(allow process-info* (target self) (target same-sandbox))\n")
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.loopback())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    var sets = List[Optional[MountTrees]]()
    sets.append(Optional[MountTrees]())
    sets.append(Optional[MountTrees](job_trees(strs(TREE_A, TREE_B))))
    for n in range(len(nets)):
        for s in range(len(sets)):
            var mounts = List[MountGrant]()
            mounts.append(rw_mount())
            var text = profile_of(job(sets[s].copy(), mounts^), nets[n].copy()).text()
            assert_equal(count_of(text, deny), 1, String(nets[n]) + ":\n" + text)
            assert_equal(count_of(text, allow), 1, String(nets[n]) + ":\n" + text)
            assert_equal(find_in(text, allow) - deny.byte_length(), find_in(text, deny), "the allow follows the deny:\n" + text)


def _read_and_link_nets() raises -> List[Net]:
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.loopback())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    return nets^


def _sets() raises -> List[Optional[MountTrees]]:
    var sets = List[Optional[MountTrees]]()
    sets.append(Optional[MountTrees]())
    sets.append(Optional[MountTrees](job_trees(strs(TREE_A, TREE_B))))
    return sets^


def test_read_denies_follow_every_allow_but_a_mount_grants_in_every_job_shape() raises:
    var nets = _read_and_link_nets()
    var sets = _sets()
    var mounts = _mount_options()
    var fence = FENCE()
    for n in range(len(nets)):
        for s in range(len(sets)):
            for m in range(len(mounts)):
                var layout = _fenced(job(sets[s].copy(), mounts[m].copy()))
                var profile = profile_of(layout^, nets[n].copy())
                var lines = lines_of(profile.text())
                var last_allow = -1
                for i in range(len(lines)):
                    if lines[i].startswith("(allow file-") and not ('(param "GR_' in lines[i]):
                        last_allow = i
                assert_true(last_allow >= 0, "the job folder's grant")
                for i in range(len(fence)):
                    var deny = '(deny file-read* (subpath (param "RD_' + String(i) + '")))'
                    assert_true(position_of(lines, deny) > last_allow, String(nets[n]) + " " + deny + ":\n" + profile.text())
                var named = List[String]()
                for i in range(len(profile.params())):
                    if profile.params()[i].name.startswith("RD_"):
                        named.append(profile.params()[i].value)
                assert_true(named == fence)
                assert_false("com.apple.TCC" in profile.text())


def test_every_read_deny_also_denies_links_and_clones_in_every_job_shape() raises:
    var nets = _read_and_link_nets()
    var sets = _sets()
    var mounts = _mount_options()
    var fence = FENCE()
    for n in range(len(nets)):
        for s in range(len(sets)):
            for m in range(len(mounts)):
                var layout = _fenced(job(sets[s].copy(), mounts[m].copy()))
                var profile = profile_of(layout^, nets[n].copy())
                var text = profile.text()
                var lines = lines_of(text)
                var first_grant = -1
                for i in range(len(lines)):
                    if first_grant < 0 and lines[i].startswith("(allow file-read*") and '(param "GR_' in lines[i]:
                        first_grant = i
                var last_link_deny = 0
                for i in range(len(fence)):
                    var read = '(deny file-read* (subpath (param "RD_' + String(i) + '")))'
                    var link = '(deny file-link file-clone (subpath (param "RD_' + String(i) + '")))'
                    var found = List[Int]()
                    for at in range(len(lines)):
                        if lines[at] == link:
                            found.append(at)
                    assert_equal(len(found), 1, String(nets[n]) + " " + link + ":\n" + text)
                    var read_at = position_of(lines, read)
                    assert_true(read_at >= 0 and read_at < found[0], String(nets[n]) + " " + link + ":\n" + text)
                    if first_grant >= 0:
                        assert_true(found[0] < first_grant, String(nets[n]) + " " + link + ":\n" + text)
                    if found[0] > last_link_deny:
                        last_link_deny = found[0]
                # Only a mount grant gives links and clones back after the denies, and only for what it grants.
                for at in range(last_link_deny, len(lines)):
                    var line = lines[at]
                    if line.startswith("(allow file-link") or line.startswith("(allow file-clone"):
                        assert_true(
                            line.startswith('(allow file-link file-clone (subpath (param "GR_'),
                            String(nets[n]) + ":\n" + text,
                        )
                var mount_links = 0
                for at in range(len(lines)):
                    if lines[at].startswith('(allow file-link file-clone (subpath (param "GR_'):
                        mount_links += 1
                var granted = 0
                for i in range(len(profile.params())):
                    if profile.params()[i].name.startswith("GR_"):
                        granted += 1
                assert_equal(mount_links, granted)


def _mount_refusal(var layout: SlotLayout) raises -> Optional[PolicyError]:
    try:
        _ = Policy.base(layout^, Caps(Net.off(), ReadModel.Open))
    except e:
        return Optional[PolicyError](e^)
    return None


def _fence_layout(at: String) raises -> SlotLayout:
    var mounts = List[MountGrant]()
    mounts.append(MountGrant(path(at), False, True))
    return _fenced(job(Optional[MountTrees](), mounts^))


def test_a_mount_grant_at_or_above_a_read_deny_is_refused() raises:
    var above = List[String]()
    above.append("/Library")
    above.append("/Library/Application Support/com.apple.TCC")
    above.append("/Library/Preferences/com.apple.TimeMachine.plist")
    above.append("/System/Volumes/Data")
    for i in range(len(above)):
        var refused = _mount_refusal(_fence_layout(above[i]))
        assert_true(Bool(refused), above[i])
        assert_true(refused.value() == PolicyError.mount_over_read_deny(), above[i])
    var fine = List[String]()
    fine.append("/Library/Application Support/com.apple.TCC/below")
    fine.append("/Library/Application Support/com.apple.TCCx")
    fine.append("/Library/Preferences/other.plist")
    for i in range(len(fine)):
        assert_false(Bool(_mount_refusal(_fence_layout(fine[i]))), fine[i])
    var work = List[MountGrant]()
    work.append(MountGrant(path("/Volumes/work"), False, True))
    var mounted = Policy.base(job(Optional[MountTrees](), work^), Caps(Net.off(), ReadModel.Open))
    var narrowing = Narrowing()
    narrowing.deny_read.append(path("/Volumes/work/state"))
    var refused = PolicyError.not_allow_model()
    try:
        _ = mounted.narrowed(narrowing^)
    except e:
        refused = e^
    assert_true(refused == PolicyError.mount_over_read_deny())
    assert_equal(String(PolicyError.mount_over_read_deny()), "a mount grant holds a read-denied path")


def test_a_fence_deny_is_never_spelled_into_the_text() raises:
    var layout = _fenced(job(Optional[MountTrees](), List[MountGrant]()))
    var profile = profile_of(layout^, Net.off())
    var fence = FENCE()
    for i in range(len(fence)):
        assert_false(fence[i] in profile.text(), fence[i])
    assert_equal(len(param_pairs(profile)), 1 + len(fence))
    assert_equal(count_of(profile.text(), "RD_0"), 5)


def main() raises:
    test_the_floor_is_last_in_every_job_shape()
    test_a_job_writes_no_device_but_dev_null_and_its_own_descriptors()
    test_a_job_is_denied_other_processes_information_before_its_own_is_allowed()
    test_read_denies_follow_every_allow_but_a_mount_grants_in_every_job_shape()
    test_every_read_deny_also_denies_links_and_clones_in_every_job_shape()
    test_a_mount_grant_at_or_above_a_read_deny_is_refused()
    test_a_fence_deny_is_never_spelled_into_the_text()
    print("test_job_shapes: PASS")
