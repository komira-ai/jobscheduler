# =============================================================================
# test_render.mojo: the renderer: masked and real text differ only at the secret
# bytes, slots are filled only in the real render, a missing slot is refused, and
# the hardening list of the script holds.
#
# The port of crates/js-lease-server/tests/network/render.rs, test for test:
#   - masked_and_real_differ_only_at_the_secret_bytes
#   - only_the_real_render_holds_secrets_and_it_becomes_the_payload
#   - a_missing_unused_or_duplicate_slot_is_refused
#   - the_script_is_hardened
#   - nothing_in_a_step_or_a_secret_adds_shell_syntax
#   - the_unit_carries_the_plan_values_and_no_identity_file
#   - render_errors_and_secrets_never_print_a_secret
#   - a_url_or_path_that_starts_with_a_dash_is_not_an_option
#
# What differs from the Rust tests:
#   - The plans of the Rust tests take their network steps from the Tailscale
#     mode (`describe`), which is js_network's. Here the plan's network steps are
#     written out: a fetch of an archive and a secret file for the slot
#     `network.key` at `/etc/net.key`, the two kinds of step the Tailscale mode
#     contributes. The Tailscale script itself is js_network's golden test.
#   - Rust's `render(plan, Fill::Mask)` is `render_masked` and
#     `render(plan, Fill::Real(secrets))` is `render_filled`; there is no `Fill`.
#   - `BootSecrets.new` takes the slots and the secrets as two lists of equal
#     length (a `Secret` cannot be copied).
#   - The `Debug` of `Fill::Real(secrets)` has no counterpart: there is no
#     `Fill` type. The `Debug` of the secrets set is its text form.
#   - Rust's `CLOUD_INIT_TRACES` array is the function `cloud_init_traces()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bootstrap import (
    BootSecrets,
    RenderError,
    cloud_init_traces,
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

comptime KEY: StaticString = "tskey-auth-MARK-9f3a"
comptime SLOT: StaticString = "network.key"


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


def _secret_plan() raises -> BootPlan:
    """A plan whose network steps fetch an archive and write the secret of
    `SLOT` to `/etc/net.key`: the two kinds of step a network mode contributes."""
    var plan = _plan()
    plan.network.append(
        BootStep.Fetch(
            "https://pkgs.example.org/net.tgz", _digest(0x5A), "/usr/local/lib/net.tgz"
        )
    )
    plan.network.append(BootStep.SecretFile("/etc/net.key", SlotName(value=SLOT)))
    return plan^


def _secrets(slot: String, text: String) raises RenderError -> BootSecrets:
    """The secrets of a launch that fills `slot` with `text`."""
    var slots = List[SlotName]()
    var secrets = List[Secret]()
    slots.append(SlotName(value=slot))
    secrets.append(Secret(text))
    return BootSecrets.new(slots^, secrets^)


def _none() raises RenderError -> BootSecrets:
    """The secrets of a launch that fills no slot."""
    return BootSecrets.new(List[SlotName](), List[Secret]())


def _count(text: String, needle: String) -> Int:
    """How many times `needle` occurs in `text`, not overlapping."""
    var n = 0
    var at = text.find(needle).or_else(-1)
    while at >= 0:
        n += 1
        at = text.find(needle, at + needle.byte_length()).or_else(-1)
    return n


