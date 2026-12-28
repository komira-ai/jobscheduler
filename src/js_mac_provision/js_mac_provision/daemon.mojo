# =============================================================================
# daemon.mojo: the LaunchDaemons of the js-agent package: the agent and the daemon that keeps the pool's pf anchor
# loaded (`pf_pool_plist`).
#
# The port of `crates/js-mac-provision/src/daemon.rs`. The agent is described by flags and nothing else: no
# environment variable; its plist names a flags file (`FLAGS_FILE`), which holds only more flags. It does not run at
# load. `KeepAlive` holds it while `GATE`, the host's flags file, exists, which is launchd's form of the unit's
# `ConditionPathExists`. The gate is the flags file: a Mac joins by hostkeeper's host certificate alone, which the
# flags file names beside its server and pool, and the plist names no certificate path itself. The package runs no
# install script: the update hook bootstraps the plists, and the agent starts once the host has its flags. launchd
# then starts it again after every exit, a clean one included (the agent exits 0 after it has drained), at most once
# in `THROTTLE_SECS`. The programs are the package's own files under `BIN_DIR`; the agent's host-specific flags
# (server, pool, network mode) are read from `FLAGS_FILE`, which a per-group configuration package installs.
#
# The agent starts with 65536 open files, soft and hard (`SoftResourceLimits` and `HardResourceLimits`,
# `NumberOfFiles`), not with launchd's default soft limit of 256: it serves many runs at once, each with pipes, log
# streams, lease files and connections. The supervisors it starts inherit its limit, and each lowers its job's to the
# job's share of the Mac's open-file table (`js-agent`'s `native::open_files`). The kernel holds the limit to its
# own per-process cap (`kern.maxfilesperproc`) where that is lower.
#
# The agent runs at nice -10 (`Nice`), above the jobs it runs, so a Mac kept busy by its jobs still takes a start at
# once: the Mac's form of the `cpu.weight` the Linux agent gives its own cgroup. A child inherits its parent's nice,
# so each process the agent starts to run a job puts a nice below 0 back at 0 before the job runs: the supervisor of
# a native job (`js-agent`'s `mac_supervisor`, its `limits` step), and `js-vmm lease`, for itself and the VM helpers
# it starts. A job runs at the nice it had before, and nothing caps its threads. `ProcessType` stays unset: the jobs
# keep the scheduling they had, and the nice alone puts the agent above them.
#
# The pf daemon is of another kind: it runs at load and every `PF_POOL_INTERVAL_SECS` seconds, as root, and each run
# is `js-agent` `PF_ANCHOR_VERB` `--flags-file` `FLAGS_FILE`, which loads the anchor the agent's own flags name
# unless it is in force already, and does nothing while the file is absent or sets no `--native-network=on` (see
# `apply` and `agent_flags`).
#
# Differences from the Rust code: `Daemon.agent` is a static method (Rust's `Daemon::agent()`).
# =============================================================================

from .launchd import LABEL, escape, plist_head, render_plist

# The label of the agent's daemon, and the name of its plist without `.plist`.
comptime AGENT_LABEL = "js-agent"
# Everything the package installs, apart from the plists, lies under this directory.
comptime PREFIX = "/Library/Application Support/js-agent"
# The directory of the package's programs.
comptime BIN_DIR = "/Library/Application Support/js-agent/bin"
# Where the daemons write their output.
comptime LOG_DIR = "/Library/Application Support/js-agent/log"
# The update hook's state directory.
comptime UPDATE_DIR = "/Library/Application Support/js-agent/update"
# Where launchd reads the daemons from.
comptime LAUNCH_DAEMONS_DIR = "/Library/LaunchDaemons"
# The file of the agent's host-specific flags, which a configuration package installs.
comptime FLAGS_FILE = "/etc/js-agent/flags"
# The path whose existence lets the daemons run: the flags file.
comptime GATE = FLAGS_FILE
# Seconds launchd gives the agent to exit after SIGTERM before it kills it (`ExitTimeOut`): the unit's
# `TimeoutStopSec`, the drain the agent's default flags ask for, 10 + 10 + 30 s, with room for the engine calls.
# `launchctl bootout` returns when the agent has exited, so whatever stops it must wait at least this long.
comptime AGENT_EXIT_TIMEOUT_SECS: UInt32 = 120
# The open-files limit, soft and hard, of the agent.
comptime OPEN_FILES: UInt32 = 65536
# The agent's nice value (`Nice`): above the jobs, which run at 0.
comptime AGENT_NICE: Int = -10
# Seconds launchd waits between two starts of a daemon.
comptime THROTTLE_SECS: UInt32 = 30
# The label of the daemon that keeps the pool's pf anchor loaded.
comptime PF_POOL_LABEL = LABEL
# Seconds between two runs of the pf daemon, after the one at load.
comptime PF_POOL_INTERVAL_SECS: UInt32 = 30
# The verb of the agent's program that loads the anchor, which the pf daemon runs.
comptime PF_ANCHOR_VERB = "__pf-anchor"


