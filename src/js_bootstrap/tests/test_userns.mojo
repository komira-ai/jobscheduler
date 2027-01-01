# =============================================================================
# test_userns.mojo: the user the jobs' ids are mapped onto, through the rendered
# script: the agent refuses to start with `--container-bin` and without
# `--container-subuid`, and refuses a range that is too small, begins at 0 or
# overlaps a host id, so the script makes the user, the entries and the daemon's
# remap before the agent's unit exists.
#
# The port of crates/js-lease-server/tests/network/userns.rs and of the constants
# and the merge of crates/js-lease-server/src/bootstrap/userns.rs:
#   - the_agent_unit_passes_the_subuid_user
#   - the_entry_is_one_range_of_65536_in_both_files
#   - the_section_is_pinned_exactly
#   - the_daemon_is_restarted_under_the_remap_before_the_agent
# Not ported:
#   - the_agents_docker_rule_accepts_the_entry: it feeds the entry to the Rust
#     agent's `Mapping::read_exact`. The Mojo agent's rule is js_agent_engine's
#     `subid` module; a test here would make this pure package depend on the
#     agent. The part of the test that is this package's, the lines the script
#     writes to each id file, is `test_both_id_files_get_the_entry_and_nothing_else`.
# Added: the constants, and the text of the merge as `userns_merge()` returns it.
#
# What differs from the Rust tests: the plan's network steps are none (the
# default mode describes none); `render(plan, Fill::Mask)` is `render_masked`;
# `SUBID_START` and `SUBID_COUNT` are `Int`s.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bootstrap import (
    DAEMON_JSON,
    SUBID_COUNT,
    SUBID_START,
    SUBID_USER,
    render_masked,
    userns_merge,
)
from js_elastic import (
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    HostName,
    SchedulerId,
)

comptime _ENTRY: StaticString = "js-jobs:2000000000:65536"


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _script() raises -> String:
    """The masked script of a plan with no network steps."""
    var prep = List[BootStep]()
    var args = List[String]()
    args.append("apt-get")
    args.append("install")
    args.append("-y")
    args.append("curl")
    prep.append(BootStep.Run(args^))
    var plan = BootPlan(
        agent=Artifact(
            url="https://sched.example.org:7301/v1/bootstrap/agent/x86_64",
            sha256=_digest(0xAB),
        ),
        scheduler_url="https://sched.example.org:7301",
        pool="gpu",
        host=HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1")),
        host_prep=prep^,
        network=List[BootStep](),
    )
    return render_masked(plan)


def _count(text: String, needle: String) -> Int:
    """How many times `needle` occurs in `text`, not overlapping."""
    var n = 0
    var at = text.find(needle).or_else(-1)
    while at >= 0:
        n += 1
        at = text.find(needle, at + needle.byte_length()).or_else(-1)
    return n


def _at(script: String, needle: String) raises -> Int:
    """Where `needle` is in `script`; raises when it is not."""
    var at = script.find(needle).or_else(-1)
    if at < 0:
        raise Error("not in the script: " + needle)
    return at


def _section(script: String) raises -> String:
    """The lines of the script from the user namespace heading to the network heading."""
    return String(
        script[
            byte = _at(script, "# container user namespace\n") : _at(script, "# network\n")
        ]
    )


def _expected_section() -> String:
    """The whole user namespace section, pinned character for character: the
    check (which makes a missing id file, mode 0644), the constant `python3 -I`
    merge into `daemon.json`, the user, both entries and the restart. A change to
    any line, including a dropped or reordered one, is a change to this text."""
    return """# container user namespace
for f in /etc/subuid /etc/subgid; do test -e "$f" || install -m 0644 /dev/null "$f"; awk -F: -v u=js-jobs -v lo=2000000000 -v hi=2000065536 '/^#/ { next } $1 == u || ($2 + 0 < hi + 0 && $2 + $3 > lo + 0) { bad = 1 } END { exit bad }' "$f" || { echo "bootstrap: $f is unreadable, holds an entry for js-jobs, or holds one overlapping 2000000000:65536" >&2; exit 1; }; done
mkdir -p /etc/docker
python3 -I - <<'PY'
import json, os, sys
path = "/etc/docker/daemon.json"
user = "js-jobs"
try:
    with open(path) as f:
        text = f.read()
except FileNotFoundError:
    text = ""
conf = json.loads(text) if text.strip() else {}
if not isinstance(conf, dict):
    sys.exit("bootstrap: " + path + " is not a JSON object")
if conf.get("userns-remap", user) != user:
    sys.exit("bootstrap: " + path + " already sets userns-remap to " + str(conf["userns-remap"]))
conf["userns-remap"] = user
tmp = path + ".js-tmp"
with open(tmp, "w") as f:
    json.dump(conf, f, indent=2)
    f.write("\\n")
os.chmod(tmp, 0o644)
os.rename(tmp, path)
PY
useradd --system --no-create-home --shell /usr/sbin/nologin js-jobs
printf '%s\\n' js-jobs:2000000000:65536 >> /etc/subuid
printf '%s\\n' js-jobs:2000000000:65536 >> /etc/subgid
systemctl restart docker.service
"""


def test_the_constants_of_the_user_namespace() raises:
    """Asserts the user, the first id, the count and the daemon's file. Catches a
    constant that changes without the machine's files changing with it."""
    assert_equal(String(SUBID_USER), "js-jobs")
    assert_equal(SUBID_START, 2000000000)
    assert_equal(SUBID_COUNT, 65536)
    assert_equal(String(DAEMON_JSON), "/etc/docker/daemon.json")


