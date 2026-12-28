# The container flags, ported from crates/js-agent/tests/agent/cli_runtime/settings.rs: `--container-bin`,
# `--container-user`, `--container-host`, `--container-pull`, `--container-tmp-size`,
# `--container-add-host`, `--actions-cgroup` and `--container-subuid`, each checked when the agent starts,
# and the user of every slot. The runtime's own file is written by the test into a scratch directory and
# the executable bit is set with `fchmodat`, so no program of the machine is looked at.
#
# Not ported: the start of the whole agent over a scripted host (`container_flags_are_checked_when_the_
# agent_starts`: the agent's flag parser is another package); a bin path that is not UTF-8 (a Mojo
# `String` cannot hold one); `CrunPlan` and the crun builders of settings.rs (step J17).
#
# Catches: a bare `docker` found on whatever `PATH` the agent inherited, a container that runs as root,
# a scratch directory the container's user cannot write, two slots that share a user, a slot id outside
# a job's user namespace, an engine on another machine (`tcp://`, `ssh://`), a size or pull policy that is
# checked and then ignored, a container flag silently accepted without `--container-bin`, a
# `host-gateway` entry that lets the engine resolve a magic word, an unbounded add-host list, and a
# control group path that reaches `--cgroup-parent` as another flag.

from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat

from js_agent_core.slots import SLOTS
from js_agent_engine.settings import (
    ADD_HOST_MAX,
    DEFAULT_TMP_SIZE,
    DEFAULT_USER,
    Flags,
    Pull,
    Settings,
    SettingsError,
    UidGid,
)


def _write(path: String, text: String, mode: Int) raises:
    with open(path, "w") as f:
        f.write(text)
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise Error("test: chmod failed for '" + path + "': " + String(e))


struct _Dir(Movable):
    var root: String
    var exec: String

    def __init__(out self) raises:
        self.root = realpath(mkdtemp())
        self.exec = self.root + "/docker"
        _write(self.exec, "#!/bin/sh\n", 0o755)


def _bin() raises -> String:
    return _Dir().exec


def _new_said(bin: String, user: Optional[String]) -> String:
    try:
        _ = Settings.new(bin, user)
    except e:
        return e.message.copy()
    return String("accepted")


def _plain() raises SettingsError -> Settings:
    var bin = String()
    try:
        bin = _bin()
    except e:
        raise SettingsError(String(e))
    return Settings.new(bin, None)


def test_the_runtime_is_an_absolute_path_to_an_executable_file() raises:
    var dir = _Dir()
    var plain = dir.root + "/plain"
    _write(plain, "#!/bin/sh\n", 0o644)
    var not_absolute = String("--container-bin: not an absolute UTF-8 path")
    var missing = String("--container-bin: not an executable file")
    assert_equal(_new_said("docker", None), not_absolute)
    assert_equal(_new_said("bin/docker", None), not_absolute)
    assert_equal(_new_said(dir.root + "/nonexistent", None), missing)
    assert_equal(_new_said(dir.root, None), missing, "a directory is not an executable file")
    assert_equal(_new_said(plain, None), missing, "a file without an execute bit")
    var ok = Settings.new(dir.exec, None)
    assert_equal(ok.bin(), dir.exec)
    assert_equal(ok.user(), String(DEFAULT_USER))
    assert_equal(String(DEFAULT_USER), "1000:1000")
    assert_false(Bool(ok.host()))
    assert_true(ok.pull() == Pull.NEVER)
    assert_equal(ok.tmp_size(), String(DEFAULT_TMP_SIZE))
    assert_equal(ok.tmp_size(), "64m")
    assert_false(Bool(ok.chown_scratch()))
    assert_false(Bool(ok.subuid()))
    assert_equal(len(ok.add_hosts()), 0)


