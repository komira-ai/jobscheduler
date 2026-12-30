# =============================================================================
# render.mojo: a `BootPlan` rendered into the script a machine runs when it boots.
#
# The port of crates/js-lease-server/src/bootstrap/mod.rs. One renderer for every
# provider and mode. A plan holds secrets as named slots, never as text, so the
# same plan renders two ways: `render_masked` prints every secret as `***` (the
# text for the status page and for logs; it is rendered without a secret) and
# `render_filled` puts the secrets in. `payload` makes the `BootPayload` a provider
# delivers as it is. The two renders differ only at the secret bytes.
#
# What the script does, in order: prepares the image (the provider's `host_prep`),
# blocks the metadata address, makes the user the jobs' ids are mapped onto and
# starts the container daemon under that remap, runs the network mode's steps,
# fetches the agent and checks its SHA-256 before it can start, and installs and
# starts the agent's unit. The first command is a `trap` on `EXIT` that removes
# the secret files the steps wrote and the traces cloud-init leaves of the script.
#
# What differs from the Rust crate: there is no `Fill` type (`render_masked` and
# `render_filled` are its two cases), `BootSecrets.new` takes the slots and the
# secrets as two lists of equal length and refuses lists of unequal length
# (`RenderError.UnequalLists`), and `CLOUD_INIT_TRACES` is the function
# `cloud_init_traces`.
# =============================================================================

from js_elastic import (
    CONTAINER_BIN,
    ENGINE_OPT_IN,
    SCRATCH_ROOT,
    STATE_ROOT,
    BootPayload,
    BootPlan,
    BootStep,
    Secret,
    SlotName,
)

from .error import MAX_SECRET_BYTES, MAX_STEPS, RenderError
from .metadata import METADATA_UNIT, write_metadata_block
from .shell import hex, single_quoted, unit_quoted, word
from .userns import SUBID_USER, write_userns

# What a secret prints as in a masked render.
comptime MASK: StaticString = "***"

# Where the agent is installed.
comptime AGENT_PATH: StaticString = "/usr/local/bin/js-agent"

# Where the GPU toolkit hook is installed.
comptime GPU_TOOLKIT_HOOK_PATH: StaticString = "/usr/local/lib/js-agent/gpu-toolkit-hook"


def cloud_init_traces() -> List[String]:
    """What cloud-init leaves of the script and its user data, removed by the
    `EXIT` trap. Each entry is a fixed, shell-safe word and some are globs, so
    the list is written unquoted."""
    var out = List[String]()
    out.append("/var/lib/cloud/instance")
    out.append("/var/lib/cloud/instances/*")
    out.append("/var/lib/cloud/data/*")
    out.append("/var/log/cloud-init*.log")
    return out^


struct BootSecrets(Movable, Writable):
    """The secrets of one launch, by slot, in slot order. Its text form shows
    each slot and `***`, never a secret."""

    var _slots: List[SlotName]
    var _secrets: List[Secret]

    @staticmethod
    def new(
        var slots: List[SlotName], var secrets: List[Secret]
    ) raises RenderError -> BootSecrets:
        """The secrets the network mode contributed: `slots[i]` is filled by
        `secrets[i]`, the two lists of one length.

        Raises `RenderError.UnequalLists`, naming both lengths, when the two
        lists differ in length, and `RenderError.DuplicateSlot` when two
        secrets fill one slot, naming the first slot, in the order given, that
        is filled again."""
        if len(slots) != len(secrets):
            raise RenderError.UnequalLists(len(slots), len(secrets))
        var out = BootSecrets(List[SlotName](), List[Secret]())
        slots.reverse()
        secrets.reverse()
        while len(slots) > 0:
            var slot = slots.pop()
            var secret = secrets.pop()
            var at = 0
            while at < len(out._slots) and out._slots[at] < slot:
                at += 1
            if at < len(out._slots) and out._slots[at] == slot:
                raise RenderError.DuplicateSlot(slot.value)
            out._slots.insert(at, slot^)
            out._secrets.insert(at, secret^)
        return out^

    def __init__(out self, var slots: List[SlotName], var secrets: List[Secret]):
        self._slots = slots^
        self._secrets = secrets^

    def _find(self, slot: SlotName) -> Int:
        """The place of `slot`, or -1."""
        for i in range(len(self._slots)):
            if self._slots[i] == slot:
                return i
        return -1

    def write_to(self, mut writer: Some[Writer]):
        """Writes `BootSecrets { slots: {SlotName("a"): ***} }`."""
        writer.write("BootSecrets { slots: {")
        for i in range(len(self._slots)):
            if i > 0:
                writer.write(", ")
            writer.write(self._slots[i], ": ", self._secrets[i])
        writer.write("} }")


