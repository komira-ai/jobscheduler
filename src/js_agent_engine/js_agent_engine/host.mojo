# =============================================================================
# host.mojo: the agent's own machine, as the runtime looks at it: its `/proc`
# and who may own a directory.
#
# The port of the seams `PidSeen`, `ProcRead`, `ProcLink` and `Chown` of
# crates/js-agent/src/cli_runtime/mod.rs (`pid_in_proc`, `read_proc`,
# `read_proc_link`, `hand_over`) as one trait, `HostView`, so a test gives a
# machine in memory (`js_agent_engine.fake.FakeHost`) and the program gives
# `SystemHost`.
# =============================================================================

from std.os.path import exists

from libc.at_calls import at_cwd, fchownat
from libc.path_calls import readlink


trait HostView(Movable, Deinitable):
    """What the runtime asks of the agent's own machine."""

    def pid_seen(self, pid: UInt32) -> Bool:
        """Whether the process `pid` is in the agent's `/proc`."""
        ...

    def read_proc(self, path: String) -> Optional[String]:
        """The text of a file of the agent's `/proc`, none when it cannot be
        read."""
        ...

    def read_proc_link(self, path: String) -> Optional[String]:
        """The target of a symbolic link of the agent's `/proc`, none when it
        cannot be read."""
        ...

    def hand_over(self, path: String, uid: UInt32, gid: UInt32) -> Optional[String]:
        """Gives the directory `path` itself (a link is not followed) to `uid`
        and `gid`; the system's reason when it cannot."""
        ...


struct SystemHost(HostView, Copyable, Movable):
    """The machine the agent runs on."""

    def __init__(out self):
        pass

    def pid_seen(self, pid: UInt32) -> Bool:
        """Whether `/proc/<pid>` exists."""
        return exists("/proc/" + String(pid))

    def read_proc(self, path: String) -> Optional[String]:
        """The text of the file at `path`."""
        try:
            with open(path, "r") as f:
                return Optional[String](f.read())
        except:
            return None

    def read_proc_link(self, path: String) -> Optional[String]:
        """The target of the link at `path`."""
        try:
            return Optional[String](readlink(path))
        except:
            return None

    def hand_over(self, path: String, uid: UInt32, gid: UInt32) -> Optional[String]:
        """`lchown` of `path`, by path, not through an open descriptor: the
        path is a run's directory the agent made in its private scratch root,
        which nobody else can enter or replace."""
        try:
            fchownat(at_cwd(), path, uid, gid)
        except e:
            return Optional[String](String(e))
        return None