def test_the_container_user_is_not_root_and_is_written_canonically() raises:
    var bin = _bin()
    var refused = String("--container-user: not <uid>:<gid> of a user that is not root")
    var bad: List[String] = [
        "0:0", "0:1", "1:0", "1000", "1000:", ":1000", "root:root", "a:1", "1:b", "-1:1", "1:2:3", "",
        "1000:1000 ",
    ]
    for user in bad:
        assert_equal(_new_said(bin, Optional[String](user.copy())), refused, user)
    assert_equal(Settings.new(bin, String("1000:2000")).user(), "1000:2000")
    assert_equal(Settings.new(bin, String("+7:8")).user(), "7:8", "written canonically")


def test_the_scratch_must_be_writable_by_the_container_user() raises:
    var bin = _bin()
    var root = Settings.new(bin, String("2000:3000")).with_agent(0, 0)
    assert_true(root.chown_scratch().value() == UidGid(2000, 3000))
    var root_default = Settings.new(bin, None).with_agent(0, 0)
    assert_true(root_default.chown_scratch().value() == UidGid(1000, 1000))
    var own = Settings.new(bin, String("1000:1000")).with_agent(1000, 1000)
    assert_false(Bool(own.chown_scratch()), "nothing to give away")
    assert_false(Bool(Settings.new(bin, None).with_agent(1000, 1000).chown_scratch()))

    var users: List[Optional[String]] = [String("1000:2000"), String("2000:1000"), String("1000:1000"), None]
    var uids: List[UInt32] = [1000, 1000, 1001, 1001]
    for i in range(len(users)):
        var said = String("accepted")
        try:
            _ = Settings.new(bin, users[i].copy()).with_agent(uids[i], 1000)
        except e:
            said = e.message.copy()
        var agent = String(uids[i]) + ":1000"
        assert_equal(
            said,
            "--container-user: must be " + agent + " (the agent's own uid:gid) unless the agent runs as root",
            String(i),
        )


def test_each_slot_has_its_own_ids_and_all_of_them_fit() raises:
    var bin = _bin()
    var set = Settings.new(bin, None)
    assert_true(set.slot_ids(0) == UidGid(1000, 1000))
    assert_equal(set.slot_user(0), "1000:1000")
    assert_true(set.slot_ids(1) == UidGid(1001, 1001))
    assert_equal(set.slot_user(2), "1002:1002")
    var last = SLOTS - 1
    assert_true(set.slot_ids(last) == UidGid(1000 + last, 1000 + last))
    assert_true(set.slot_ids(last).uid < 65_536)
    var other = Settings.new(bin, String("2000:3000"))
    assert_true(other.slot_ids(5) == UidGid(2005, 3005), "the gid keeps its own base")
    assert_equal(other.slot_user(5), "2005:3005")

    var top = UInt32(65_536) - SLOTS
    var bases: List[String] = [
        String(top) + ":1", "1:" + String(top), String(top + 1) + ":1", "1:" + String(top + 1),
    ]
    var fits: List[Bool] = [True, True, False, False]
    for i in range(len(bases)):
        var said = String("accepted")
        try:
            _ = Settings.new(bin, bases[i].copy()).with_subuid("jobmap")
        except e:
            said = e.message.copy()
        if fits[i]:
            assert_equal(said, "accepted", bases[i])
        else:
            assert_equal(
                said,
                "--container-user: the uid and the gid are the first slot's ids, and each of the 4096 slots takes"
                " the next ids, so both must be at most 61440 to stay below 65536, the ids of a job's user"
                " namespace",
                bases[i],
            )


def _host_said(host: String) raises -> String:
    try:
        _ = _plain().with_host(host)
    except e:
        return e.message.copy()
    return String("accepted")