struct _Writer:
    """The script state while it is written."""

    var out: String
    var real: Bool
    var used: List[String]

    def __init__(out self, real: Bool):
        self.out = String("")
        self.real = real
        self.used = List[String]()

    def line(mut self, text: String):
        self.out += text
        self.out += "\n"

    def secret(mut self, slot: SlotName, secrets: BootSecrets) raises RenderError -> String:
        """The text that stands for the secret of `slot`, already single-quoted."""
        self.used.append(slot.value)
        if not self.real:
            return single_quoted(String(MASK))
        var at = secrets._find(slot)
        if at < 0:
            raise RenderError.MissingSlot(slot.value)
        var text = secrets._secrets[at].expose()
        var size = text.byte_length()
        var bad = size == 0 or size > MAX_SECRET_BYTES
        for b in text.as_bytes():
            if b == 0:
                bad = True
                break
        if bad:
            raise RenderError.BadSecret(slot.value)
        return single_quoted(text)

    def secret_file(
        mut self, path: String, slot: SlotName, secrets: BootSecrets
    ) raises RenderError:
        """Writes the secret of `slot` to `path`, readable by its owner alone."""
        var secret = self.secret(slot, secrets)
        var quoted = word(path)
        self.line("printf '%s' " + secret + " > " + quoted)
        self.line("chmod 0600 -- " + quoted)

    def fetch(mut self, url: String, sha256: List[UInt8], dest: String):
        """Downloads `url` to `dest` over https and stops unless it has `sha256`."""
        var quoted_url = word(url)
        var quoted_dest = word(dest)
        self.line(
            "curl --fail --silent --show-error --location --proto =https --output "
            + quoted_dest
            + " --url "
            + quoted_url
        )
        self.line(
            "printf '%s  %s\\n' " + hex(sha256) + " " + quoted_dest + " | sha256sum --check --status -"
        )

    def step(mut self, step: BootStep, secrets: BootSecrets) raises RenderError:
        if step.is_run():
            if len(step.args) == 0:
                raise RenderError.EmptyRun()
            var text = String("")
            for i in range(len(step.args)):
                if i > 0:
                    text += " "
                text += word(step.args[i])
            self.line(text)
        elif step.is_secret_file():
            self.secret_file(step.path, step.slot, secrets)
        else:
            self.fetch(step.url, step.sha256, step.dest)


def _plain_value(field: String, value: String) raises RenderError:
    """Refuses a value with a control character (Rust's `char::is_control`: the
    C0 range, DEL and the C1 range): it would end its line."""
    for c in value.codepoints():
        var v = c.to_u32()
        if v < 0x20 or (v >= 0x7F and v <= 0x9F):
            raise RenderError.BadValue(field)


def _secret_paths(plan: BootPlan) -> String:
    """The quoted path of each secret file of the plan, each after a space."""
    var out = String("")
    for i in range(len(plan.host_prep)):
        if plan.host_prep[i].is_secret_file():
            out += " " + word(plan.host_prep[i].path)
    for i in range(len(plan.network)):
        if plan.network[i].is_secret_file():
            out += " " + word(plan.network[i].path)
    return out^


