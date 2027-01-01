# =============================================================================
# adopt.mojo: what a runtime does with the leases an earlier process of the
# same agent left: it takes over the runs that still run and removes the rest.
# `Adopter` is the `SweepHost` of the ledger's start-up pass: `judge` decides
# for each sidecar, `tear_down` removes the lease of one that is not taken over,
# and `recover` goes over the ledger and then removes the leases of this agent's
# name that no sidecar records.
#
# The port of `judge`, `adopted`, `take_over`, `standing`, `run_of`,
# `ended_state`, `recover`, `remove_unrecorded`, `sweep_store_leases`,
# `remove_leftover`, `tear_down`, `report_lines`, `unread_leases` and
# `lease_prefix` of `crates/js-agent/src/crun/adopt.rs`. The checks are in
# `adopt_checks`, the removal in `adopt_teardown`, the labels in `net_labels`, the
# rebuilt container and the end in `adopted_spec`.
#
# A lease is adopted only when everything its sidecar says holds, each part
# read from the host and none assumed: the sidecar is of version 2 and in the
# state running with every field; its labels agree with its fields; the
# lease's directory, cgroup and exit record are the ones this runtime names
# for it, its scratch directory is the run's own, and the directories are
# directories, not links; and either the supervisor left an exit record (the
# run ended while no agent ran, and is reported from the record) or the
# supervisor the sidecar names is the live process it was and, when `crun
# state` names the container's init, that process is in the lease's cgroup.
# A live supervisor with no record and no init named is a run that is ending or
# not yet created: it is adopted and its handle gives the end later.
#
# Out of scope (later steps), with the behaviour the Rust has without them:
# - The egress (J19). A runtime with no egress adopts a run of the level `none`
#   or with no network label, and removes a wired one (`its network: it was
#   wired at <level> and this agent's ceiling is none`). A run with an exit
#   record is adopted whatever its network. Nothing settles after the sweep.
# - The host ports' forwarder (J19): no port can be offered again, so a run
#   that records host ports is adopted and marked lost (`net_labels.lost_ports`).
# - The live logs (J20): nothing is resumed; an ended run's totals are kept in
#   `Adoption.log_totals`.
# - The images and the job file system (J18): no pin is taken or removed, no
#   file-system layer is unmounted, and `remove_orphan` and the guards of
#   `remove_leftover` that belong to the runtime's runs (a create or a removal
#   under way) are the runtime's.
#
# Differences from Rust: the runs the pass takes over are kept by the
# `Adopter` (`adopted`, in the order the ledger judged them) where Rust returns
# them from the sweep; an `Adoption` holds the parts of Rust's `Run` that
# adoption makes (its state is `ended` or `running`); the clock of an adopted
# run is the caller's (`Adoption.running_ms`).
# =============================================================================

from js_contain import ContainerSpec, LeaseCgroup
from js_supervise import ExitRecord, Supervised, SupervisorId, read_exit_record
from js_types import TextMap
from retry import Sleeper

from .adopt_teardown import tear_down_entry, tear_down_lease
from .adopt_checks import Fields, Refused, agree, fields_of, places
from .adopted_spec import Conclusion, adopted_spec, conclude, ended_as
from .layout import Layout, cgroup_dir
from .lease_dirs import LeaseDirs
from .hosts import LeaseContainers, Processes
from .ledger import Ledger
from .ledger_read import debug_quote, version_of
from .ledger_types import (
    Entry,
    Failed,
    LedgerError,
    Left,
    LeftKind,
    Phase,
    ReadKind,
    Reason,
    Removed,
    SweepHost,
    SweepReport,
    VERSION,
)
from .names import NAME_PREFIX, agent_tag, container_name
from .net_labels import (
    HostPort,
    NetLevel,
    RecordedNetwork,
    lost_ports,
    recorded_host_ports,
    recorded_network,
)
from .paths import file_name, file_stem, in_cgroup, join_path, named_in, parent_of, removed


def lease_prefix(host_id: String) -> String:
    """The start of the name of every lease of the agent `host_id`:
    `js-<agent tag>-`."""
    return String(NAME_PREFIX) + agent_tag(host_id) + "-"


struct Failure(Copyable, Movable, Writable):
    """Why a leftover lease was not removed."""

    var message: String
    """The text of the refusal."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct UnreadLease(Copyable, Equatable, Movable):
    """A lease of this agent whose sidecar cannot be read, given to the
    lifecycle as one the pass left alone."""

    var run_id: String
    """The run the lease is of."""
    var lease: String
    """The lease's name."""
    var version: Optional[UInt64]
    """The form the file says it is of, when it says."""
    var why: String
    """Why it cannot be read."""

    def __init__(out self, var run_id: String, var lease: String, version: Optional[UInt64], var why: String):
        self.run_id = run_id^
        self.lease = lease^
        self.version = version
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.run_id == other.run_id
            and self.lease == other.lease
            and self.version == other.version
            and self.why == other.why
        )


