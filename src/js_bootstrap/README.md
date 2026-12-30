# js_bootstrap

The boot script of a launched machine, in Mojo (`docs/design/mojo-jobscheduler.md`, step J31): the port of
`crates/js-lease-server/src/bootstrap`. A `js_elastic` `BootPlan` is rendered into the script the machine runs.

- `render_masked(plan)` prints every secret as `***`: the text for the status page and for logs. `render_filled(plan,
  secrets)` puts the secrets in, and `payload(plan, secrets, limit)` makes the `BootPayload` a provider delivers, refused
  when it is over `limit` bytes. The two renders differ only at the secret bytes. (Rust's `Fill` is the pair of functions.)
- `BootSecrets.new(slots, secrets)`: the secrets of one launch, two lists of one length; lists of unequal length are
  refused, naming both lengths, and so are two secrets for one slot. Its text form shows each slot and `***`.
- `RenderError`: `MissingSlot`, `UnusedSlot`, `DuplicateSlot`, `BadSecret`, `TooManySteps`, `EmptyRun`, `BadValue`,
  `PayloadTooLarge` and `UnequalLists` (Mojo's alone: Rust builds the secrets from pairs). `String(e)` is the message;
  none repeats a secret.
- `word`, `single_quoted`, `unit_quoted` and `hex`: the quoting of every value that reaches the script, so no step adds
  shell syntax.
- The block on the metadata address (`metadata_rules`, `metadata_unit` and their constants) and the user namespace the
  jobs' ids are mapped onto (`SUBID_*`, `DAEMON_JSON`, `userns_merge`), both written into every script as constant lines.
- `cloud_init_traces()` is Rust's `CLOUD_INIT_TRACES` (a function: Mojo holds no comptime list of strings).

A plan is limited to `MAX_STEPS` steps and a secret to `MAX_SECRET_BYTES` bytes with no NUL. The package reads no clock,
no environment and opens no socket.

The examples below are built and run as tests with the package.

## A secret is masked in one render and in the other only where it goes

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_bootstrap import BootSecrets, render_filled, render_masked
from js_elastic import AcquireId, Artifact, BootPlan, BootStep, HostName, SchedulerId, Secret, SlotName

var digest = List[UInt8]()
for _ in range(32):
    digest.append(0xAB)
var plan = BootPlan(
    agent=Artifact(url="https://sched.example.org:7301/agent", sha256=digest^),
    scheduler_url="https://sched.example.org:7301",
    pool="gpu",
    host=HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1")),
    host_prep=List[BootStep](),
    network=List[BootStep](),
)
plan.network.append(BootStep.SecretFile("/etc/net.key", SlotName(value="network.key")))

var slots = List[SlotName]()
var secrets = List[Secret]()
slots.append(SlotName(value="network.key"))
secrets.append(Secret("tskey-123"))
var filled = BootSecrets.new(slots^, secrets^)

var masked = render_masked(plan)
var real = render_filled(plan, filled)
assert_false("tskey-123" in masked)
assert_equal(real.replace("tskey-123", "***"), masked)
assert_true("printf '%s' 'tskey-123' > /etc/net.key\nchmod 0600 -- /etc/net.key\n" in real)
```

## A value is quoted so it adds no shell syntax

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_bootstrap import hex, unit_quoted, word

assert_equal(word("/usr/bin/curl"), "/usr/bin/curl")
assert_equal(word("a; rm -rf /"), "'a; rm -rf /'")
assert_equal(word("it's"), "'it'\\''s'")
assert_equal(unit_quoted("50%$"), '"50%%$$"')

var digest = List[UInt8]()
digest.append(0x01)
digest.append(0xF0)
assert_equal(hex(digest), "01f0")
```

## A plan over a limit is refused

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_bootstrap import MAX_STEPS, RenderError, render_masked
from js_elastic import AcquireId, Artifact, BootPlan, BootStep, HostName, SchedulerId

var steps = List[BootStep]()
for _ in range(MAX_STEPS + 1):
    var args = List[String]()
    args.append("true")
    steps.append(BootStep.Run(args^))
var plan = BootPlan(
    agent=Artifact(url="https://sched.example.org:7301/agent", sha256=List[UInt8]()),
    scheduler_url="https://sched.example.org:7301",
    pool="gpu",
    host=HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1")),
    host_prep=steps^,
    network=List[BootStep](),
)

var refused = False
try:
    _ = render_masked(plan)
except e:
    refused = e == RenderError.TooManySteps(MAX_STEPS + 1)
    assert_equal(String(e), "a plan holds at most 64 steps, not 65")
assert_true(refused)
```
