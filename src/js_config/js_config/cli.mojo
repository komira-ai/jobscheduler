# =============================================================================
# cli.mojo: the command line of js-lease-server, declared.
#
# The port of the `Cli` struct of `crates/js-lease-server/src/config.rs` and of
# `given` / `NEED_AGENT_POOL` of `flags.rs`. `server_command` declares every
# flag of the Rust `Cli` (58, `--config` first) in the order the Rust struct
# declares them, with the value names clap prints, the defaults as text, the
# hidden flags hidden and the repeatable ones repeatable. The values are read
# (and the ranges and the parsers of each flag applied) by `flags.read_flags`;
# komira's `cli_flags` knows only the kinds of a flag, so a flag with a custom
# parser is declared as a string, and a flag with a range as an integer (read
# as i64, as clap reads it) or an unsigned (read as u64).
#
# Three things of the Rust `Cli` are not declared here, because `cli_flags`
# cannot say them as clap does, and `flags.read_flags` does them instead:
# `required_unless_present = "config"` of `--state-file`, `--boot` and
# `--token-file`, and the conflicts of `--usage-off` with `--estimate-feed` and
# `--usage-db` (clap names the flag given first; `cli_flags` names the later).
# =============================================================================

from cli_flags import Command, Flag

from js_config.text import contains_word

comptime PROGRAM = "js-lease-server"
"""The name of the program, as the usage lines and `--version` print it."""

comptime ABOUT = "Serves the job scheduler over an authenticated HTTP JSON API"
"""What `--help` says the program is."""

def NEED_AGENT_POOL() -> List[String]:
    """The flags that mean something only beside `--agent-pool-config`, as the
    Rust `NEED_AGENT_POOL` lists them, with their dashes."""
    var out = List[String]()
    out.append(String("--agent-hello-burst"))
    out.append(String("--agent-hello-interval"))
    out.append(String("--require-host-credential"))
    out.append(String("--placement"))
    out.append(String("--estimate-feed"))
    out.append(String("--cpu-slack"))
    out.append(String("--pack-limit"))
    out.append(String("--backfill-bounds-enforced"))
    out.append(String("--backfill-margin"))
    out.append(String("--score-balance"))
    out.append(String("--score-slack-tolerance-ppm"))
    out.append(String("--key-share-percent"))
    out.append(String("--placement-curves"))
    out.append(String("--placement-kind-curves"))
    out.append(String("--curve-hosts"))
    out.append(String("--memory-curve-hosts"))
    out.append(String("--cold-cpu-millis"))
    out.append(String("--cold-memory-bytes"))
    out.append(String("--cold-memory-bytes-on"))
    out.append(String("--cold-cpu-millis-on"))
    out.append(String("--job-listen"))
    return out^


