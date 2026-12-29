"""`js_host_step`: the host-step layer, in Mojo (docs/design/mojo-jobscheduler.md, step J33).

The port of the Rust crate `js-host-step` (crates/js-host-step): what a program that configures a Linux host does to it,
as data. A planner looks at the host and records only the steps that would change it; an executor prints the plan or
carries it out. The host is a trait: `RealHost` is the machine, `FakeHost` an in-memory one for tests.
"""

from .consts import DRY_RUN_NOTE, GETENT, NOTHING_TO_DO, RUNUSER, SYSTEMCTL, USERADD
from .fake import FakeHost, Node
from .host import Cmd, Host, HostError, HostErrorKind, Ids, Kind, Meta, RunOutput, octal4
from .plan import Account, ExecError, Mode, Plan, Planner, Sink, Step, StringSink, UnitVerb, execute, ids
from .real import RealHost
from .real_run import lossy_utf8