def test_the_engine_host_is_a_socket_on_this_host() raises:
    var refused = String(
        "--container-host: only a unix:///<path> socket on this host is accepted: the post-job checks read this"
        " host, and a job on another one would pass them all"
    )
    var long = "unix:///" + String("h") * 250
    var bad: List[String] = [
        "", "unix://", "unix:///", "tcp://", "ssh://", "tcp://127.0.0.1:2375", "tcp://localhost:2375",
        "ssh://user@host", "http://h", "unix://relative", "unix://remote-host/run/engine.sock",
        "/run/engine.sock", "unix:///run/a b", "unix:///run/a\nb", "unix:///run/hé", long + "x",
    ]
    for host in bad:
        assert_equal(_host_said(host), refused, host)
    var good: List[String] = ["unix:///run/engine.sock", String(long[byte=0:256])]
    for host in good:
        var ok = _plain().with_host(host)
        assert_equal(ok.host().value(), host)
    assert_false(Bool(_plain().with_host(None).host()))


def test_the_pull_policy_and_the_tmp_size() raises:
    assert_equal(_plain().with_pull(String("never")).pull().as_str(), "never")
    assert_true(_plain().with_pull(String("missing")).pull() == Pull.MISSING)
    assert_equal(_plain().with_pull(String("missing")).pull().as_str(), "missing")
    var bad_pulls: List[String] = ["", "always", "Never", "never ", "if-not-present"]
    for text in bad_pulls:
        var said = String("accepted")
        try:
            _ = _plain().with_pull(text)
        except e:
            said = e.message.copy()
        assert_equal(said, "--container-pull: not never or missing", text)
    var sizes: List[String] = ["1k", "64m", "2g", "999999999g"]
    for text in sizes:
        assert_equal(_plain().with_tmp_size(text).tmp_size(), text)
    var bad_sizes: List[String] = [
        "", "m", "0m", "64", "64M", "1.5g", "-1m", "64mb", "1000000000g", " 1m",
    ]
    for text in bad_sizes:
        var said = String("accepted")
        try:
            _ = _plain().with_tmp_size(text)
        except e:
            said = e.message.copy()
        assert_equal(said, "--container-tmp-size: not a size such as 64m", text)
    assert_true(_plain().with_pull(None).pull() == Pull.NEVER)
    assert_equal(_plain().with_tmp_size(None).tmp_size(), "64m")


def _flags_said(flags: Flags) -> String:
    try:
        _ = Settings.from_flags(flags, 1000, 1000)
    except e:
        return e.message.copy()
    return String("accepted")


def test_the_container_flags_need_the_runtime() raises:
    var none = Flags()
    assert_false(Bool(Settings.from_flags(none, 1000, 1000)))
    var no_bin = String("the container flags need --container-bin")
    var alone = List[Flags]()
    var user = Flags()
    user.user = String("1:1")
    alone.append(user^)
    var host = Flags()
    host.host = String("unix:///run/engine.sock")
    alone.append(host^)
    var pull = Flags()
    pull.pull = String("never")
    alone.append(pull^)
    var tmp = Flags()
    tmp.tmp_size = String("1g")
    alone.append(tmp^)
    var add = Flags()
    add.add_hosts = ["store.example:192.0.2.10"]
    alone.append(add^)
    var cgroup = Flags()
    cgroup.actions_cgroup = String("/sys/fs/cgroup/jobs.slice")
    alone.append(cgroup^)
    var subuid = Flags()
    subuid.subuid = String("jobmap")
    alone.append(subuid^)
    for flags in alone:
        assert_equal(_flags_said(flags), no_bin)

    var bin = _bin()
    var on = Flags()
    on.bin = bin.copy()
    on.user = String("1000:1000")
    on.host = String("unix:///run/engine.sock")
    on.pull = String("missing")
    on.tmp_size = String("128m")
    on.add_hosts = ["store.example:192.0.2.10"]
    on.subuid = String("jobmap")
    var set = Settings.from_flags(on, 1000, 1000).value().copy()
    assert_equal(set.user(), "1000:1000")
    assert_equal(set.host().value(), "unix:///run/engine.sock")
    assert_true(set.pull() == Pull.MISSING)
    assert_equal(set.tmp_size(), "128m")
    assert_equal(set.add_hosts()[0], "store.example:192.0.2.10")
    assert_false(Bool(set.chown_scratch()))
    assert_equal(set.subuid().value(), "jobmap")
    assert_true(set.uid().is_mapped())

    var root = Flags()
    root.bin = bin.copy()
    root.user = String("5:6")
    root.subuid = String("jobmap")
    assert_true(Settings.from_flags(root, 0, 0).value().chown_scratch().value() == UidGid(5, 6))

    var wrong = List[Flags]()
    var bad_host = Flags()
    bad_host.bin = bin.copy()
    bad_host.host = String("nope")
    wrong.append(bad_host^)
    var bad_pull = Flags()
    bad_pull.bin = bin.copy()
    bad_pull.pull = String("nope")
    wrong.append(bad_pull^)
    var bad_tmp = Flags()
    bad_tmp.bin = bin.copy()
    bad_tmp.tmp_size = String("nope")
    wrong.append(bad_tmp^)
    var only_bin = Flags()
    only_bin.bin = bin.copy()
    wrong.append(only_bin^)
    for flags in wrong:
        assert_false(_flags_said(flags) == "accepted")


