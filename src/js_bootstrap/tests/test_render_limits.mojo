# =============================================================================
# test_render_limits.mojo: every limit of the renderer, tested at the bound: the
# step count, the secret size, the payload size, and the values a line cannot
# carry.
#
# The port of crates/js-lease-server/tests/network/render_limits.rs, test for test:
#   - a_plan_may_hold_the_step_limit_and_not_one_more
#   - a_secret_is_one_byte_to_the_size_limit_with_no_nul
#   - a_payload_may_be_the_providers_limit_and_not_one_byte_more
#   - a_run_without_a_program_and_a_value_with_a_line_break_are_refused
#   - a_host_prep_secret_file_is_filled_and_cleaned_up_too
# Added: the whole text of each refusal, the control characters of the C0 range
# (tab, NUL, DEL) and of the C1 range (U+0085) that Rust's `char::is_control`
# counts, and the characters just outside it (a space, `é`) that are accepted.
#
# What differs from the Rust tests: `render(plan, Fill::Mask)` is `render_masked`
# and `render(plan, Fill::Real(secrets))` is `render_filled`; `BootSecrets.new`
# takes the slots and the secrets as two lists.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bootstrap import (
    MAX_SECRET_BYTES,
    MAX_STEPS,
    BootSecrets,
    RenderError,
    payload,
    render_filled,
    render_masked,
)
from js_elastic import (
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    HostName,
    SchedulerId,
    Secret,
    SlotName,
)

# The slot the plans of this file write to a file.
comptime SLOT: StaticString = "k"


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _host() raises -> HostName:
    return HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))


def _plan() raises -> BootPlan:
    """A plan with no network steps: the agent, the scheduler, the pool and the host."""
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
        host=_host(),
        host_prep=prep^,
        network=List[BootStep](),
    )


def _runs(count: Int) -> List[BootStep]:
    """`count` steps that run `true`."""
    var out = List[BootStep]()
    for _ in range(count):
        var args = List[String]()
        args.append("true")
        out.append(BootStep.Run(args^))
    return out^


def _secret_plan() raises -> BootPlan:
    """A plan whose one network step writes the secret of `SLOT` to a file."""
    var plan = _plan()
    plan.network = List[BootStep]()
    plan.network.append(BootStep.SecretFile("/etc/net.key", SlotName(value=SLOT)))
    return plan^


def _one_secret(text: String) raises RenderError -> BootSecrets:
    """The secrets of a launch that fills `SLOT` with `text`."""
    var slots = List[SlotName]()
    var secrets = List[Secret]()
    slots.append(SlotName(value=SLOT))
    secrets.append(Secret(text))
    return BootSecrets.new(slots^, secrets^)


def _none() raises RenderError -> BootSecrets:
    """The secrets of a launch that fills no slot."""
    return BootSecrets.new(List[SlotName](), List[Secret]())


def _masked_error(plan: BootPlan) raises -> RenderError:
    """The refusal of the masked render of `plan`."""
    try:
        _ = render_masked(plan)
    except e:
        return e
    raise Error("rendered")


def _real_error(plan: BootPlan, secrets: BootSecrets) raises -> RenderError:
    """The refusal of the real render of `plan`."""
    try:
        _ = render_filled(plan, secrets)
    except e:
        return e
    raise Error("rendered")


def test_a_plan_may_hold_the_step_limit_and_not_one_more() raises:
    """Asserts that a plan of exactly the step limit renders, the provider's
    steps and the network's counted together, and that one more is refused with
    the count, in the masked render as in the real one. Catches a limit off by
    one, or one that counts only one of the two lists."""
    var at = _plan()
    at.host_prep = _runs(MAX_STEPS - 1)
    at.network = _runs(1)
    _ = render_masked(at)
    _ = render_filled(at, _none())

    var over = _plan()
    over.host_prep = _runs(MAX_STEPS - 1)
    over.network = _runs(2)
    var expected = RenderError.TooManySteps(MAX_STEPS + 1)
    assert_true(_masked_error(over) == expected)
    assert_true(_real_error(over, _none()) == expected)
    assert_equal(String(expected), "a plan holds at most 64 steps, not 65")
    assert_equal(MAX_STEPS, 64)


def test_a_secret_is_one_byte_to_the_size_limit_with_no_nul() raises:
    """Asserts that a secret of exactly the size limit is written and one byte
    more is refused, naming the slot; that an empty secret and one with a NUL are
    refused; and that a masked render reads no secret. Catches a size limit off
    by one, or an empty or NUL secret written to the script."""
    var plan = _secret_plan()
    var full = "a" * MAX_SECRET_BYTES
    var text = render_filled(plan, _one_secret(full))
    assert_true(full in text)
    var bad = List[String]()
    bad.append("a" * (MAX_SECRET_BYTES + 1))
    bad.append("")
    bad.append("a" + chr(0) + "b")
    for i in range(len(bad)):
        var secrets = _one_secret(bad[i])
        assert_true(
            _real_error(plan, secrets) == RenderError.BadSecret(SLOT),
            String(bad[i].byte_length()) + " bytes",
        )
    assert_equal(
        String(RenderError.BadSecret(SLOT)),
        "the secret for the slot k must be 1 to 4096 bytes with no NUL",
    )
    # Masked, a secret is not read at all.
    _ = render_masked(plan)
    assert_equal(MAX_SECRET_BYTES, 4096)