def server_command(version: String) -> Command:
    """The command line of the server: every flag of the Rust `Cli`, in its
    declaration order, answering `--version` with `js-lease-server {version}`.
    """
    var command = Command(String(PROGRAM), String(ABOUT)).with_version(version)
    command = command^.flag(
        Flag.string(
            "config",
            "The configuration file: a `[server]` table and `[[pool]]` tables."
            " It replaces every other flag",
        )
    )
    command = command^.flag(
        Flag.string("listen", "The address to listen on").default(
            "127.0.0.1:7300"
        )
    )
    command = command^.flag(
        Flag.string(
            "job-listen",
            "Serves the job service (gRPC and its HTTP/JSON gateway, one port,"
            " the bearer token) here, and opens the job store, which per-job"
            " heartbeats then update",
        )
    )
    command = command^.flag(
        Flag.string(
            "metrics-listen",
            "Serves the operator's metrics (a `GET` of the route `metrics`, the"
            " Prometheus text format, no token) here, to private peers only",
        )
    )
    command = command^.flag(
        Flag.string(
            "ready-listen",
            "Serves the readiness route (a `GET` of `readyz`, plain HTTP, no"
            " token) here, on a loopback address only, and waits for the"
            " store's writer lock when another process holds it instead of"
            " refusing to start",
        )
    )
    command = command^.flag(
        Flag.string(
            "state-file",
            "The base path of the server's state files (`.agents`, `.scaler`,"
            " `.jobs`, and `usage.db` beside it)",
        )
    )
    command = command^.flag(
        Flag.choice(
            "boot",
            "`initialise` is the first start: a live elastic pool may have no"
            " records yet",
            ["initialise", "resume"],
        )
    )
    command = command^.flag(
        Flag.string(
            "pool-config",
            "Removed: the agentless hosts-file pool is no longer served",
        ).hidden()
    )
    command = command^.flag(
        Flag.string(
            "token-file",
            "A file holding the bearer token. It must be owner-only (mode 0600"
            " or 0400)",
        )
    )
    command = command^.flag(
        Flag.string(
            "client-token",
            "One more client of the job service, as `NAME=PATH`: its name (1 to"
            " 40 letters, digits, `.`, `_` and `-`, not `default`) and a file"
            " holding its own bearer token, checked as `--token-file` is",
        ).value("NAME=PATH").repeatable()
    )
    command = command^.flag(
        Flag.string(
            "client-class",
            "The priority class of the jobs of a client of `--client-token`, as"
            " `NAME=CLASS`",
        ).value("NAME=CLASS").repeatable()
    )
    command = command^.flag(
        Flag.string(
            "agent-token-file",
            "Accepted and ignored, with a warning at start: agents are admitted"
            " by host certificate only",
        ).hidden()
    )
    command = command^.flag(
        Flag.string(
            "agent-pool-config",
            "Turns agent registration on: the TOML file describing the pool"
            " that registering hosts join (its name, class, machine limit,"
            " shape, capabilities and timing)",
        ).repeatable()
    )
    command = command^.flag(
        Flag.integer(
            "agent-hello-burst",
            "The hellos one host may say in a burst before it is held to one"
            " per `--agent-hello-interval`",
        ).default("60")
    )
    command = command^.flag(
        Flag.string(
            "agent-hello-interval",
            "How often a host that spent its burst is allowed one more hello",
        ).default("1s")
    )
    command = command^.flag(
        Flag.switch(
            "require-host-credential",
            "Accepted and ignored, with a warning at start: agents are admitted"
            " by host certificate only",
        ).hidden()
    )
    command = command^.flag(
        Flag.string(
            "placement",
            "Deprecated, and does nothing: `js-sched` places every lease on a"
            " host that registered itself, choosing among the hosts with room",
        )
    )
    command = command^.flag(
        Flag.string(
            "cpu-slack",
            "How far above a host's cores the placement engine may charge it,"
            " as a multiplier of the cores from 1.0 to 2.0 with at most three"
            " decimals, such as `1.1`",
        )
    )
    command = command^.flag(
        Flag.string(
            "pack-limit",
            "How full the placement engine packs a host before it places on"
            " the least full one, as a fraction of the host's capacity from"
            " 0.0 to 1.0 with at most three decimals, such as `0.5`",
        )
    )
    command = command^.flag(
        Flag.integer(
            "score-balance",
            "How much of the other resource's leftover the placement score's"
            " fit counts beside the binding one, from 0 to 4",
        )
    )
    command = command^.flag(
        Flag.integer(
            "score-slack-tolerance-ppm",
            "How far a host may be charged above its capacity, in millionths of"
            " the capacity from 0 to 1000000, before the placement score"
            " counts the excess against it",
        )
    )
    command = command^.flag(
        Flag.integer(
            "key-share-percent",
            "The share of a host's CPU, in percent from 0 to 100, that the"
            " leases of one action key may take before the placement score"
            " prefers another host",
        )
    )
    command = command^.flag(
        Flag.choice(
            "backfill-bounds-enforced",
            "Whether the placement engine trusts a job's wall limit as its"
            " end, `true` or `false`",
            ["true", "false"],
        )
    )
    command = command^.flag(
        Flag.string(
            "backfill-margin",
            "What a backfilled job keeps spare before the host it runs on is"
            " free, as a duration such as `90s` or `2m`; one minute unless"
            " given",
        )
    )
    command = command^.flag(
        Flag.string(
            "placement-curves",
            "Whether the placement engine learns a CPU and a memory profile for"
            " each job class from its runs' series: `off` (the default),"
            " `shadow` or `on`",
        ).default("off")
    )
    command = command^.flag(
        Flag.string(
            "curve-hosts",
            "The hosts that book by curve under `--placement-curves on`, as"
            " host ids separated by commas (or the flag given again)",
        ).value("HOST,...").repeatable()
    )
    command = command^.flag(
        Flag.string(
            "placement-kind-curves",
            "What a job whose class has no CPU curve does with its kind's"
            " curve: `off`, `shadow` or `on` (the default)",
        ).default("on")
    )
    command = command^.flag(
        Flag.string(
            "curve-max-wait-seconds",
            "Removed: a job whose class books by its curve waits until its"
            " curve fits, however long",
        ).value("SECONDS").hidden()
    )
    command = command^.flag(
        Flag.string(
            "memory-curve-hosts",
            "The hosts, among those `--curve-hosts` names (any, without it),"
            " that book memory by each job's memory curve at its age",
        ).value("HOST,...").repeatable()
    )
    command = command^.flag(
        Flag.unsigned(
            "cold-cpu-millis",
            "The CPU, in millicores from 250, a queued job that names no CPU"
            " books while no run of its class, its fallback class or its"
            " client has a CPU sample, by default 22000 (22 cores)",
        ).default("22000")
    )
    command = command^.flag(
        Flag.unsigned(
            "cold-memory-bytes",
            "The memory, in bytes from 1073741824 (1 GiB), a queued job that"
            " names no memory books while no class, fallback class or client"
            " has a fresh run",
        ).default("4294967296")
    )
    command = command^.flag(
        Flag.string(
            "cold-memory-bytes-on",
            "The memory a queued job whose `os` constraint is `OS` books in"
            " place of `--cold-memory-bytes`: `OS=BYTES`, such as"
            " `macos=4294967296`",
        ).value("OS=BYTES").repeatable()
    )
    command = command^.flag(
        Flag.string(
            "cold-cpu-millis-on",
            "The CPU a queued job whose `os` constraint is `OS` books in place"
            " of `--cold-cpu-millis`: `OS=MILLIS`, such as `macos=1000`",
        ).value("OS=MILLIS").repeatable()
    )
    command = command^.flag(
        Flag.switch(
            "estimate-feed",
            "Deprecated, and does nothing: no lease is costed by an estimate"
            " any more",
        )
    )
    command = command^.flag(
        Flag.string(
            "tick",
            "How often the table is ticked (expiries, retries, pending starts)",
        ).default("5s")
    )
    command = command^.flag(
        Flag.string("tls-cert", "The PEM certificate chain to serve over TLS")
    )
    command = command^.flag(
        Flag.string(
            "tls-key",
            "The PEM private key of the certificate: owner-only (0600 or 0400)",
        )
    )
    command = command^.flag(
        Flag.string(
            "agent-client-ca",
            "The PEM file of the CA certificates (hostkeeper's) that sign the"
            " host certificates of the hosts' agents",
        )
    )
    command = command^.flag(
        Flag.integer(
            "max-connections",
            "The most connections held open at once, handshaking, idle or busy",
        ).default("256")
    )
    command = command^.flag(
        Flag.string(
            "handshake-timeout",
            "How long a TLS client has to finish its handshake",
        ).default("10s")
    )
    command = command^.flag(
        Flag.string(
            "header-timeout",
            "How long a client has to send the head of a request, from the"
            " connection's start and again after each response on it",
        ).default("10s")
    )
    command = command^.flag(
        Flag.string(
            "read-timeout",
            "How long a read from a client may make no progress before the"
            " connection is closed",
        ).default("30s")
    )
    command = command^.flag(
        Flag.string(
            "write-timeout",
            "How long a write to a client may make no progress before the"
            " connection is closed",
        ).default("10s")
    )
    command = command^.flag(
        Flag.integer(
            "max-requests", "The most requests served on one connection"
        ).default("100")
    )
    command = command^.flag(
        Flag.string(
            "drain-timeout",
            "How long a stop waits for the requests in flight before it cuts"
            " what is left",
        ).default("10s")
    )
    command = command^.flag(
        Flag.string(
            "drain-hold",
            "How long after a termination signal the server keeps serving, with"
            " its readiness route already answering 503",
        ).default("15s")
    )
    command = command^.flag(
        Flag.string(
            "usage-db",
            "The file the per-minute usage of the nodes and the learned cost"
            " curves are kept in. Beside `--state-file`, as `usage.db`, unless"
            " given",
        )
    )
    command = command^.flag(
        Flag.switch(
            "usage-off", "Turns the recording of usage, and its read routes, off"
        )
    )
    command = command^.flag(
        Flag.unsigned(
            "profile-store-bytes",
            "The most bytes the learned cost curves may take in the usage file",
        ).default("268435456")
    )
    command = command^.flag(
        Flag.unsigned(
            "history-retention-days",
            "How many days the record of each ended allocation is kept in the"
            " usage file",
        ).default("90")
    )
    command = command^.flag(
        Flag.string(
            "job-retention",
            "How long an ended job's record and result are kept after the job"
            " ends: a whole count of days (`7d`) or a duration such as `36h` or"
            " `90m`, at least one minute",
        ).default("7d")
    )
    command = command^.flag(
        Flag.string(
            "job-feed-retention",
            "How many of the newest changes the job store's change feed keeps:"
            " a whole number, at least 1; 100000 unless given",
        ).default("100000")
    )
    command = command^.flag(
        Flag.string(
            "job-allocation-retention",
            "How long a freed allocation's row is kept after its free: a whole"
            " count of days (`14d`) or a duration such as `36h` or `90m`, at"
            " least one minute",
        ).default("14d")
    )
    command = command^.flag(
        Flag.string(
            "max-job-wall",
            "The most a submitted job's wall limit may be: a whole count of"
            " days (`30d`) or a duration such as `12h` or `90m`, at least one"
            " second; 30 days unless given",
        )
    )
    command = command^.flag(
        Flag.string(
            "store",
            "A file holding the store's connection, one line: `postgres://...`,"
            " `postgresql://...`, or `sqlite:<path>` (needs"
            " --allow-sqlite-store)",
        )
    )
    command = command^.flag(
        Flag.switch("allow-sqlite-store", "Accepts a `sqlite:` store")
    )
    command = command^.flag(
        Flag.string(
            "store-unreachable-after",
            "How long the store paths of the tick may fail tick after tick"
            " before the route `healthz` answers 503 `store unreachable`",
        ).default("60s")
    )
    command = command^.flag(
        Flag.choice(
            "log-level",
            "The least severe level of the lines the server writes: error,"
            " warn, info, debug or trace",
            ["error", "warn", "info", "debug", "trace"],
        ).default("info")
    )
    return command^


def given_flags(args: List[String], command: Command) -> List[String]:
    """The long flags `args` typed besides `--config`, with their dashes, each
    once, in the order of their first occurrence. A default is not typed; a
    flag typed with its default value is. A value is not a flag: the argument
    after a flag that takes one (written without `=`) is skipped. `args` must
    be a command line `command` accepts."""
    var found = List[String]()
    var i = 0
    while i < len(args):
        var arg = args[i].copy()
        i += 1
        if not (arg.startswith("--") and arg.byte_length() > 2):
            continue
        var eq = arg.find("=").or_else(-1)
        var name = String(arg[byte=2:]) if eq < 0 else String(arg[byte=2:eq])
        var at = -1
        for j in range(len(command.flags)):
            if command.flags[j].name == name:
                at = j
        if at < 0:
            continue
        if eq < 0 and command.flags[at].takes_value():
            i += 1
        if name == "config":
            continue
        var flag = String("--", name)
        if not contains_word(found, flag):
            found.append(flag^)
    return found^
