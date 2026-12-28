# =============================================================================
# test_boot.mojo: what a machine is told to do when it boots, as data
# (`BootStep`, `Artifact`, `BootPlan`, `SlotName` and the boot constants).
#
# The port of the test of crates/js-elastic/src/boot.rs, with the constants,
# the predicates, the text and every equality branch.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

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
    SlotName,
)


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _args(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _host() raises -> HostName:
    return HostName.derive(SchedulerId.new("s"), AcquireId.new("a"))


def _plan() raises -> BootPlan:
    var prep = List[BootStep]()
    prep.append(BootStep.Run(_args("apt-get", "update")))
    var network = List[BootStep]()
    network.append(
        BootStep.SecretFile("/etc/net.key", SlotName(value="network.key"))
    )
    return BootPlan(
        agent=Artifact(url="https://example.org/agent", sha256=_digest(7)),
        scheduler_url="https://sched.example.org:7301",
        pool="gpu",
        host=_host(),
        host_prep=prep^,
        network=network^,
    )


def test_a_plan_holds_secrets_as_slots() raises:
    """A secret appears in a plan as a slot name, never as text, and a plan
    equals its copy and differs from a step of another kind; catches a plan
    that loses the slot."""
    var plan = _plan()
    assert_true(plan.copy() == plan)
    var fetch = BootStep.Fetch("https://example.org/x", _digest(0), "/opt/x")
    assert_true(fetch != plan.host_prep[0])
    var shown = String(plan)
    assert_true("network.key" in shown)


def test_the_boot_constants_are_the_agents_paths_and_flag() raises:
    """The container program, the engine flag and the two roots are the text
    the bootstrap writes into the agent's unit; catches a changed path."""
    assert_equal(CONTAINER_BIN, "/usr/bin/docker")
    assert_equal(ENGINE_OPT_IN, "--allow-container-engine")
    assert_equal(STATE_ROOT, "/var/lib/js-agent/state")
    assert_equal(SCRATCH_ROOT, "/var/lib/js-agent/scratch")


def test_a_slot_name_compares_and_orders_by_its_text() raises:
    """A slot name keeps its text, is equal to the same text and is ordered
    by it; catches an order that ignores the text."""
    var a = SlotName(value="a")
    var b = SlotName(value="b")
    assert_equal(a.value, "a")
    assert_true(a == SlotName(value="a"))
    assert_true(a != b)
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_false(b < a)
    assert_false(a >= b)
    assert_true("a" in String(a))


def test_each_step_answers_its_own_predicate_and_keeps_its_fields() raises:
    """Each boot step answers only its own predicate and keeps the fields it
    was given; catches a predicate that answers for another kind."""
    var run = BootStep.Run(_args("apt-get", "update"))
    var secret = BootStep.SecretFile("/etc/net.key", SlotName(value="k"))
    var fetch = BootStep.Fetch("https://example.org/x", _digest(1), "/opt/x")
    assert_true(run.is_run())
    assert_false(run.is_secret_file() or run.is_fetch())
    assert_true(secret.is_secret_file())
    assert_false(secret.is_run() or secret.is_fetch())
    assert_true(fetch.is_fetch())
    assert_false(fetch.is_run() or fetch.is_secret_file())
    assert_true(run.args == _args("apt-get", "update"))
    assert_equal(secret.path, "/etc/net.key")
    assert_true(secret.slot == SlotName(value="k"))
    assert_equal(fetch.url, "https://example.org/x")
    assert_true(fetch.sha256 == _digest(1))
    assert_equal(fetch.dest, "/opt/x")


def test_steps_are_written_as_rust_debugs_them() raises:
    """Each boot step writes its kind and its fields; catches a step written
    as another or one that drops a field."""
    assert_equal(
        String(BootStep.Run(_args("apt-get", "update"))),
        'Run(["apt-get", "update"])',
    )
    var secret = String(
        BootStep.SecretFile("/etc/net.key", SlotName(value="network.key"))
    )
    assert_true(secret.startswith("SecretFile { path: "))
    assert_true('"/etc/net.key"' in secret)
    assert_true("network.key" in secret)
    var fetch = String(
        BootStep.Fetch("https://example.org/x", _digest(0), "/opt/x")
    )
    assert_true(fetch.startswith("Fetch { url: "))
    assert_true('"https://example.org/x"' in fetch)
    assert_true('dest: "/opt/x"' in fetch)


def test_steps_compare_by_kind_and_the_fields_of_that_kind() raises:
    """Two steps are equal when their kinds and the fields of that kind are;
    catches an equality that skips a field or the kind."""
    var run = BootStep.Run(_args("a", "b"))
    assert_true(run == BootStep.Run(_args("a", "b")))
    assert_true(run != BootStep.Run(_args("a", "c")))
    assert_true(run != BootStep.Run(List[String]()))
    var secret = BootStep.SecretFile("/p", SlotName(value="s"))
    assert_true(secret == BootStep.SecretFile("/p", SlotName(value="s")))
    assert_true(secret != BootStep.SecretFile("/q", SlotName(value="s")))
    assert_true(secret != BootStep.SecretFile("/p", SlotName(value="t")))
    var fetch = BootStep.Fetch("u", _digest(1), "d")
    assert_true(fetch == BootStep.Fetch("u", _digest(1), "d"))
    assert_true(fetch != BootStep.Fetch("v", _digest(1), "d"))
    assert_true(fetch != BootStep.Fetch("u", _digest(2), "d"))
    assert_true(fetch != BootStep.Fetch("u", _digest(1), "e"))
    assert_true(run != secret)
    assert_true(run != fetch)
    assert_true(secret != fetch)


def test_a_plan_and_an_artifact_compare_by_every_field() raises:
    """A plan differs from its copy in any one field and an artifact in its
    url or its hash; catches an equality that skips a field."""
    var artifact = Artifact(url="u", sha256=_digest(1))
    assert_true(artifact == Artifact(url="u", sha256=_digest(1)))
    assert_true(artifact != Artifact(url="v", sha256=_digest(1)))
    assert_true(artifact != Artifact(url="u", sha256=_digest(2)))
    assert_true("u" in String(artifact))
    var plan = _plan()
    var changed = _plan()
    changed.agent = Artifact(url="other", sha256=_digest(7))
    assert_true(changed != plan)
    changed = _plan()
    changed.scheduler_url = "https://other"
    assert_true(changed != plan)
    changed = _plan()
    changed.pool = "cpu"
    assert_true(changed != plan)
    changed = _plan()
    changed.host = HostName.derive(
        SchedulerId.new("s"), AcquireId.new("b")
    )
    assert_true(changed != plan)
    changed = _plan()
    changed.host_prep = List[BootStep]()
    assert_true(changed != plan)
    changed = _plan()
    changed.network = List[BootStep]()
    assert_true(changed != plan)
    assert_true(_plan() == plan)


def test_plans_with_steps_compare_and_write_each_step_in_order() raises:
    """Plans whose steps differ in one place are unequal and a plan writes its steps in order, separated by commas. Catches an equality that checks the step counts only or a text that drops the second step."""
    var plan = _plan()
    var changed = _plan()
    changed.host_prep = List[BootStep]()
    changed.host_prep.append(BootStep.Run(_args("apt-get", "upgrade")))
    assert_true(changed != plan)
    var two = _plan()
    two.host_prep.append(BootStep.Run(_args("a", "b")))
    var text = String(two)
    assert_true(
        'host_prep: [Run(["apt-get", "update"]), Run(["a", "b"])], network: ['
        in text
    )
    assert_true(two == two.copy())


def main() raises:
    test_a_plan_holds_secrets_as_slots()
    test_the_boot_constants_are_the_agents_paths_and_flag()
    test_a_slot_name_compares_and_orders_by_its_text()
    test_each_step_answers_its_own_predicate_and_keeps_its_fields()
    test_steps_are_written_as_rust_debugs_them()
    test_steps_compare_by_kind_and_the_fields_of_that_kind()
    test_a_plan_and_an_artifact_compare_by_every_field()
    test_plans_with_steps_compare_and_write_each_step_in_order()
    print("test_boot: PASS")