def _lines(text: String) -> List[String]:
    """The lines of `text`: the text split at each newline, a final newline not
    starting another line."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        out.append(String(parts[i]))
    if len(out) > 0 and out[len(out) - 1] == "":
        _ = out.pop()
    return out^


def _has(lines: List[String], line: String) -> Bool:
    """Whether `lines` holds `line` as a whole line."""
    for i in range(len(lines)):
        if lines[i] == line:
            return True
    return False


def _real_error(plan: BootPlan, secrets: BootSecrets) raises -> RenderError:
    """The refusal of the real render of `plan`."""
    try:
        _ = render_filled(plan, secrets)
    except e:
        return e
    raise Error("rendered")


def _masked_error(plan: BootPlan) raises -> RenderError:
    """The refusal of the masked render of `plan`."""
    try:
        _ = render_masked(plan)
    except e:
        return e
    raise Error("rendered")


def test_masked_and_real_differ_only_at_the_secret_bytes() raises:
    """Asserts that the real render is the masked render with each secret put
    where the mask was: replacing the secret by the mask in the real text gives
    the masked text, and the secret appears in the real text once and in the
    masked text never. Catches a render that puts anything but the secret where
    the mask was, or a mask that shows the secret."""
    var plan = _secret_plan()
    var masked = render_masked(plan)
    var secrets = _secrets(SLOT, KEY)
    var real = render_filled(plan, secrets)
    assert_true(masked != real)
    assert_equal(_count(real, KEY), 1)
    assert_false(KEY in masked)
    assert_equal(_count(masked, "***"), 1)
    assert_equal(real.replace(KEY, "***"), masked)


def test_only_the_real_render_holds_secrets_and_it_becomes_the_payload() raises:
    """Asserts that a masked render needs no secret (it is what plan mode shows,
    where nothing is launched), that the real payload is the real render
    delivered as it is, and that the payload prints as `BootPayload(***)`.
    Catches a payload that differs from the real render, or one that prints its
    text."""
    var plan = _secret_plan()
    _ = render_masked(plan)
    var secrets = _secrets(SLOT, KEY)
    var real = render_filled(plan, secrets)
    var body = payload(plan, secrets, Int.MAX)
    assert_equal(body.expose(), real)
    assert_equal(body.byte_length(), real.byte_length())
    assert_false(KEY in String(body))
    assert_equal(String(body), "BootPayload(***)")


def test_a_missing_unused_or_duplicate_slot_is_refused() raises:
    """Asserts that a slot a step names and nothing fills is refused naming the
    slot, that a secret for a slot no step names is refused, and that two
    secrets for one slot are refused, each with the whole text of the refusal.
    Catches a render that writes an empty secret, ignores a stray secret, or
    lets a second secret replace the first."""
    var plan = _secret_plan()
    var no_key = _none()
    var missing = _real_error(plan, no_key)
    assert_true(missing == RenderError.MissingSlot(SLOT))
    assert_equal(String(missing), "no secret for the slot network.key")

    var plain = _plan()
    var extra = _secrets("network.extra", KEY)
    var unused = _real_error(plain, extra)
    assert_true(unused == RenderError.UnusedSlot("network.extra"))
    assert_equal(
        String(unused), "the slot network.extra is filled but no step names it"
    )

    var slots = List[SlotName]()
    var secrets = List[Secret]()
    slots.append(SlotName(value="network.k"))
    slots.append(SlotName(value="network.k"))
    secrets.append(Secret("a"))
    secrets.append(Secret("b"))
    var twice = RenderError.EmptyRun()
    var refused = False
    try:
        _ = BootSecrets.new(slots^, secrets^)
    except e:
        twice = e
        refused = True
    assert_true(refused, "two secrets for one slot were accepted")
    assert_true(twice == RenderError.DuplicateSlot("network.k"))
    assert_equal(String(twice), "the slot network.k is filled twice")


def test_the_script_is_hardened() raises:
    """Asserts the hardening list of the script: the cleanup trap is the first
    command and the cleanup removes every secret file a step writes and every
    cloud-init trace; no `set -x`; no `echo`; each secret file is made 0600 right
    after it is written; each download is followed by a check of its hash and goes
    over https only; the script writes no token or instance file for the agent.
    Catches a script that leaves a secret on the disk, trusts a download, or
    starts the agent before its hash is checked."""
    var plan = _secret_plan()
    var secrets = _secrets(SLOT, KEY)
    var text = render_filled(plan, secrets)
    var lines = _lines(text)

    assert_equal(lines[0], "#!/bin/sh")
    assert_equal(lines[1], "trap cleanup EXIT")
    assert_equal(lines[2], "cleanup() {")
    assert_equal(lines[3], "  rm -f -- /etc/net.key")
    assert_equal(
        lines[4],
        "  rm -rf -- /var/lib/cloud/instance /var/lib/cloud/instances/*"
        " /var/lib/cloud/data/* /var/log/cloud-init*.log",
    )
    assert_equal(lines[5], "}")
    var traces = cloud_init_traces()
    assert_equal(len(traces), 4)
    for i in range(len(traces)):
        assert_true(traces[i] in lines[4], traces[i] + " is not removed")
    assert_false("/etc/jobscheduler/token" in text)
    assert_false("/etc/jobscheduler/instance" in text)

    assert_false("set -x" in text)
    for i in range(len(lines)):
        assert_false(lines[i].lstrip().startswith("echo"), lines[i])

    for at in range(len(lines)):
        var line = lines[at]
        if line.startswith("printf '%s' "):
            var rest = String(line[byte = String("printf '%s' ").byte_length() :])
            var cut = rest.rfind("> ").or_else(-1)
            assert_true(cut >= 0, line)
            var path = String(rest[byte = cut + 2 :])
            assert_equal(lines[at + 1], "chmod 0600 -- " + path)
        if line.startswith("curl "):
            assert_true("--fail" in line and "--proto =https" in line, line)
            assert_true(lines[at + 1].endswith("| sha256sum --check --status -"), line)
    assert_equal(_count(text, "curl "), 2, "the archive and the agent")
    var agent_check = -1
    var start = -1
    for i in range(len(lines)):
        if agent_check < 0 and "chmod 0755" in lines[i]:
            agent_check = i
        if start < 0 and lines[i].startswith("systemctl enable --now js-agent"):
            start = i
    assert_true(agent_check >= 0 and start >= 0)
    assert_true(agent_check < start, "the agent is checked before it can start")


def test_nothing_in_a_step_or_a_secret_adds_shell_syntax() raises:
    """Asserts that no step can add shell syntax: an argument with a quote, a
    `;`, `$(...)`, a backquote, a glob, a newline and an empty argument are each
    one word, quoted; and a secret with a quote and a `$` is written as one quoted
    string. Catches a value that reaches the script as shell syntax."""
    var plan = _plan()
    var args = List[String]()
    args.append("echo")
    args.append("a'b; rm -rf /")
    args.append("$(id)")
    args.append("`id`")
    args.append("*")
    args.append("x\ny")
    args.append("")
    plan.host_prep = List[BootStep]()
    plan.host_prep.append(BootStep.Run(args^))
    var masked = render_masked(plan)
    assert_true(
        "echo 'a'\\''b; rm -rf /' '$(id)' '`id`' '*' 'x\ny' ''\n" in masked,
        masked,
    )

    plan.host_prep.append(BootStep.SecretFile("/etc/net.key", SlotName(value="k")))
    var tricky = _secrets("k", "it's $HOME; `x`")
    var real = render_filled(plan, tricky)
    assert_true(
        "printf '%s' 'it'\\''s $HOME; `x`' > /etc/net.key\n" in real, real
    )


def test_the_unit_carries_the_plan_values_and_no_identity_file() raises:
    """Asserts that the unit's command line is escaped for systemd (a `%` and a
    `$` are doubled, a `"` and a `\\` are escaped), so a scheduler URL cannot add
    an argument or be expanded, and that the unit names no token or instance
    file. Catches a scheduler URL that is expanded by systemd."""
    var plan = _plan()
    plan.scheduler_url = "https://h.example:7301/%h\"$x\\y"
    var text = render_masked(plan)
    assert_true(
        "--server \"https://h.example:7301/%%h\\\"$$x\\\\y\" --pool" in text,
        text,
    )
    assert_false("--token-file" in text, "--token-file is in the unit")
    assert_false("--instance-file" in text, "--instance-file is in the unit")


def test_render_errors_and_secrets_never_print_a_secret() raises:
    """Asserts that no refusal quotes a secret: every error of a render with
    unusable and misplaced secrets prints without the secret's text, with the
    whole text of each; the secrets set prints its slot and `***`. Catches a
    refusal or a text form that shows a secret."""
    var plan = _secret_plan()
    var shown = String("")
    var bad = _secrets(SLOT, String(KEY) + chr(0))
    assert_equal(
        String(bad), "BootSecrets { slots: {SlotName(\"network.key\"): ***} }"
    )
    shown += String(bad) + "\n"
    var err = _real_error(plan, bad)
    assert_equal(
        String(err),
        "the secret for the slot network.key must be 1 to 4096 bytes with no NUL",
    )
    shown += String(err) + "\n"
    var missing = _none()
    assert_equal(String(missing), "BootSecrets { slots: {} }")
    err = _real_error(plan, missing)
    assert_equal(String(err), "no secret for the slot network.key")
    shown += String(err) + "\n"
    var good = _secrets(SLOT, KEY)
    var too_big = RenderError.EmptyRun()
    var refused = False
    try:
        _ = payload(plan, good, 10)
    except e:
        too_big = e
        refused = True
    assert_true(refused, "a payload over the limit was delivered")
    var size = render_filled(plan, good).byte_length()
    assert_true(too_big == RenderError.PayloadTooLarge(size, 10))
    shown += String(too_big) + "\n"
    assert_false(KEY in shown, shown)
    assert_true("***" in shown)


def test_a_url_or_path_that_starts_with_a_dash_is_not_an_option() raises:
    """Asserts that a fetch URL or a path that starts with `-` cannot become an
    option: the URL follows `--url`, the destination follows `--output`, and the
    secret file's path follows `--` for `chmod`, as does each path of the
    cleanup's `rm`. Catches a path or URL that curl, chmod or rm reads as a
    flag."""
    var plan = _plan()
    plan.host_prep = List[BootStep]()
    plan.host_prep.append(BootStep.Fetch("--config=/x", _digest(1), "-o"))
    plan.host_prep.append(BootStep.SecretFile("-k", SlotName(value="k")))
    var text = render_masked(plan)
    var lines = _lines(text)
    assert_true(
        _has(
            lines,
            "curl --fail --silent --show-error --location --proto =https"
            " --output -o --url --config=/x",
        ),
        text,
    )
    assert_true(_has(lines, "chmod 0600 -- -k"), text)
    assert_true(_has(lines, "  rm -f -- -k"), text)


def main() raises:
    test_masked_and_real_differ_only_at_the_secret_bytes()
    test_only_the_real_render_holds_secrets_and_it_becomes_the_payload()
    test_a_missing_unused_or_duplicate_slot_is_refused()
    test_the_script_is_hardened()
    test_nothing_in_a_step_or_a_secret_adds_shell_syntax()
    test_the_unit_carries_the_plan_values_and_no_identity_file()
    test_render_errors_and_secrets_never_print_a_secret()
    test_a_url_or_path_that_starts_with_a_dash_is_not_an_option()