def test_the_agent_unit_passes_the_subuid_user() raises:
    """Asserts that the agent's unit passes `--container-subuid` with the user
    the script made, once: without the flag the agent refuses to start and no
    launched host starts. Catches a unit that omits or repeats the flag, or a
    user the script does not make."""
    var script = _script()
    var exec_line = String("")
    var lines = script.split("\n")
    for i in range(len(lines)):
        if lines[i].startswith("ExecStart=/usr/local/bin/js-agent"):
            exec_line = String(lines[i])
            break
    assert_true(exec_line.byte_length() > 0, script)
    assert_equal(_count(exec_line, "--container-subuid"), 1, exec_line)
    assert_true(
        ("--container-subuid " + String(SUBID_USER) + " ") in exec_line, exec_line
    )
    assert_true(
        (
            "useradd --system --no-create-home --shell /usr/sbin/nologin "
            + String(SUBID_USER)
            + "\n"
        )
        in script
    )


def test_the_entry_is_one_range_of_65536_in_both_files() raises:
    """Asserts the entry the agent's start-up check accepts: the same entry in
    both id files, exactly one range of exactly 65536 ids, not from 0, ending far
    below the largest id, and in a high region neither `useradd`'s login users
    (from 100000) nor LXD's conventional `root:1000000:1000000000` reaches.
    Catches a range the agent would refuse on a live host."""
    var script = _script()
    assert_equal(SUBID_COUNT, 65536)
    assert_true(
        SUBID_START >= 1001000000,
        "the start is inside the range LXD conventionally gives root (1000000 to 1001000000)",
    )
    assert_true(SUBID_START + SUBID_COUNT < 4294967295 - 65536)
    var files = List[String]()
    files.append("/etc/subuid")
    files.append("/etc/subgid")
    for i in range(len(files)):
        var line = String(
            "printf '%s\\n' " + String(SUBID_USER) + ":" + String(SUBID_START)
            + ":" + String(SUBID_COUNT) + " >> " + files[i] + "\n"
        )
        assert_equal(_count(script, line), 1, line)


def test_both_id_files_get_the_entry_and_nothing_else() raises:
    """Asserts that the script appends exactly the one entry to each id file and
    appends to no other file, so the file the agent reads holds one range for the
    user. Catches a second entry, or an entry for another user."""
    var script = _script()
    assert_equal(_count(script, " >> /etc/subuid\n"), 1)
    assert_equal(_count(script, " >> /etc/subgid\n"), 1)
    var entry = String(_ENTRY)
    assert_true(("printf '%s\\n' " + entry + " >> /etc/subuid\n") in script)
    assert_true(("printf '%s\\n' " + entry + " >> /etc/subgid\n") in script)
    assert_equal(
        String(SUBID_USER) + ":" + String(SUBID_START) + ":" + String(SUBID_COUNT),
        entry,
    )


def test_the_section_is_pinned_exactly() raises:
    """Asserts the whole section as text: the daemon's remap is merged by the
    constant heredoc, no `chmod` or drop-in line is left, and nothing derived at
    run time is in it. Catches any change to a line of the section."""
    var script = _script()
    assert_equal(_section(script), _expected_section())
    assert_false("dockerd" in script)
    assert_false("docker.service.d" in script)


def test_the_merge_is_the_constant_python_script_with_the_user_in_it() raises:
    """Asserts that the merge names the daemon's file and the user, leaves no
    placeholder, and is the text the script's heredoc holds. Catches a merge with
    the placeholder of the user left in it, or one that differs from what the
    script runs."""
    var merge = userns_merge()
    assert_true("path = \"/etc/docker/daemon.json\"\n" in merge, merge)
    assert_true("user = \"js-jobs\"\n" in merge, merge)
    assert_false("@USER@" in merge, merge)
    assert_true(merge.endswith("os.rename(tmp, path)\n"), merge)
    var script = _script()
    assert_true(("python3 -I - <<'PY'\n" + merge + "PY\n") in script)


def test_the_daemon_is_restarted_under_the_remap_before_the_agent() raises:
    """Asserts the order: the check, then the daemon configuration (which can
    refuse), then the user, then both id lines, then the restart, then the
    network steps and the agent's unit. Catches a user or an entry made before
    the check that can refuse, or a restart before the entries."""
    var script = _script()
    var entry = String(SUBID_USER) + ":" + String(SUBID_START) + ":" + String(SUBID_COUNT)
    var order = List[String]()
    order.append("# container user namespace\n")
    order.append(
        "for f in /etc/subuid /etc/subgid; do test -e \"$f\" || install -m 0644 /dev/null \"$f\"; awk"
    )
    order.append("mkdir -p /etc/docker\n")
    order.append("python3 -I - <<'PY'\n")
    order.append("\nPY\n")
    order.append(
        "useradd --system --no-create-home --shell /usr/sbin/nologin "
        + String(SUBID_USER)
        + "\n"
    )
    order.append(entry + " >> /etc/subuid\n")
    order.append(entry + " >> /etc/subgid\n")
    order.append("systemctl restart docker.service\n")
    order.append("# network\n")
    order.append("cat > /etc/systemd/system/js-agent.service")
    var places = List[Int]()
    for i in range(len(order)):
        places.append(_at(script, order[i]))
    for i in range(len(places) - 1):
        assert_true(places[i] < places[i + 1], order[i] + " is not before " + order[i + 1])


def main() raises:
    test_the_constants_of_the_user_namespace()
    test_the_agent_unit_passes_the_subuid_user()
    test_the_entry_is_one_range_of_65536_in_both_files()
    test_both_id_files_get_the_entry_and_nothing_else()
    test_the_section_is_pinned_exactly()
    test_the_merge_is_the_constant_python_script_with_the_user_in_it()
    test_the_daemon_is_restarted_under_the_remap_before_the_agent()
