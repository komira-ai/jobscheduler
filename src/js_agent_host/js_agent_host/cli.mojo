# =============================================================================
# cli.mojo: the flags of js-agent, as the Rust build for Linux declares them.
#
# The port of the `Cli` struct of `crates/js-agent/src/cli.rs` and of the
# structs it flattens (`IdentityFlags`, `HostIdFlags`, `ProviderFlags`,
# `HostPortFlags`, `SampleFlags`, and on Linux `platform::Flags` with the
# scratch volume and VM flags), reduced to what the words of a command line
# need: `agent_flags` lists the 102 long flags in the order clap lists them,
# with whether a flag takes a value, may be given again, and takes a value that
# starts with `-`. A flag of a part this release does not serve (design
# section 5.2) is refused by name by `not_served_flag`, before the parser reads
# the command line; the flags that were removed (`REMOVED`) and the flags of the
# other platform's build (`MACOS_ONLY`) are refused by `removed_flag`, as the
# Rust `removed_flag` refuses them, with its texts.
#
# Differences from Rust: the scans read `String`s, which are UTF-8 already, so
# the Rust cases of a word that is not UTF-8 do not exist here. `REMOVED` and
# `MACOS_ONLY` are functions that give a fresh list (Mojo has no module-level
# list value).
# =============================================================================

comptime PROGRAM = "js-agent"
"""The name of the program, as the usage lines and `--version` print it."""

comptime EXIT_USAGE = 2
"""The exit status of a command line the agent refuses: clap's status for a bad
flag, and the Rust `exit::USAGE`."""