def test_the_containers_need_a_subordinate_user_below_65536() raises:
    var bin = _bin()
    var flags = Flags()
    flags.bin = bin.copy()
    assert_equal(
        _flags_said(flags),
        "--container-subuid: required with --container-bin: every job runs in a user namespace mapped onto that"
        " user's subordinate ids",
    )
    var names: List[String] = ["", "a b", "a:b", "a\nb", "ü"]
    for name in names:
        var f = Flags()
        f.bin = bin.copy()
        f.subuid = name.copy()
        assert_equal(_flags_said(f), "--container-subuid: not a user name", name)
    var outside: List[String] = ["65536:1", "1:65536", "61441:1", "1:61441", "65535:65535"]
    for user in outside:
        var f = Flags()
        f.bin = bin.copy()
        f.subuid = String("jobmap")
        f.user = user.copy()
        assert_true(_flags_said(f).startswith("--container-user: the uid and the gid"), user)
    var edge = Flags()
    edge.bin = bin.copy()
    edge.subuid = String("jobmap")
    edge.user = String("61440:61440")
    assert_true(Settings.from_flags(edge, 0, 0).value().chown_scratch().value() == UidGid(61440, 61440))
    var plain = Settings.new(bin, None)
    assert_false(Bool(plain.subuid()))
    assert_false(plain.uid().is_mapped())


def test_errors_name_their_flag() raises:
    var bin = _bin()
    assert_true(_new_said("docker", None).startswith("--container-bin"))
    assert_true(_new_said("/nonexistent/docker", None).startswith("--container-bin"))
    assert_true(_new_said(bin, String("0:0")).startswith("--container-user"))
    assert_true(_host_said("nope").startswith("--container-host"))
    var said = String()
    try:
        _ = Settings.new(bin, None).with_actions_cgroup(String("/etc"))
    except e:
        said = e.message.copy()
    assert_equal(
        said,
        "--actions-cgroup: not an absolute path of letters, digits, '.', '_', '-' and '@' components below"
        " /sys/fs/cgroup",
    )


def _add_hosts_said(entries: List[String]) -> String:
    try:
        _ = _plain().with_add_hosts(entries)
    except e:
        return e.message.copy()
    return String("accepted")


