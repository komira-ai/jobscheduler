# =============================================================================
# first_launch_args.mojo: the flags of the first-launch runner.
#
# The port of `first_launch/args.rs` of the Rust crate js-provider-lambdalabs.
# A flag takes the next argument as its value, a repeated flag replaces the
# earlier one, and `--go` is the only switch. The refusals are sentences for
# the operator; none quotes an argument that is not a flag name.
# =============================================================================

comptime _DEFAULT_BOOT_SECS: UInt64 = 15 * 60
comptime _DEFAULT_WALL_SECS: UInt64 = 30 * 60
comptime _DEFAULT_SPEND_CENTS: UInt64 = 100
comptime _NO_SSH: StaticString = (
    "has no effect and is refused: the launch has no inbound access, so nothing can connect over ssh"
)


@fieldwise_init
struct Usage(Copyable, Movable, Writable):
    """A command line the runner refuses: the sentence for the operator."""

    # The sentence.
    var text: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence."""
        writer.write(self.text)


struct RunMode(Copyable, Movable):
    """What to do: `DryRun` prints the plan and stops, `Go` launches the plan
    whose hash it carries, `Teardown` terminates what a state file names."""

    # 0 dry run, 1 go, 2 teardown.
    var kind: Int
    # The hash `--plan-hash` gave (`Go`).
    var plan_hash: Optional[String]
    # The state file `--teardown-only` named (`Teardown`).
    var state_file: String

    def __init__(out self, kind: Int, var plan_hash: Optional[String], var state_file: String):
        self.kind = kind
        self.plan_hash = plan_hash^
        self.state_file = state_file^

    @staticmethod
    def DryRun() -> Self:
        """Print the plan and stop."""
        return Self(0, None, String())

    @staticmethod
    def Go(var plan_hash: Optional[String]) -> Self:
        """Launch the plan whose hash this is."""
        return Self(1, plan_hash^, String())

    @staticmethod
    def Teardown(var state_file: String) -> Self:
        """Terminate what the state file names."""
        return Self(2, None, state_file^)

    def is_teardown(self) -> Bool:
        """Whether this is `Teardown`."""
        return self.kind == 2

    def is_go(self) -> Bool:
        """Whether this is `Go`."""
        return self.kind == 1


@fieldwise_init
struct Args(Copyable, Movable):
    """What the flags ask for."""

    var base_url: String
    var key_file: String
    var ca_bundle: Optional[String]
    var key_name: Optional[String]
    var instance_type: Optional[String]
    var region: Optional[String]
    var state_file: Optional[String]
    var boot_deadline_ms: UInt64
    var wall_cap_ms: UInt64
    var spend_cap_cents: UInt64
    var mode: RunMode


def parse_u64(text: String) -> Optional[UInt64]:
    """The whole number `text` writes, as Rust's `u64::from_str` reads it:
    digits with an optional leading `+`, at most 18446744073709551615."""
    var bytes = text.as_bytes()
    var start = 0
    if len(bytes) > 0 and bytes[0] == 0x2B:
        start = 1
    if start >= len(bytes):
        return None
    var value = UInt64(0)
    for i in range(start, len(bytes)):
        var b = bytes[i]
        if b < 0x30 or b > 0x39:
            return None
        var digit = UInt64(b - 0x30)
        if value > (UInt64(18446744073709551615) - digit) // 10:
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)


def _number(name: String, value: String) raises Usage -> UInt64:
    var n = parse_u64(value)
    if not n or n.value() == 0:
        raise Usage("--" + name + " must be a whole number above zero")
    return n.value()


def _millis(seconds: UInt64) -> UInt64:
    """`seconds` in milliseconds, at most `UInt64.MAX`: a limit that long is
    never reached, and never wraps to a short one."""
    if seconds > UInt64.MAX // 1000:
        return UInt64.MAX
    return seconds * 1000


struct _Found(Movable):
    """The flags as they are read, before the rules that join them."""

    var go: Bool
    var base_url: Optional[String]
    var key_file: Optional[String]
    var ca_bundle: Optional[String]
    var key_name: Optional[String]
    var instance_type: Optional[String]
    var region: Optional[String]
    var state_file: Optional[String]
    var boot: Optional[UInt64]
    var wall: Optional[UInt64]
    var spend: Optional[UInt64]
    var plan_hash: Optional[String]
    var teardown_only: Optional[String]

    def __init__(out self):
        self.go = False
        self.base_url = None
        self.key_file = None
        self.ca_bundle = None
        self.key_name = None
        self.instance_type = None
        self.region = None
        self.state_file = None
        self.boot = None
        self.wall = None
        self.spend = None
        self.plan_hash = None
        self.teardown_only = None

    def set(mut self, name: String, value: String) raises Usage:
        """Records the flag `--name` with `value`."""
        if name == "base-url":
            self.base_url = Optional[String](value)
        elif name == "key-file":
            self.key_file = Optional[String](value)
        elif name == "ca-bundle":
            self.ca_bundle = Optional[String](value)
        elif name == "key-name":
            self.key_name = Optional[String](value)
        elif name == "instance-type":
            self.instance_type = Optional[String](value)
        elif name == "region":
            self.region = Optional[String](value)
        elif name == "state-file":
            self.state_file = Optional[String](value)
        elif name == "boot-deadline-secs":
            self.boot = Optional[UInt64](_number(name, value))
        elif name == "wall-cap-secs":
            self.wall = Optional[UInt64](_number(name, value))
        elif name == "spend-cap-cents":
            self.spend = Optional[UInt64](_number(name, value))
        elif name == "plan-hash":
            self.plan_hash = Optional[String](value)
        elif name == "teardown-only":
            self.teardown_only = Optional[String](value)
        else:
            raise Usage("unknown flag --" + name)

    def finish(self) raises Usage -> Args:
        """The arguments the flags make, or the rule they break."""
        if not self.base_url:
            raise Usage("--base-url is required")
        if not self.key_file:
            raise Usage("--key-file is required")
        var mode = RunMode.DryRun()
        if self.teardown_only:
            if self.go or self.plan_hash:
                raise Usage("--teardown-only stands alone")
            mode = RunMode.Teardown(self.teardown_only.value())
        elif self.go:
            mode = RunMode.Go(self.plan_hash.copy())
        elif self.plan_hash:
            raise Usage("--plan-hash goes with --go")
        return Args(
            base_url=self.base_url.value(),
            key_file=self.key_file.value(),
            ca_bundle=self.ca_bundle.copy(),
            key_name=self.key_name.copy(),
            instance_type=self.instance_type.copy(),
            region=self.region.copy(),
            state_file=self.state_file.copy(),
            boot_deadline_ms=_millis(self.boot.or_else(_DEFAULT_BOOT_SECS)),
            wall_cap_ms=_millis(self.wall.or_else(_DEFAULT_WALL_SECS)),
            spend_cap_cents=self.spend.or_else(_DEFAULT_SPEND_CENTS),
            mode=mode^,
        )


def parse(args: List[String]) raises Usage -> Args:
    """Reads `args` (the command line without the program name). Raises
    `Usage` with a sentence for the operator; it never quotes an argument that
    is not a flag name."""
    var found = _Found()
    var i = 0
    while i < len(args):
        var flag = args[i]
        i += 1
        if not flag.startswith("--"):
            raise Usage("unexpected argument")
        var name = String(flag.removeprefix("--"))
        if name == "go":
            found.go = True
        elif name == "ssh-key" or name == "ssh-user" or name == "ssh-command":
            raise Usage("--" + name + " " + String(_NO_SSH))
        else:
            if i >= len(args):
                raise Usage("--" + name + " needs a value")
            found.set(name, args[i])
            i += 1
    return found.finish()