def pf_pool_plist() -> String:
    """The property list of the pf daemon: `js-agent __pf-anchor --flags-file` with the agent's flags file, at load
    and every `PF_POOL_INTERVAL_SECS` seconds, as root. Fixed, like the agent's: the policy is read from the flags
    file at each run, never written into the plist."""
    var args = List[String]()
    args.append(PF_ANCHOR_VERB)
    args.append("--flags-file")
    args.append(FLAGS_FILE)
    return render_plist(String(BIN_DIR) + "/js-agent", args, PF_POOL_INTERVAL_SECS)


def _open_files(key: String) -> String:
    """The dictionary `key` (`SoftResourceLimits` or `HardResourceLimits`) that sets the open-files limit."""
    return (
        "\t<key>"
        + key
        + "</key>\n\t<dict>\n\t\t<key>NumberOfFiles</key>\n\t\t<integer>"
        + String(OPEN_FILES)
        + "</integer>\n\t</dict>\n"
    )


struct Daemon(Copyable, Movable, Equatable):
    """A LaunchDaemon: its `label`, its `program` (by absolute path), the `args` after the program, the seconds
    launchd gives the program to exit after SIGTERM before it kills it (`exit_timeout_secs`) and the stem of its log
    files in `LOG_DIR` (`log_stem`)."""

    var label: String
    var program: String
    var args: List[String]
    var exit_timeout_secs: UInt32
    var log_stem: String

    def __init__(
        out self,
        var label: String,
        var program: String,
        var args: List[String],
        exit_timeout_secs: UInt32,
        var log_stem: String,
    ):
        self.label = label^
        self.program = program^
        self.args = args^
        self.exit_timeout_secs = exit_timeout_secs
        self.log_stem = log_stem^

    @staticmethod
    def agent() -> Self:
        """The agent's daemon, with the exit timeout `AGENT_EXIT_TIMEOUT_SECS`. The host's own flags are in
        `FLAGS_FILE`."""
        var args = List[String]()
        args.append("--flags-file")
        args.append(FLAGS_FILE)
        args.append("--state-root")
        args.append("/var/db/js-agent/state")
        args.append("--scratch-root")
        args.append("/var/db/js-agent/scratch/runs")
        return Self(
            String(AGENT_LABEL), String(BIN_DIR) + "/js-agent", args^, AGENT_EXIT_TIMEOUT_SECS, String("js-agent")
        )

    def render(self) -> String:
        """The property list."""
        var text = plist_head()
        text += "\t<key>Label</key>\n\t<string>" + self.label + "</string>\n"
        text += "\t<key>ProgramArguments</key>\n\t<array>\n"
        text += "\t\t<string>" + escape(self.program) + "</string>\n"
        for i in range(len(self.args)):
            text += "\t\t<string>" + escape(self.args[i]) + "</string>\n"
        text += "\t</array>\n\t<key>UserName</key>\n\t<string>root</string>\n"
        text += "\t<key>RunAtLoad</key>\n\t<false/>\n"
        text += (
            "\t<key>KeepAlive</key>\n\t<dict>\n\t\t<key>PathState</key>\n\t\t<dict>\n\t\t\t<key>"
            + String(GATE)
            + "</key>\n\t\t\t<true/>\n\t\t</dict>\n\t</dict>\n"
        )
        text += "\t<key>ThrottleInterval</key>\n\t<integer>" + String(THROTTLE_SECS) + "</integer>\n"
        text += "\t<key>ExitTimeOut</key>\n\t<integer>" + String(self.exit_timeout_secs) + "</integer>\n"
        text += _open_files("SoftResourceLimits")
        text += _open_files("HardResourceLimits")
        text += "\t<key>Nice</key>\n\t<integer>" + String(AGENT_NICE) + "</integer>\n"
        text += "\t<key>StandardOutPath</key>\n\t<string>" + String(LOG_DIR) + "/" + self.log_stem + ".log</string>\n"
        text += (
            "\t<key>StandardErrorPath</key>\n\t<string>"
            + String(LOG_DIR)
            + "/"
            + self.log_stem
            + ".err.log</string>\n"
        )
        text += "</dict>\n</plist>\n"
        return text^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.label == other.label
            and self.program == other.program
            and self.args == other.args
            and self.exit_timeout_secs == other.exit_timeout_secs
            and self.log_stem == other.log_stem
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