struct Totals(Copyable, Equatable, Movable):
    """How many bytes a run wrote to each of its streams."""

    var stdout: UInt64
    """The bytes of the standard output."""
    var stderr: UInt64
    """The bytes of the standard error."""

    def __init__(out self, stdout: UInt64, stderr: UInt64):
        self.stdout = stdout
        self.stderr = stderr

    def __eq__(self, other: Self) -> Bool:
        return self.stdout == other.stdout and self.stderr == other.stderr


struct Adoption(Copyable, Movable):
    """A run a start-up pass took over: its container as its sidecar records
    it, its cgroup, and its state, either ended (`ended`, from its exit
    record) or still running (`running`, the handle that gives its end)."""

    var name: String
    """The lease's name."""
    var entry: Entry
    """The sidecar the run was taken over from."""
    var spec: ContainerSpec
    """The container, rebuilt (`adopted_spec`)."""
    var lease: LeaseDirs
    """The lease's directories."""
    var cgroup: LeaseCgroup
    """The lease's cgroup."""
    var backstop: Optional[UInt64]
    """The OOM count of the actions cgroup when the run was taken over."""
    var host_ports: List[HostPort]
    """The host ports its labels record."""
    var network: Optional[RecordedNetwork]
    """The network its labels record."""
    var ended: Optional[Conclusion]
    """How it ended, for a run whose exit record was there."""
    var log_totals: Optional[Totals]
    """What the run wrote, as its exit record counted, for a run that ended."""
    var running: Optional[Supervised]
    """The handle of its supervisor, for a run that still stands."""
    var since_ms: UInt64
    """When it started (wall clock, milliseconds since the Unix epoch)."""
    var lost: Optional[String]
    """Why its host ports could not be offered again, when they could not."""

    def __init__(
        out self,
        var name: String,
        var entry: Entry,
        var spec: ContainerSpec,
        var lease: LeaseDirs,
        var cgroup: LeaseCgroup,
        backstop: Optional[UInt64],
        var host_ports: List[HostPort],
        var network: Optional[RecordedNetwork],
        since_ms: UInt64,
    ):
        self.name = name^
        self.entry = entry^
        self.spec = spec^
        self.lease = lease^
        self.cgroup = cgroup^
        self.backstop = backstop
        self.host_ports = host_ports^
        self.network = network^
        self.ended = None
        self.log_totals = None
        self.running = None
        self.since_ms = since_ms
        self.lost = None

    def running_ms(self, now_ms: UInt64) -> UInt64:
        """How long the run has run as of `now_ms`: the time since its
        recorded start for a run that stands, 0 for one that ended."""
        if not self.running or now_ms <= self.since_ms:
            return 0
        return now_ms - self.since_ms


