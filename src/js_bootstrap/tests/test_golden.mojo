# =============================================================================
# test_golden.mojo: the rendered script, masked, against a file: the text the
# status page shows and the text a machine runs differ only at the secret bytes,
# so the file is the contract. The host's name is a hash, so the file holds
# `<HOST>` in its place.
#
# This is the step's test "the boot script of a fixture plan": the masked render
# of the fixture plan of crates/js-lease-server/tests/network/support.rs `plan()`
# (the agent at https://sched.example.org:7301/v1/bootstrap/agent/x86_64 with the
# SHA-256 of 32 bytes 0xab, the scheduler https://sched.example.org:7301, the pool
# gpu, the host derived from the scheduler id `sched` and the acquire id
# `acquire-1`, the host prep `apt-get install -y curl`, no network steps), with the
# host's name replaced by `<HOST>`, is crates/js-lease-server/tests/network/golden/
# default_masked.sh byte for byte (BUCK `test_data`).
#
# The port of crates/js-lease-server/tests/network/golden.rs, test for test:
#   - the_default_mode_script_matches_its_golden_file
#   - the_agent_unit_restarts_always_and_has_no_restart_prevent_status (the
#     default mode's script; the Tailscale script is js_network's)
#   - the_agent_unit_names_its_roots_and_requires_the_scratch_mount
#   - the_boot_payload_unit_names_the_engine_runtime_and_its_opt_in (the text of
#     it; see below)
# and of the values of crates/js-lease-server/tests/network/packaged_unit.rs.
#
# Not ported, each with its reason:
#   - the_tailscale_script_matches_its_golden_file, the_socket_wait_follows_the_
#     daemon_and_precedes_up_and_is_bounded, tailscale_up_accepts_dns, and the
#     Tailscale half of the restart test: they render the Tailscale mode's steps,
#     which are js_network's; golden/tailscale_masked.sh is exported to it.
#   - golden/lambda_default_masked.sh (the Lambda provider's host steps): the
#     Mojo package src/js_provider_lambdalabs has not ported them (it holds no
#     `host_prep`), so there is no plan to render. It is exported to this package
#     in BUCK for the step that ports them.
#   - the part of the engine-opt-in test that parses the `ExecStart` with the Rust
#     agent's command line (`js_agent::Cli`), and the stop-timeout-covers-the-
#     drain test of packaged_unit.rs, which reads the same command line and the
#     agent's drain constants: they need the agent's parser, which this pure
#     package does not depend on.
#   - the drift tests of packaged_unit.rs (the bootstrap's unit against the file
#     packaging/js-agent/js-agent.service): the file is not exported to Buck2
#     (packaging/ has no BUCK file), so a test cannot read it. The values both
#     units must carry are pinned here as literals in
#     `test_the_agent_unit_carries_the_packaged_units_shared_settings`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bootstrap import (
    AGENT_PATH,
    GPU_TOOLKIT_HOOK_PATH,
    render_masked,
)
from js_elastic import (
    CONTAINER_BIN,
    ENGINE_OPT_IN,
    SCRATCH_ROOT,
    STATE_ROOT,
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    HostName,
    SchedulerId,
)


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _host(acquire: String) raises -> HostName:
    return HostName.derive(SchedulerId.new("sched"), AcquireId.new(acquire))


def _plan(host: HostName) raises -> BootPlan:
    """The fixture plan: no network steps, the agent, the scheduler, the pool and the host."""
    var prep = List[BootStep]()
    var args = List[String]()
    args.append("apt-get")
    args.append("install")
    args.append("-y")
    args.append("curl")
    prep.append(BootStep.Run(args^))
    return BootPlan(
        agent=Artifact(
            url="https://sched.example.org:7301/v1/bootstrap/agent/x86_64",
            sha256=_digest(0xAB),
        ),
        scheduler_url="https://sched.example.org:7301",
        pool="gpu",
        host=host.copy(),
        host_prep=prep^,
        network=List[BootStep](),
    )


def _masked(plan: BootPlan) raises -> String:
    """The masked script with the host's name replaced by `<HOST>`."""
    return render_masked(plan).replace(plan.host.as_str(), "<HOST>")


def _golden() raises -> String:
    """The golden file the Rust crate holds."""
    with open("golden/default_masked.sh", "r") as f:
        return f.read()


def _count(text: String, needle: String) -> Int:
    """How many times `needle` occurs in `text`, not overlapping."""
    var n = 0
    var at = text.find(needle).or_else(-1)
    while at >= 0:
        n += 1
        at = text.find(needle, at + needle.byte_length()).or_else(-1)
    return n


def _unit_of(script: String) raises -> String:
    """The agent's unit section of a masked script: from `[Unit]` to the `UNIT` line."""
    var open_at = script.find("cat > /etc/systemd/system/js-agent.service <<'UNIT'").or_else(-1)
    if open_at < 0:
        raise Error("no agent unit in the script")
    var start = script.find("[Unit]", open_at).or_else(-1)
    var end = script.find("\nUNIT\n", start).or_else(-1)
    if start < 0 or end < 0:
        raise Error("the agent unit is not closed")
    return String(script[byte=start:end])