def test_add_host_entries_are_checked() raises:
    var entries: List[String] = ["Store.Example:192.0.2.10", "kbf:2001:DB8:0:0:0:0:0:1"]
    var kept = _plain().with_add_hosts(entries).add_hosts()
    assert_equal(len(kept), 2)
    assert_equal(kept[0], "store.example:192.0.2.10")
    assert_equal(kept[1], "kbf:2001:db8::1", "the address is written back canonically")
    assert_equal(len(_plain().with_add_hosts(List[String]()).add_hosts()), 0)
    var refused = String(
        "--container-add-host: not <dns-name>:<ip> (an IPv4 or IPv6 address), or a name given twice"
    )
    var bad: List[String] = [
        "store:host-gateway", "host-gateway:192.0.2.1", "store:example.com", "store:192.0.2.0/24",
        "store:[2001:db8::1]", "store", ":192.0.2.1", "a_b:192.0.2.1", "-a:192.0.2.1", "a-:192.0.2.1",
        "a..b:192.0.2.1", "a b:192.0.2.1", "a:192.0.2.1:80",
        String("a") * 250 + ".example:192.0.2.1", String("a") * 64 + ":192.0.2.1",
    ]
    for entry in bad:
        var one: List[String] = [entry.copy()]
        assert_equal(_add_hosts_said(one), refused, entry)
    var twice: List[String] = ["a:192.0.2.1", "A:192.0.2.2"]
    assert_equal(_add_hosts_said(twice), refused)
    var many = List[String]()
    for n in range(ADD_HOST_MAX + 1):
        many.append("h" + String(n) + ":192.0.2.1")
    var allowed = List[String]()
    for n in range(ADD_HOST_MAX):
        allowed.append(many[n].copy())
    assert_equal(_add_hosts_said(allowed), "accepted")
    assert_equal(_add_hosts_said(many), "--container-add-host: at most 16 entries")
    assert_equal(ADD_HOST_MAX, 16)


def _cgroup_said(path: String) raises -> String:
    try:
        _ = _plain().with_actions_cgroup(path)
    except e:
        return e.message.copy()
    return String("accepted")


def test_the_actions_cgroup_is_a_plain_path_below_the_cgroup_mount() raises:
    var paths: List[String] = [
        "/sys/fs/cgroup/jobscheduler.slice", "/sys/fs/cgroup/jobs", "/sys/fs/cgroup/system.slice/js-actions.slice",
        "/sys/fs/cgroup/user@1000.service/a_b-c.d",
    ]
    var parents: List[String] = [
        "jobscheduler.slice", "/jobs", "/system.slice/js-actions.slice", "/user@1000.service/a_b-c.d",
    ]
    for i in range(len(paths)):
        var set = _plain().with_actions_cgroup(paths[i])
        assert_equal(set.actions_cgroup().value(), paths[i])
        assert_equal(set.cgroup_parent().value(), parents[i], paths[i])
    var refused = String(
        "--actions-cgroup: not an absolute path of letters, digits, '.', '_', '-' and '@' components below"
        " /sys/fs/cgroup"
    )
    var bad: List[String] = [
        "/sys/fs/cgroup", "/sys/fs/cgroup/", "/sys/fs/cgroupx/a", "/sys/fs/other/a", "/proc/self", "cgroup/a",
        "/sys/fs/cgroup/../etc", "/sys/fs/cgroup/a/../b", "/sys/fs/cgroup/a//b", "/sys/fs/cgroup/./a",
        "/sys/fs/cgroup/a/", "/sys/fs/cgroup/a b", "/sys/fs/cgroup/a,b", "/sys/fs/cgroup/-x",
        "/sys/fs/cgroup/" + String("a") * 256,
    ]
    for path in bad:
        assert_equal(_cgroup_said(path), refused, path)
    var none = _plain().with_actions_cgroup(None)
    assert_false(Bool(none.actions_cgroup()))
    assert_false(Bool(none.cgroup_parent()))


def main() raises:
    test_the_runtime_is_an_absolute_path_to_an_executable_file()
    test_the_container_user_is_not_root_and_is_written_canonically()
    test_the_scratch_must_be_writable_by_the_container_user()
    test_each_slot_has_its_own_ids_and_all_of_them_fit()
    test_the_engine_host_is_a_socket_on_this_host()
    test_the_pull_policy_and_the_tmp_size()
    test_the_container_flags_need_the_runtime()
    test_the_containers_need_a_subordinate_user_below_65536()
    test_errors_name_their_flag()
    test_add_host_entries_are_checked()
    test_the_actions_cgroup_is_a_plain_path_below_the_cgroup_mount()
    print("test_engine_settings: PASS")
