# =============================================================================
# adopt_checks.mojo: the checks that decide whether the lease of a sidecar can
# be adopted, each over values in memory and directories: the fields of a
# running sidecar (`fields_of`), the labels against them (`agree`), the paths
# against the ones this runtime names (`scratch_fits`, `lease_cgroup`,
# `places`).
#
# The port of `Fields`, `fields_of`, `number`, `first_wrong`, `agree`,
# `scratch_fits`, `lease_cgroup` and `places` of
# `crates/js-agent/src/crun/adopt.rs`.
#
# Differences from Rust:
# - A check that fails raises a `Refused` that holds the `Reason` the pass
#   reports (always an `Inconsistent`), where Rust returns the text and the
#   caller wraps it.
# - Paths are strings compared as components (`paths.same_path`).
# =============================================================================

from js_contain import LeaseCgroup
from js_supervise import exit_record_path

from .layout import Layout
from .labels import (
    LABEL_AGENT,
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from .ledger_types import Booked, Entry, Reason, Supervisor
from .paths import file_name, is_dir, parent_of, same_path, strip_prefix


struct Refused(Copyable, Movable, Writable):
    """A lease that cannot be adopted, and the `Reason` it is removed for."""

    var reason: Reason
    """Why the lease is removed."""

    def __init__(out self, var reason: Reason):
        self.reason = reason^

    @staticmethod
    def inconsistent(why: String) -> Self:
        """A refusal whose reason is that the record does not hold: `why`."""
        return Self(Reason.inconsistent(why))

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason as the report line gives it."""
        writer.write(self.reason)


struct Fields(Copyable, Movable):
    """The version 2 fields of a sidecar in the state running, all present."""

    var allocation: String
    """The lease id."""
    var booked: Booked
    """What the run booked."""
    var started_wall_ms: UInt64
    """When the container started (wall clock)."""
    var wall_ms: UInt64
    """The wall-time limit."""
    var lease_dir: String
    """The lease's directory."""
    var cgroup: String
    """The lease's cgroup directory."""
    var scratch: String
    """The run's scratch directory."""
    var exit_record: String
    """The file the supervisor writes the container's end in."""
    var image_digest: String
    """The digest of the image."""
    var supervisor: Supervisor
    """The supervisor process."""

    def __init__(
        out self,
        var allocation: String,
        var booked: Booked,
        started_wall_ms: UInt64,
        wall_ms: UInt64,
        var lease_dir: String,
        var cgroup: String,
        var scratch: String,
        var exit_record: String,
        var image_digest: String,
        supervisor: Supervisor,
    ):
        self.allocation = allocation^
        self.booked = booked^
        self.started_wall_ms = started_wall_ms
        self.wall_ms = wall_ms
        self.lease_dir = lease_dir^
        self.cgroup = cgroup^
        self.scratch = scratch^
        self.exit_record = exit_record^
        self.image_digest = image_digest^
        self.supervisor = supervisor


def _missing(entry: Entry) -> String:
    """The name of the first field of `entry` that is not recorded; empty
    when all are."""
    if not entry.allocation:
        return "lease id"
    if not entry.booked:
        return "booking"
    if not entry.started_wall_ms:
        return "start"
    if not entry.wall_ms:
        return "wall-time limit"
    if not entry.lease_dir:
        return "lease directory"
    if not entry.cgroup:
        return "cgroup"
    if not entry.scratch:
        return "scratch directory"
    if not entry.exit_record:
        return "exit record"
    if not entry.image_digest:
        return "image"
    if not entry.supervisor:
        return "supervisor"
    return String()


def fields_of(entry: Entry) raises Refused -> Fields:
    """The version 2 fields of `entry`.

    Raises:
        `Refused` (`its <what> is not recorded`) for the first that is
        missing.
    """
    var missing = _missing(entry)
    if missing.byte_length() > 0:
        raise Refused.inconsistent("its " + missing + " is not recorded")
    return Fields(
        entry.allocation.value().copy(),
        entry.booked.value().copy(),
        entry.started_wall_ms.value(),
        entry.wall_ms.value(),
        entry.lease_dir.value().copy(),
        entry.cgroup.value().copy(),
        entry.scratch.value().copy(),
        entry.exit_record.value().copy(),
        entry.image_digest.value().copy(),
        entry.supervisor.value(),
    )


def agree(entry: Entry, fields: Fields) raises Refused:
    """Whether the labels of `entry` say what its fields say: the run, the
    lease, the agent, the wall-time limit and the booking. A label that is
    absent differs from one that is expected, and one that is there differs
    from a disk that is not booked.

    Raises:
        `Refused` (`the label <key> disagrees with the record`) for the first
        label that differs.
    """
    var booked = fields.booked.copy()
    var gpus = String()
    for i in range(len(booked.gpus)):
        if i > 0:
            gpus += ","
        gpus += String(booked.gpus[i])
    var keys = List[String]()
    var wants = List[Optional[String]]()
    keys.append(String(LABEL_RUN))
    wants.append(Optional[String](entry.run_id.copy()))
    keys.append(String(LABEL_LEASE))
    wants.append(Optional[String](fields.allocation.copy()))
    keys.append(String(LABEL_AGENT))
    wants.append(Optional[String](entry.agent.copy()))
    keys.append(String(LABEL_WALL_MS))
    wants.append(Optional[String](String(fields.wall_ms)))
    keys.append(String(LABEL_CPU_MILLIS))
    wants.append(Optional[String](String(booked.cpu_millis)))
    keys.append(String(LABEL_MEMORY_BYTES))
    wants.append(Optional[String](String(booked.memory_bytes)))
    keys.append(String(LABEL_DISK_BYTES))
    if booked.disk_bytes:
        wants.append(Optional[String](String(booked.disk_bytes.value())))
    else:
        wants.append(Optional[String]())
    keys.append(String(LABEL_GPUS))
    wants.append(Optional[String](gpus^))
    keys.append(String(LABEL_SLOT))
    wants.append(Optional[String](String(booked.slot)))
    for i in range(len(keys)):
        if entry.labels.get(keys[i]) != wants[i]:
            raise Refused.inconsistent("the label " + keys[i] + " disagrees with the record")


def scratch_fits(scratch: String, run_id: String, beside: Optional[String]) -> Bool:
    """Whether `scratch` is the scratch directory of the run `run_id`: named
    for it, and, when the leases are made beside the runs' directories in
    `beside`, in that directory."""
    var leaf = file_name(scratch)
    if not leaf or leaf.value() != run_id:
        return False
    if not beside:
        return True
    var parent = parent_of(scratch)
    return Bool(parent) and same_path(parent.value(), beside.value())


def lease_cgroup(layout: Layout, name: String, recorded: String) -> Optional[LeaseCgroup]:
    """The cgroup of the lease `name` that the sidecar records as `recorded`:
    the one this layout names for the lease, or a lease cgroup of an earlier
    layout of the unit: a directory, not a link, below the cgroup mount, whose
    last part is `name` and whose parent is named like the cgroup the leases'
    cgroups are made in. Nothing for any other path."""
    var derived = layout.derived_cgroup(name)
    if derived and same_path(recorded, derived.value().dir()):
        return derived^
    var found = strip_prefix(recorded, layout.mount)
    if not found:
        return None
    var relative = found.take()
    var count = len(relative)
    if count == 0:
        return None
    for i in range(count):
        if relative[i] == "..":
            return None
    var parent_leaf = Optional[String]()
    if count >= 2:
        parent_leaf = Optional[String](relative[count - 2].copy())
    if relative[count - 1] != name or parent_leaf != file_name(layout.actions):
        return None
    if not is_dir(recorded):
        return None
    var parent = String()
    for i in range(count - 1):
        parent += "/" + relative[i]
    if count == 1:
        parent = String("/")
    return layout.cgroup_in(parent, name)


def _first_wrong(names: List[String], holds: List[Bool]) -> Optional[String]:
    """The name of the first check that does not hold."""
    for i in range(len(names)):
        if not holds[i]:
            return Optional[String](names[i].copy())
    return None


def places(layout: Layout, entry: Entry, fields: Fields) raises Refused -> LeaseCgroup:
    """Whether the paths `fields` records are the ones this layout names for
    the lease of `entry` (its cgroup may be one of an earlier layout), and are
    directories. The cgroup the lease is in.

    Raises:
        `Refused` for the first path that is not the one this agent makes,
        and then for the first that is gone or is a link.
    """
    var lease = layout.lease_dirs(entry.name)
    var cgroup = lease_cgroup(layout, entry.name, fields.cgroup)
    if not cgroup:
        raise Refused.inconsistent("the cgroup is not the one this agent makes")
    var beside = Optional[String]()
    if layout.leases_beside():
        beside = parent_of(lease.dir)
    var names: List[String] = ["lease directory", "exit record", "scratch directory"]
    var holds = List[Bool]()
    holds.append(same_path(fields.lease_dir, lease.dir))
    holds.append(same_path(fields.exit_record, exit_record_path(lease.dir)))
    holds.append(scratch_fits(fields.scratch, entry.run_id, beside))
    var wrong = _first_wrong(names, holds)
    if wrong:
        raise Refused.inconsistent("the " + wrong.value() + " is not the one this agent makes")
    var made = cgroup.take()
    var present = List[Bool]()
    present.append(is_dir(fields.lease_dir))
    present.append(is_dir(made.dir()))
    present.append(is_dir(fields.scratch))
    var names_again: List[String] = ["lease directory", "cgroup", "scratch directory"]
    var gone = _first_wrong(names_again, present)
    if gone:
        raise Refused.inconsistent("the " + gone.value() + " is gone or is a link")
    return made^