def _unit_lines(unit: String) -> List[String]:
    var out = List[String]()
    var parts = unit.split("\n")
    for i in range(len(parts)):
        out.append(String(parts[i]))
    return out^


def _has(lines: List[String], line: String) -> Bool:
    for i in range(len(lines)):
        if lines[i] == line:
            return True
    return False


def _exec_start(unit: String) raises -> String:
    """The `ExecStart=` line of a unit, without the key."""
    var lines = _unit_lines(unit)
    for i in range(len(lines)):
        if lines[i].startswith("ExecStart="):
            return String(lines[i][byte = String("ExecStart=").byte_length() :])
    raise Error("no ExecStart in the unit")


def test_the_boot_script_of_a_fixture_plan() raises:
    """Asserts the whole masked script of the fixture plan, byte for byte against
    the golden file of the Rust crate: the trap first, the cleanup lists, no
    network steps, the agent checked by hash and the unit. A change to the script
    is a change to the file. Catches a line of the script that is added, dropped,
    reordered or reworded."""
    var plan = _plan(_host("acquire-1"))
    assert_equal(_masked(plan), _golden())


def test_the_script_differs_between_hosts_only_at_the_host_name() raises:
    """Asserts that the masked scripts of two hosts are the same text once the
    host's name is replaced, and that each holds its host's name where the
    golden file holds `<HOST>`, once. Catches a host name written anywhere but
    the unit's `--host-id`."""
    var one = _plan(_host("acquire-1"))
    var two = _plan(_host("acquire-2"))
    assert_true(one.host.as_str() != two.host.as_str())
    var raw_one = render_masked(one)
    var raw_two = render_masked(two)
    assert_equal(_count(raw_one, one.host.as_str()), 1)
    assert_equal(_count(raw_two, two.host.as_str()), 1)
    assert_false(two.host.as_str() in raw_one)
    assert_equal(_masked(two), _golden())


def test_the_agent_unit_restarts_always_and_has_no_restart_prevent_status() raises:
    """Asserts that the agent's unit restarts the agent always and lists no exit
    status that stops the restart (the agent exits with status 2 on purpose and
    is to be started again). The golden file pins the whole text; this names the
    two lines the agent's docs require, so a change to either fails here with its
    reason. Catches a unit whose agent stays down after an exit."""
    var unit = _unit_of(_masked(_plan(_host("acquire-1"))))
    assert_true(_has(_unit_lines(unit), "Restart=always"), unit)
    assert_false("RestartPreventExitStatus" in unit, unit)
    assert_false("SuccessExitStatus" in unit, unit)


def test_the_agent_unit_names_its_roots_and_requires_the_scratch_mount() raises:
    """Asserts that the agent's unit names the container program, the state root
    and the scratch root, requires the scratch root's mount, and that the script
    makes both roots before the unit is written: the agent does not start on a
    machine whose provider did not mount a file system under the scratch root.
    Catches a unit that starts on a machine with no scratch mount."""
    var script = _masked(_plan(_host("acquire-1")))
    var unit = _unit_of(script)
    var required = "RequiresMountsFor=" + String(SCRATCH_ROOT)
    assert_true(_has(_unit_lines(unit), required), unit)
    var exec = _exec_start(unit)
    assert_true(("--container-bin " + String(CONTAINER_BIN)) in exec, exec)
    assert_true(("--state-root " + String(STATE_ROOT)) in exec, exec)
    assert_true(("--scratch-root " + String(SCRATCH_ROOT)) in exec, exec)
    var made = script.find(
        "install -d -m 0700 -- " + String(STATE_ROOT) + " " + String(SCRATCH_ROOT)
    ).or_else(-1)
    assert_true(made >= 0, script)
    assert_true(made < script.find("cat > /etc/systemd/system/js-agent.service").or_else(-1))


def test_the_agent_unit_names_the_engine_opt_in_once_beside_the_container_bin() raises:
    """Asserts that the agent's unit names the container engine's opt-in once,
    beside `--container-bin`, and never the removed `--runtime`: without the
    opt-in the agent refuses the engine flags (exit status 2), so every machine
    the payload boots would restart its agent forever. Catches a payload that
    drops the opt-in or names the removed flag."""
    var exec = _exec_start(_unit_of(_masked(_plan(_host("acquire-1")))))
    var pair = String(ENGINE_OPT_IN) + " --container-bin " + String(CONTAINER_BIN)
    assert_equal(pair, "--allow-container-engine --container-bin /usr/bin/docker")
    assert_equal(_count(exec, pair), 1, exec)
    assert_equal(_count(exec, String(ENGINE_OPT_IN)), 1, exec)
    assert_false("--runtime" in exec, exec)