struct Adopter[P: Processes, C: LeaseContainers, S: Sleeper](SweepHost, Movable):
    """The `SweepHost` of a runtime's start: takes over what stands and
    removes the rest of the leases of its agent."""

    var layout: Layout
    """Where the leases are."""
    var host_id: String
    """The id of the agent."""
    var processes: Self.P
    """The process table."""
    var containers: Self.C
    """The containers `crun` keeps."""
    var sleeper: Self.S
    """What a cgroup's removal pauses with."""
    var adopted: List[Adoption]
    """The runs taken over, in the order the ledger judged them."""

    def __init__(
        out self,
        var layout: Layout,
        var host_id: String,
        var processes: Self.P,
        var containers: Self.C,
        var sleeper: Self.S,
    ):
        self.layout = layout^
        self.host_id = host_id^
        self.processes = processes^
        self.containers = containers^
        self.sleeper = sleeper^
        self.adopted = List[Adoption]()

    def judge(mut self, entry: Entry) -> Optional[Reason]:
        """Takes over the lease of `entry` (none: it is kept in `adopted`) or
        says why it cannot be."""
        try:
            var run = self._adopt(entry)
            self.adopted.append(run^)
            return None
        except e:
            return Optional[Reason](e.reason.copy())

    def tear_down(mut self, entry: Entry) -> Optional[String]:
        """Removes everything the lease of `entry` made (`tear_down_entry`)."""
        return tear_down_entry(
            self.layout, self.processes, self.containers, self.sleeper, entry
        )

    def _adopt(mut self, entry: Entry) raises Refused -> Adoption:
        """The run the sidecar `entry` stands for.

        Raises:
            `Refused` with the reason the lease is removed.
        """
        if entry.version < VERSION:
            raise Refused(Reason.old_form())
        if entry.state != Optional[Phase](Phase.RUNNING):
            raise Refused(Reason.never_ran())
        var fields = fields_of(entry)
        agree(entry, fields)
        var cgroup = places(self.layout, entry, fields)
        return self._adopted(entry, fields, cgroup^)

    def _adopted(mut self, entry: Entry, fields: Fields, var cgroup: LeaseCgroup) raises Refused -> Adoption:
        """The run of `entry`, whose `fields` were checked, with its state:
        ended, from the exit record its supervisor wrote, or still standing."""
        var host_ports = List[HostPort]()
        try:
            host_ports = recorded_host_ports(entry.labels)
        except e:
            raise Refused.inconsistent(e.message)
        var network = Optional[RecordedNetwork]()
        try:
            network = recorded_network(entry.labels)
        except e:
            raise Refused.inconsistent(e.message)
        var lease = self.layout.lease_dirs(entry.name)
        var backstop = Optional[UInt64]()
        try:
            backstop = Optional[UInt64](cgroup.parent_ooms())
        except:
            pass  # Not readable: no account of the actions cgroup's kills.
        var id = SupervisorId(fields.supervisor.pid, fields.supervisor.start)
        # The supervisor is looked at before the record: one that is gone has
        # written its record already, so a record not there then is one that
        # never will be.
        var alive = self.processes.alive(id)
        var record = Optional[ExitRecord]()
        try:
            record = read_exit_record(fields.lease_dir)
        except e:
            raise Refused.inconsistent("the exit record: " + String(e))
        var ended = Optional[Conclusion]()
        var totals = Optional[Totals]()
        var running = Optional[Supervised]()
        var lost = Optional[String]()
        if record:
            # A container that ended has no network left to take over: its
            # result is kept whatever the network its labels record.
            var made = record.take()
            totals = Optional[Totals](Totals(made.tail.stdout.total, made.tail.stderr.total))
            ended = Optional[Conclusion](conclude(ended_as(lease.dir, made.end), made.tail, cgroup, backstop))
        else:
            if not alive:
                raise Refused.inconsistent("the supervisor has ended and left no exit record")
            var answer = self.containers.pid(entry.name, lease.dir)
            if answer.pid and not in_cgroup(fields.cgroup, answer.pid.value()):
                raise Refused.inconsistent("the container's init is not in the lease's cgroup")
            running = Optional[Supervised](Supervised.adopt(fields.lease_dir, id))
            self._take_over(network)
            lost = lost_ports(host_ports, answer.pid, answer.why)
        var spec = adopted_spec(entry.name, fields.image_digest, lease, cgroup.name())
        var run = Adoption(
            entry.name.copy(),
            entry.copy(),
            spec^,
            lease^,
            cgroup^,
            backstop,
            host_ports^,
            network^,
            fields.started_wall_ms,
        )
        run.ended = ended^
        run.log_totals = totals^
        run.running = running^
        run.lost = lost^
        return run^

    def _take_over(self, network: Optional[RecordedNetwork]) raises Refused:
        """Takes over the network of an adopted run that may still run. This
        runtime has no egress, so its ceiling is `none`: a run of the level
        `none`, or that records no network, has nothing to take over, and a
        wired one is refused.

        Raises:
            `Refused` for a run that was wired.
        """
        if not network or network.value().level == NetLevel.NONE:
            return
        raise Refused.inconsistent(
            "its network: it was wired at "
            + network.value().level.name()
            + " and this agent's ceiling is none"
        )

    def recover(mut self, ledger: Ledger) raises LedgerError -> SweepReport:
        """The start-up pass: adopts the runs of this agent that still stand,
        removes the rest of its leases, and removes the leases of its name that
        no sidecar records. The runs taken over are in `adopted`.

        Raises:
            `LedgerError` when the ledger cannot be listed.
        """
        var report = ledger.sweep(self)
        self.remove_unrecorded(ledger, report)
        self.sweep_store_leases()
        return report^

    def remove_unrecorded(mut self, ledger: Ledger, mut report: SweepReport):
        """Removes the leases of this agent's name that no sidecar records (a
        directory beside the runs, or a cgroup), reporting each. A name that
        has any file in the ledger, even one that cannot be read, is left."""
        var prefix = lease_prefix(self.host_id)
        var probe = self.layout.lease_dirs(prefix).dir
        var marker = String()
        var leaf = file_name(probe)
        if leaf:
            marker = leaf.take()
        var root = String()
        var above = parent_of(probe)
        if above:
            root = above.take()
        var found = named_in(root, marker)
        var more = named_in(cgroup_dir(self.layout.mount, self.layout.actions), prefix)
        for i in range(len(more)):
            var seen = False
            for k in range(len(found)):
                if found[k] == more[i]:
                    seen = True
            if not seen:
                found.append(more[i].copy())
        _sort(found)
        for i in range(len(found)):
            var name = prefix + found[i]
            if ledger.read(name):
                continue
            var why = tear_down_lease(
                self.layout, self.processes, self.containers, self.sleeper, name, None
            )
            if why:
                report.failed.append(Failed(found[i].copy(), name^, why.take()))
            else:
                report.removed.append(Removed(found[i].copy(), name^, TextMap(), Reason.no_record()))

    def sweep_store_leases(mut self):
        """Removes the leases of this agent that an agent from before the
        leases were beside the runs left in the store (`<scratch>/js-<tag>-<run
        id>`), whatever the ledger says. One that cannot be removed stays for
        the next start."""
        if not self.layout.leases_beside():
            return
        var prefix = lease_prefix(self.host_id)
        var rest = named_in(self.layout.scratch, prefix)
        for i in range(len(rest)):
            _ = removed(join_path(self.layout.scratch, prefix + rest[i]))

    def remove_leftover(mut self, ledger: Ledger, name: String) raises Failure -> Bool:
        """Removes the lease `name` of an earlier process, if the ledger holds
        it as this agent's. Whether it did.

        Raises:
            `Failure` when the sidecar is another agent's or cannot be read
            (it is left alone), or the removal failed (the sidecar stays, and
            the call can be made again).
        """
        var found = ledger.read(name)
        if not found:
            return False
        var read = found.take()
        if read.kind == ReadKind.MINE or read.kind == ReadKind.TORN:
            var why = ledger.discard(read.entry.value(), self)
            if why:
                raise Failure(why.take())
            return True
        if read.kind == ReadKind.FOREIGN:
            raise Failure("it belongs to agent " + debug_quote(read.entry.value().agent))
        raise Failure("its sidecar is not well formed: " + read.why)