@fieldwise_init
struct Part(Equatable, ImplicitlyCopyable):
    """The part of the agent a flag belongs to. A refusal by name says which
    part the flag is of; `HELLO` and `IGNORED` are the parts this release
    serves."""

    var _value: Int

    comptime HELLO = Part(0)
    """The hello of the host: served."""
    comptime SESSION = Part(1)
    """The session with the lease server."""
    comptime HEALTH = Part(2)
    """The health route."""
    comptime IDENTITY = Part(3)
    """The cloud identity of the hello."""
    comptime LIFECYCLE = Part(4)
    """The job lifecycle."""
    comptime MOUNTS = Part(5)
    """The mount roots."""
    comptime PROVIDERS = Part(6)
    """The node-local mount providers."""
    comptime HOST_PORTS = Part(7)
    """The host ports."""
    comptime SAMPLES = Part(8)
    """The usage samples."""
    comptime QUOTA = Part(9)
    """The scratch quota."""
    comptime RUN_FILES = Part(10)
    """The run files."""
    comptime LOGS = Part(11)
    """The live logs."""
    comptime READINESS = Part(12)
    """The readiness hook."""
    comptime IMAGES = Part(13)
    """The image pulls."""
    comptime BUNDLES = Part(14)
    """The bundle store."""
    comptime CRUN = Part(15)
    """The crun runtime."""
    comptime ENGINE = Part(16)
    """The container engine."""
    comptime EGRESS = Part(17)
    """The egress."""
    comptime GPU = Part(18)
    """The GPU passthrough."""
    comptime FUSE = Part(19)
    """FUSE."""
    comptime VM = Part(20)
    """The VM backend."""
    comptime IGNORED = Part(21)
    """Accepted and ignored with a warning: served."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def served(self) -> Bool:
        """Whether this release serves the flags of the part: the hello's, and
        the ones it accepts and ignores."""
        return self == Part.HELLO or self == Part.IGNORED

    def words(self) -> String:
        """The words a refusal names the part with (`the crun runtime`)."""
        var v = self._value
        if v == 0:
            return String("the hello of the host")
        if v == 1:
            return String("the session with the lease server")
        if v == 2:
            return String("the health route")
        if v == 3:
            return String("the cloud identity of the hello")
        if v == 4:
            return String("the job lifecycle")
        if v == 5:
            return String("mount roots")
        if v == 6:
            return String("node-local mount providers")
        if v == 7:
            return String("host ports")
        if v == 8:
            return String("usage samples")
        if v == 9:
            return String("the scratch quota")
        if v == 10:
            return String("run files")
        if v == 11:
            return String("live logs")
        if v == 12:
            return String("the readiness hook")
        if v == 13:
            return String("image pulls")
        if v == 14:
            return String("the bundle store")
        if v == 15:
            return String("the crun runtime")
        if v == 16:
            return String("the container engine")
        if v == 17:
            return String("egress")
        if v == 18:
            return String("GPU passthrough")
        if v == 19:
            return String("FUSE")
        if v == 20:
            return String("the VM backend")
        return String("a flag that is accepted and ignored")


@fieldwise_init
struct AgentFlag(Copyable, Movable):
    """One long flag of the agent, as the scans of a command line need it."""

    var name: String
    """The name, without its dashes."""
    var takes_value: Bool
    """Whether the flag takes a value (it is not a switch)."""
    var repeatable: Bool
    """Whether the flag may be given more than once."""
    var hyphen_values: Bool
    """Whether the value may start with `-` (`allow_hyphen_values`)."""
    var part: Part
    """The part of the agent the flag belongs to."""


def _one(mut table: List[AgentFlag], name: String, part: Part):
    """Adds a flag that takes one value, given at most once."""
    table.append(AgentFlag(name.copy(), True, False, False, part))


def _many(mut table: List[AgentFlag], name: String, part: Part):
    """Adds a flag that takes a value and may be given again."""
    table.append(AgentFlag(name.copy(), True, True, False, part))


def _switch(mut table: List[AgentFlag], name: String, part: Part):
    """Adds a switch: a flag that takes no value."""
    table.append(AgentFlag(name.copy(), False, False, False, part))


def agent_flags() -> List[AgentFlag]:
    """The 102 long flags of the Rust build for Linux, in clap's order: the
    flags of `Cli` as declared, each flattened struct at the place of its
    field."""
    var t = List[AgentFlag]()
    _one(t, "server", Part.HELLO)
    _one(t, "server-address", Part.SESSION)
    _one(t, "flags-file", Part.HELLO)
    _one(t, "token-file", Part.IGNORED)
    _one(t, "host-cert", Part.SESSION)
    _one(t, "host-key", Part.SESSION)
    _one(t, "instance-file", Part.IGNORED)
    # IdentityFlags.
    _one(t, "identity-source", Part.IDENTITY)
    _one(t, "identity-metadata-url", Part.IDENTITY)
    _one(t, "identity-audience", Part.IDENTITY)
    _one(t, "ca-cert", Part.SESSION)
    _one(t, "pool", Part.HELLO)
    # HostIdFlags.
    _one(t, "host-id", Part.HELLO)
    _one(t, "host-id-from-facts", Part.HELLO)
    _many(t, "label", Part.HELLO)
    _many(t, "capability", Part.HELLO)
    _one(t, "cpu-millis", Part.HELLO)
    _one(t, "memory-bytes", Part.HELLO)
    _one(t, "gpus", Part.HELLO)
    _one(t, "gpu-class", Part.HELLO)
    _many(t, "mount-root", Part.MOUNTS)
    _many(t, "mount-root-ro", Part.MOUNTS)
    # ProviderFlags.
    _many(t, "mount-provider", Part.PROVIDERS)
    _many(t, "mount-provider-user", Part.PROVIDERS)
    _one(t, "mount-provider-wait", Part.PROVIDERS)
    # HostPortFlags.
    _many(t, "host-port", Part.HOST_PORTS)
    # SampleFlags.
    _switch(t, "cpu-series", Part.SAMPLES)
    _switch(t, "memory-series", Part.SAMPLES)
    _switch(t, "host-second-samples", Part.SAMPLES)
    _switch(t, "scratch-quota", Part.QUOTA)
    _one(t, "scratch-default-gib", Part.QUOTA)
    _one(t, "scratch-max-inodes", Part.QUOTA)
    _one(t, "scratch-quota-failures", Part.QUOTA)
    _one(t, "scratch-usage-wait-secs", Part.QUOTA)
    _one(t, "scratch-abandon-limit", Part.QUOTA)
    _one(t, "job-tmp-gib", Part.QUOTA)
    _one(t, "scratch-low-water-gib", Part.HELLO)
    _one(t, "scratch-root", Part.HELLO)
    _one(t, "run-files-root", Part.RUN_FILES)
    _one(t, "state-root", Part.LIFECYCLE)
    _one(t, "health-listen", Part.HEALTH)
    _switch(t, "no-jobs", Part.HELLO)
    # platform::Flags of the Linux build.
    _switch(t, "allow-host-jobs", Part.CRUN)
    _switch(t, "allow-fuse-jobs", Part.FUSE)
    _switch(t, "allow-fuse-device", Part.FUSE)
    _many(t, "watch-dir", Part.CRUN)
    _one(t, "container-bin", Part.ENGINE)
    _switch(t, "allow-container-engine", Part.ENGINE)
    _one(t, "crun-bin", Part.CRUN)
    _one(t, "image-budget-gib", Part.IMAGES)
    _one(t, "cpu-ceiling", Part.CRUN)
    _one(t, "job-user", Part.CRUN)
    _one(t, "supervisor-memory-min", Part.CRUN)
    _many(t, "gpu-device", Part.GPU)
    _many(t, "gpu-mount", Part.GPU)
    _many(t, "gpu-env", Part.GPU)
    _one(t, "container-user", Part.ENGINE)
    _one(t, "container-subuid", Part.ENGINE)
    _one(t, "container-host", Part.ENGINE)
    _one(t, "container-pull", Part.ENGINE)
    _one(t, "container-tmp-size", Part.ENGINE)
    _many(t, "container-add-host", Part.ENGINE)
    _one(t, "egress", Part.EGRESS)
    _many(t, "egress-allow", Part.EGRESS)
    _many(t, "egress-target-allow", Part.EGRESS)
    _many(t, "egress-dns", Part.EGRESS)
    _many(t, "egress-forward-port", Part.EGRESS)
    _one(t, "egress-pool", Part.EGRESS)
    _one(t, "egress-ip", Part.EGRESS)
    _one(t, "egress-nft", Part.EGRESS)
    _one(t, "egress-nsenter", Part.EGRESS)
    _one(t, "actions-cgroup", Part.ENGINE)
    _one(t, "gpu-toolkit-hook", Part.GPU)
    _many(t, "image-allow-loopback", Part.IMAGES)
    _one(t, "settle-ms", Part.CRUN)
    _one(t, "taint-recheck-ms", Part.CRUN)
    # crun_scratch::VolumeFlags.
    _one(t, "scratch-image", Part.QUOTA)
    _one(t, "scratch-image-gib", Part.QUOTA)
    _one(t, "scratch-device", Part.QUOTA)
    # vm::VmFlags.
    _one(t, "vm-driver", Part.VM)
    _one(t, "vm-store", Part.VM)
    _one(t, "log-file-cap", Part.LOGS)
    _one(t, "readiness-hook", Part.READINESS)
    t.append(AgentFlag("readiness-hook-arg", True, True, True, Part.READINESS))
    _many(t, "image-allow", Part.IMAGES)
    _many(t, "registry-credentials", Part.IMAGES)
    _one(t, "stop-grace", Part.LIFECYCLE)
    _one(t, "drain-wait", Part.LIFECYCLE)
    _one(t, "silence-stop", Part.LIFECYCLE)
    _one(t, "bundle-store", Part.BUNDLES)
    _one(t, "bundle-budget-gib", Part.BUNDLES)
    _one(t, "bundle-low-water-gib", Part.BUNDLES)
    _one(t, "bundle-pull", Part.BUNDLES)
    _many(t, "bundle-registry-allow", Part.BUNDLES)
    _many(t, "bundle-registry-allow-private", Part.BUNDLES)
    _one(t, "bundle-min-age-min", Part.BUNDLES)
    _one(t, "bundle-keep-file", Part.BUNDLES)
    _one(t, "bundle-deny-file", Part.BUNDLES)
    _one(t, "bundle-prefetch-file", Part.BUNDLES)
    _one(t, "bundle-trust", Part.BUNDLES)
    _one(t, "bundle-allow-file", Part.BUNDLES)
    _one(t, "read-model", Part.BUNDLES)
    return t^


@fieldwise_init
struct RemovedFlag(Copyable, Movable):
    """A flag that was removed, and the refusal that says what to give
    instead."""

    var name: String
    """The flag, without its dashes."""
    var refusal: String
    """The text the refusal prints (after `js-agent: `)."""


def REMOVED() -> List[RemovedFlag]:
    """The flags that were removed, each with the refusal that names what to
    give instead, as the Rust `REMOVED` lists them."""
    var out = List[RemovedFlag]()
    out.append(
        RemovedFlag(
            "container-network",
            "--container-network: removed. A job run through the container"
            " engine now always has network none. For networking run crun (the"
            " Linux build's runtime) with --egress, and ask for a network per"
            " job in the job's network field",
        )
    )
    out.append(
        RemovedFlag(
            "container-egress-allow",
            "--container-egress-allow: removed. Use --egress allow-list with"
            " --egress-allow on the crun runtime, or the job's network field",
        )
    )
    out.append(
        RemovedFlag(
            "container-nft",
            "--container-nft: removed together with --container-network. The"
            " crun runtime's nft program is --egress-nft",
        )
    )
    out.append(
        RemovedFlag(
            "runtime",
            "--runtime: removed. The runtime is the build's: a Linux build"
            " runs crun (or, with --allow-container-engine and --container-bin,"
            " the container engine), a macOS build the native runtime of"
            " --native-accounts; --no-jobs starts an agent that runs no job",
        )
    )
    return out^


def MACOS_ONLY() -> List[String]:
    """The flags only a macOS build has (`platform::MACOS_ONLY`), without
    their dashes: a Linux build refuses them by name."""
    var out = List[String]()
    out.append("native-accounts")
    out.append("native-account-range")
    out.append("native-account-ready")
    out.append("native-homes")
    out.append("native-network")
    out.append("native-deny-read")
    out.append("native-max-file-mib")
    out.append("native-max-processes")
    out.append("native-tool-root")
    out.append("native-pf-uid-start")
    out.append("native-pf-uid-count")
    out.append("native-pf-endpoint")
    out.append("native-pf-anchor")
    out.append("native-pf-state-dir")
    out.append("native-pfctl")
    out.append("native-trees-root")
    out.append("native-put-root")
    out.append("native-put-user")
    return out^


def foreign_flag(name: String) -> String:
    """The refusal of `name` (a flag of `MACOS_ONLY`, without its dashes) on
    this Linux build."""
    return String(
        "--",
        name,
        ": macOS only (a flag of the native runtime): this Linux build runs"
        " its jobs with crun, or with the container engine of"
        " --allow-container-engine",
    )


def _long_names(args: List[String]) -> List[String]:
    """The names of the long flags `args` (the program name first) gives, in
    order, read as clap reads the words: a bare `--` ends them, `--name=value`
    carries its value, and a known flag that takes a value and is not given one
    with `=` takes the next word, unless that word starts with `-` and the flag
    does not take values that start with one."""
    var table = agent_flags()
    var names = List[String]()
    var i = 1
    while i < len(args):
        var word = args[i].copy()
        i += 1
        if not word.startswith("--"):
            continue
        if word.byte_length() == 2:
            break
        var eq = word.find("=").or_else(-1)
        var attached = eq >= 0
        var name = String(word[byte=2:]) if not attached else String(
            word[byte=2:eq]
        )
        names.append(name.copy())
        if attached:
            continue
        for flag in table:
            if flag.name != name:
                continue
            if flag.takes_value and i < len(args):
                if flag.hyphen_values or not args[i].startswith("-"):
                    i += 1
            break
    return names^


def removed_flag(args: List[String]) -> Optional[String]:
    """The refusal of the first removed flag (`REMOVED`) or flag of the other
    platform (`MACOS_ONLY`) that `args` gives, the program name first, as
    `--flag value` or `--flag=value`; none when it gives none. A removed name
    that is the value of another flag is not taken for a flag."""
    var removed = REMOVED()
    var foreign = MACOS_ONLY()
    for name in _long_names(args):
        for entry in removed:
            if entry.name == name:
                return Optional[String](entry.refusal.copy())
        for other in foreign:
            if other == name:
                return Optional[String](foreign_flag(name))
    return None


def not_served_flag(args: List[String]) -> Optional[String]:
    """The refusal by name of the first flag `args` gives (the program name
    first, read as `removed_flag` reads it) whose part this release does not
    serve; none when every flag given is served, ignored or unknown."""
    var table = agent_flags()
    for name in _long_names(args):
        for flag in table:
            if flag.name == name and not flag.part.served():
                return Optional[String](
                    String(
                        "--",
                        name,
                        ": ",
                        flag.part.words(),
                        " is not served by this release yet; the Rust release"
                        " of js-agent serves it",
                    )
                )
    return None