def test_the_exec_start_is_this_command_line() raises:
    """Asserts the whole `ExecStart` of the unit, with each value quoted for
    systemd and the host's name in `--host-id`, the flags in this order. Catches
    a flag added, dropped or reordered, which the agent would read differently."""
    var host = _host("acquire-1")
    var exec = _exec_start(_unit_of(render_masked(_plan(host))))
    assert_equal(
        exec,
        "/usr/local/bin/js-agent --server \"https://sched.example.org:7301\""
        " --pool \"gpu\" --host-id \"" + host.as_str() + "\""
        " --allow-container-engine --container-bin /usr/bin/docker"
        " --container-subuid js-jobs --container-pull missing"
        " --gpu-toolkit-hook /usr/local/lib/js-agent/gpu-toolkit-hook"
        " --state-root /var/lib/js-agent/state"
        " --scratch-root /var/lib/js-agent/scratch",
    )


def test_the_agent_unit_carries_the_packaged_units_shared_settings() raises:
    """Asserts the settings the bootstrap's unit shares with the packaged unit
    (packaging/js-agent/js-agent.service) at the values the packaged unit has:
    each once, the same description, the same engine ordering plus the metadata
    block's unit, the scratch mount condition, the stop timeout, the restart
    and its pace, and the install target. Catches either unit changing one of
    them without the other, such as a restart pace of 5 seconds."""
    var unit = _unit_of(_masked(_plan(_host("acquire-1"))))
    var lines = _unit_lines(unit)
    assert_equal(_count(unit, "Description="), 1)
    assert_true(_has(lines, "Description=jobscheduler agent"))
    assert_true(
        _has(lines, "After=network-online.target docker.service containerd.service")
    )
    assert_true(_has(lines, "After=js-metadata-block.service"))
    assert_true(_has(lines, "Requires=js-metadata-block.service"))
    assert_equal(_count(unit, "Wants="), 1)
    assert_true(_has(lines, "Wants=network-online.target"))
    assert_equal(_count(unit, "RequiresMountsFor="), 1)
    assert_true(_has(lines, "RequiresMountsFor=/var/lib/js-agent/scratch"))
    assert_equal(_count(unit, "ConditionPathIsMountPoint="), 1)
    assert_true(_has(lines, "ConditionPathIsMountPoint=/var/lib/js-agent/scratch"))
    assert_equal(_count(unit, "TimeoutStopSec="), 1)
    assert_true(_has(lines, "TimeoutStopSec=120"))
    assert_equal(_count(unit, "Restart="), 1)
    assert_equal(_count(unit, "RestartSec="), 1)
    assert_true(_has(lines, "RestartSec=30"))
    assert_equal(_count(unit, "WantedBy="), 1)
    assert_true(_has(lines, "WantedBy=multi-user.target"))
    assert_false("--drain-wait" in unit)
    assert_false("--stop-grace" in unit)


def test_the_agent_and_its_gpu_hook_are_installed_at_their_paths() raises:
    """Asserts where the agent and the hook go and how: the agent is fetched to
    its path, checked and made executable; the hook is a two-line script that
    runs `nvidia-container-cli info`, mode 0700, in a directory made 0755. Catches
    a hook that is not executable only by its owner, or an agent installed
    elsewhere than the unit runs it from."""
    assert_equal(String(AGENT_PATH), "/usr/local/bin/js-agent")
    assert_equal(
        String(GPU_TOOLKIT_HOOK_PATH), "/usr/local/lib/js-agent/gpu-toolkit-hook"
    )
    var script = _masked(_plan(_host("acquire-1")))
    assert_true(
        (
            "install -d -m 0755 -- /usr/local/lib/js-agent\n"
            "cat > /usr/local/lib/js-agent/gpu-toolkit-hook <<'HOOK'\n"
            "#!/bin/sh\n"
            "exec nvidia-container-cli info\n"
            "HOOK\n"
            "chmod 0700 /usr/local/lib/js-agent/gpu-toolkit-hook\n"
        )
        in script,
        script,
    )
    assert_true(
        (
            "--output /usr/local/bin/js-agent --url"
            " https://sched.example.org:7301/v1/bootstrap/agent/x86_64\n"
            "printf '%s  %s\\n' "
            + "ab" * 32
            + " /usr/local/bin/js-agent | sha256sum --check --status -\n"
            "chmod 0755 /usr/local/bin/js-agent\n"
        )
        in script,
        script,
    )


def main() raises:
    test_the_boot_script_of_a_fixture_plan()
    test_the_script_differs_between_hosts_only_at_the_host_name()
    test_the_agent_unit_restarts_always_and_has_no_restart_prevent_status()
    test_the_agent_unit_names_its_roots_and_requires_the_scratch_mount()
    test_the_agent_unit_names_the_engine_opt_in_once_beside_the_container_bin()
    test_the_exec_start_is_this_command_line()
    test_the_agent_unit_carries_the_packaged_units_shared_settings()
    test_the_agent_and_its_gpu_hook_are_installed_at_their_paths()