def _render(plan: BootPlan, real: Bool, secrets: BootSecrets) raises RenderError -> String:
    """The script `plan` describes, with its secret slots filled when `real`."""
    var steps = len(plan.host_prep) + len(plan.network)
    if steps > MAX_STEPS:
        raise RenderError.TooManySteps(steps)
    _plain_value("scheduler url", plan.scheduler_url)
    _plain_value("pool", plan.pool)
    var w = _Writer(real)

    # The trap comes first, so a failure at any later line still removes the secrets.
    w.line("#!/bin/sh")
    w.line("trap cleanup EXIT")
    w.line("cleanup() {")
    w.line("  rm -f --" + _secret_paths(plan))
    var traces = cloud_init_traces()
    var listed = String("")
    for i in range(len(traces)):
        if i > 0:
            listed += " "
        listed += traces[i]
    w.line("  rm -rf -- " + listed)
    w.line("}")
    w.line("set -eu")
    w.line("umask 077")

    w.line("# image preparation")
    for i in range(len(plan.host_prep)):
        w.step(plan.host_prep[i], secrets)
    write_metadata_block(w.out)
    write_userns(w.out)
    w.line("# network")
    for i in range(len(plan.network)):
        w.step(plan.network[i], secrets)
    w.line("# agent")
    w.line("install -d -m 0700 -- " + String(STATE_ROOT) + " " + String(SCRATCH_ROOT))
    w.fetch(plan.agent.url, plan.agent.sha256, String(AGENT_PATH))
    w.line("chmod 0755 " + String(AGENT_PATH))
    w.line("# gpu toolkit hook")
    w.line("install -d -m 0755 -- /usr/local/lib/js-agent")
    w.line("cat > " + String(GPU_TOOLKIT_HOOK_PATH) + " <<'HOOK'")
    w.line("#!/bin/sh")
    w.line("exec nvidia-container-cli info")
    w.line("HOOK")
    w.line("chmod 0700 " + String(GPU_TOOLKIT_HOOK_PATH))
    w.line("cat > /etc/systemd/system/js-agent.service <<'UNIT'")
    w.line("[Unit]")
    w.line("Description=jobscheduler agent")
    w.line("After=network-online.target docker.service containerd.service")
    w.line("Requires=" + String(METADATA_UNIT))
    w.line("After=" + String(METADATA_UNIT))
    w.line("Wants=network-online.target")
    w.line("RequiresMountsFor=" + String(SCRATCH_ROOT))
    w.line("ConditionPathIsMountPoint=" + String(SCRATCH_ROOT))
    w.line("")
    w.line("[Service]")
    w.line("TimeoutStopSec=120")
    w.line(
        "ExecStart="
        + String(AGENT_PATH)
        + " --server "
        + unit_quoted(plan.scheduler_url)
        + " --pool "
        + unit_quoted(plan.pool)
        + " --host-id "
        + unit_quoted(plan.host.as_str())
        + " "
        + String(ENGINE_OPT_IN)
        + " --container-bin "
        + String(CONTAINER_BIN)
        + " --container-subuid "
        + String(SUBID_USER)
        + " --container-pull missing --gpu-toolkit-hook "
        + String(GPU_TOOLKIT_HOOK_PATH)
        + " --state-root "
        + String(STATE_ROOT)
        + " --scratch-root "
        + String(SCRATCH_ROOT)
    )
    w.line("Restart=always")
    w.line("RestartSec=30")
    w.line("")
    w.line("[Install]")
    w.line("WantedBy=multi-user.target")
    w.line("UNIT")
    w.line("chmod 0644 /etc/systemd/system/js-agent.service")
    w.line("systemctl daemon-reload")
    w.line("systemctl enable --now js-agent.service")

    if real:
        for i in range(len(secrets._slots)):
            var name = secrets._slots[i].value
            var seen = False
            for j in range(len(w.used)):
                if w.used[j] == name:
                    seen = True
                    break
            if not seen:
                raise RenderError.UnusedSlot(name)
    return w.out.copy()


def render_masked(plan: BootPlan) raises RenderError -> String:
    """The script `plan` describes with every secret printed as `***`: the text
    for the status page and for logs.

    Raises `RenderError` when the plan is over a limit or holds a value the
    script cannot carry."""
    return _render(plan, False, BootSecrets(List[SlotName](), List[Secret]()))


def render_filled(plan: BootPlan, secrets: BootSecrets) raises RenderError -> String:
    """The script `plan` describes with the secrets in it.

    Raises `RenderError` as `render_masked` does; also when a slot has no
    secret, a secret has no slot, or a secret is unusable."""
    return _render(plan, True, secrets)


def payload(
    plan: BootPlan, secrets: BootSecrets, limit: Int
) raises RenderError -> BootPayload:
    """The boot payload of `plan` with `secrets` in it, for a provider that
    carries at most `limit` bytes.

    Raises `RenderError` as `render_filled` does; also
    `RenderError.PayloadTooLarge` when the script is over `limit`."""
    var text = render_filled(plan, secrets)
    var size = text.byte_length()
    if size > limit:
        raise RenderError.PayloadTooLarge(size, limit)
    return BootPayload(text^)