def _sort(mut names: List[String]):
    """Puts `names` in the order of their bytes."""
    for i in range(1, len(names)):
        var at = i
        while at > 0 and names[at] < names[at - 1]:
            var held = names[at].copy()
            names[at] = names[at - 1].copy()
            names[at - 1] = held^
            at -= 1


def report_lines(report: SweepReport) -> List[String]:
    """One line for each run a runtime took over, each lease it removed and
    each it could not remove, when it opened, then one for each sidecar it
    cannot read. The lines are for the operator and name no host path."""
    var lines = List[String]()
    for i in range(len(report.adopted)):
        lines.append("crun: adopted job " + report.adopted[i])
    for i in range(len(report.removed)):
        lines.append(
            "crun: removed the lease of job " + report.removed[i].run_id + ": " + String(report.removed[i].reason)
        )
    for i in range(len(report.failed)):
        lines.append(
            "crun: could not remove the lease of job " + report.failed[i].run_id + ": " + report.failed[i].why
        )
    # A sidecar this process cannot read (a form it does not know, or a broken
    # file) names a lease it neither takes over nor removes: its job, if it
    # still runs, goes on with no agent to bound it. That is said, never left
    # silent. Another agent's sidecar is that agent's.
    for i in range(len(report.left)):
        if report.left[i].kind == LeftKind.MALFORMED:
            lines.append(
                "crun: left the lease "
                + file_stem(report.left[i].path)
                + " alone: its sidecar cannot be read ("
                + report.left[i].why
                + "), so its job, if it still runs, is neither taken over nor stopped"
            )
    return lines^


def unread_leases(left: List[Left], host_id: String) -> List[UnreadLease]:
    """The leases of this agent among the files of the ledger left alone: each
    sidecar that cannot be read whose file is named `<lease>.json`, the lease
    being a name this agent gives a run, with the version the file says.
    Another agent's sidecar, and a file whose name is no lease name of this
    agent, is not one."""
    var prefix = lease_prefix(host_id)
    var out = List[UnreadLease]()
    for i in range(len(left)):
        if left[i].kind != LeftKind.MALFORMED:
            continue
        var leaf = file_name(left[i].path)
        if not leaf or not leaf.value().endswith(".json"):
            continue
        var lease = String(leaf.value()[byte=0 : leaf.value().byte_length() - 5])
        if not lease.startswith(prefix):
            continue
        var run_id = String(lease[byte=prefix.byte_length() : lease.byte_length()])
        try:
            _ = container_name(host_id, run_id)
        except:
            continue
        out.append(UnreadLease(run_id^, lease^, version_of(left[i].path), left[i].why.copy()))
    return out^