def test_a_payload_may_be_the_providers_limit_and_not_one_byte_more() raises:
    """Asserts that a payload exactly the provider's limit is delivered and one
    byte over is refused with both sizes, in words. Catches a payload limit off
    by one, or a refusal that does not say how far over it is."""
    var plan = _secret_plan()
    var secrets = _one_secret("t")
    var size = render_filled(plan, secrets).byte_length()
    assert_equal(payload(plan, secrets, size).byte_length(), size)
    var refused = RenderError.EmptyRun()
    var failed = False
    try:
        _ = payload(plan, secrets, size - 1)
    except e:
        refused = e
        failed = True
    assert_true(failed, "a payload over the limit was delivered")
    assert_true(refused == RenderError.PayloadTooLarge(size, size - 1))
    assert_equal(
        String(refused),
        "the boot payload is "
        + String(size)
        + " bytes and the provider carries at most "
        + String(size - 1),
    )


def test_a_run_without_a_program_and_a_value_with_a_line_break_are_refused() raises:
    """Asserts that a run step with no program, and a scheduler URL or pool with
    a control character, are refused, and the messages say which. Catches an
    empty command written as a blank line, or a value that ends its line and
    starts another."""
    var empty = _plan()
    empty.network = List[BootStep]()
    empty.network.append(BootStep.Run(List[String]()))
    assert_true(_masked_error(empty) == RenderError.EmptyRun())
    assert_equal(String(RenderError.EmptyRun()), "a run step needs a program")

    var by_url = _plan()
    by_url.scheduler_url = "https://h\nExecStartPost=x"
    var url = _masked_error(by_url)
    assert_true(url == RenderError.BadValue("scheduler url"))
    var by_pool = _plan()
    by_pool.pool = "gpu\r"
    var pool = _masked_error(by_pool)
    assert_true(pool == RenderError.BadValue("pool"))
    assert_equal(
        String(url), "the scheduler url must not hold a control character"
    )
    assert_equal(String(pool), "the pool must not hold a control character")


def test_a_control_character_of_either_range_is_refused_and_its_neighbours_are_not() raises:
    """Asserts that a tab, a NUL, DEL and the C1 control U+0085 in the pool are
    refused as Rust's `char::is_control` refuses them, and that a space, a
    printable ASCII character and a non-ASCII letter are accepted. Catches a
    control check that covers only the line break, or one that refuses text."""
    var controls = List[String]()
    controls.append("a\tb")
    controls.append("a" + chr(0) + "b")
    controls.append("a" + chr(127) + "b")
    controls.append("a" + chr(0x85) + "b")
    for i in range(len(controls)):
        var plan = _plan()
        plan.pool = controls[i]
        assert_true(
            _masked_error(plan) == RenderError.BadValue("pool"),
            "control " + String(i),
        )
    var fine = List[String]()
    fine.append("gpu pool")
    fine.append("~")
    fine.append("café")
    for i in range(len(fine)):
        var plan = _plan()
        plan.pool = fine[i]
        plan.scheduler_url = "https://h.example/" + fine[i]
        _ = render_masked(plan)


def test_a_host_prep_secret_file_is_filled_and_cleaned_up_too() raises:
    """Asserts that a slot name is just a name: a step may name any slot the
    secrets fill, and `SecretFile` steps from the provider's `host_prep` are
    filled and cleaned up like the network's, with a path that needs quotes
    quoted in both places. Catches a host-prep secret that stays on the disk."""
    var plan = _plan()
    plan.host_prep.append(
        BootStep.SecretFile("/etc/prep key", SlotName(value="host_prep.key"))
    )
    var slots = List[SlotName]()
    var secrets_in = List[Secret]()
    slots.append(SlotName(value="host_prep.key"))
    secrets_in.append(Secret("k"))
    var secrets = BootSecrets.new(slots^, secrets_in^)
    var text = render_filled(plan, secrets)
    assert_true("  rm -f -- '/etc/prep key'\n" in text, text)
    assert_true(
        "printf '%s' 'k' > '/etc/prep key'\nchmod 0600 -- '/etc/prep key'\n"
        in text
    )


def main() raises:
    test_a_plan_may_hold_the_step_limit_and_not_one_more()
    test_a_secret_is_one_byte_to_the_size_limit_with_no_nul()
    test_a_payload_may_be_the_providers_limit_and_not_one_byte_more()
    test_a_run_without_a_program_and_a_value_with_a_line_break_are_refused()
    test_a_control_character_of_either_range_is_refused_and_its_neighbours_are_not()
    test_a_host_prep_secret_file_is_filled_and_cleaned_up_too()
