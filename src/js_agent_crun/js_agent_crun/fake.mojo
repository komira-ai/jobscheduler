# =============================================================================
# fake.mojo: the fakes the tests run over: the supervisors and process table
# (`FakeProcesses`, the one fake of `hosts.Processes`, which the tests of the
# runtime use too), a `crun` that answers `state` and deletes, and a node of
# scratch directories in which a lease stands as a running sidecar names it.
#
# The fakes hold what a test sets and note what the runtime asked, so a test
# needs no root, no process and no `crun`; the files a lease is made of are
# real files in a directory of the test's own (`Node`), and the time of
# anything is the caller's. Nothing here reads the machine: the supervisor a
# start gives is the id the test sets.
# =============================================================================

from js_contain import SuperviseError, SuperviseErrorKind
from js_supervise import Supervised, SupervisorId
from js_types import TextMap
from std.os import makedirs
from std.os.path import realpath
from std.tempfile import mkdtemp

from .layout import Layout
from .hosts import LeaseContainers, PidAnswer, Processes
from .labels import (
    KEYING_JOB,
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_KEYING,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from .ledger import Ledger
from .ledger_types import Booked, Entry, Supervisor
from .names import container_name
from .paths import removed


struct FakeProcesses(Processes, Movable):
    """The supervisors a test scripts: which are alive, which user they run
    as, which lease each supervises, and the handle a start gives."""

    var supervisor: SupervisorId
    """The supervisor a start gives a handle on; it names no process until the
    test sets one."""
    var start_fails: String
    """Why every start fails; empty: a start is made."""
    var starts: List[String]
    """The names of the containers a supervisor was started for, in order."""
    var live: List[SupervisorId]
    """The supervisors that are alive."""
    var user: UInt32
    """The user every process runs as."""
    var supervising: List[SupervisorId]
    """The supervisors that supervise a lease, each with its lease in
    `leases`."""
    var leases: List[String]
    """The lease directory each of `supervising` supervises."""
    var ended: List[String]
    """What was ended, as `<pid>@<start> <lease>`, in order."""

    def __init__(out self, user: UInt32 = 1000):
        self.supervisor = SupervisorId(UInt32.MAX, 0)
        self.start_fails = String()
        self.starts = List[String]()
        self.live = List[SupervisorId]()
        self.user = user
        self.supervising = List[SupervisorId]()
        self.leases = List[String]()
        self.ended = List[String]()

    def start(mut self, lease: String, name: String) raises SuperviseError -> Supervised:
        """Notes the start and gives the handle on `supervisor`, or fails as
        the test said."""
        if self.start_fails.byte_length() > 0:
            raise SuperviseError(SuperviseErrorKind.NOT_STARTED, self.start_fails.copy())
        self.starts.append(name.copy())
        return Supervised.adopt(lease, self.supervisor)

    def alive(mut self, id: SupervisorId) -> Bool:
        """Whether the test made `id` live."""
        for i in range(len(self.live)):
            if self.live[i] == id:
                return True
        return False

    def runs_as(mut self, id: SupervisorId, uid: UInt32) -> Bool:
        """Whether `uid` is the user every process runs as."""
        return uid == self.user

    def supervises(mut self, id: SupervisorId, lease: String) -> Bool:
        """Whether the test made `id` the supervisor of `lease`."""
        for i in range(len(self.supervising)):
            if self.supervising[i] == id and self.leases[i] == lease:
                return True
        return False

    def end(mut self, id: SupervisorId, lease: String):
        """Notes the end and makes the process not alive."""
        self.ended.append(String(id) + " " + lease)
        var left = List[SupervisorId]()
        for i in range(len(self.live)):
            if self.live[i] != id:
                left.append(self.live[i])
        self.live = left^


struct FakeContainers(LeaseContainers, Movable):
    """A `crun` a test scripts: what `state` says of each container, and which
    removals fail."""

    var user: UInt32
    """The user `crun` runs as for every lease."""
    var named: List[String]
    """The containers `state` has an answer for."""
    var answers: List[PidAnswer]
    """The answer for each of `named`."""
    var failing: List[String]
    """The containers whose removal fails."""
    var removed: List[String]
    """The containers removed, in order."""
    var asked: List[String]
    """The containers `state` was asked of, in order."""

    def __init__(out self, user: UInt32 = 1000):
        self.user = user
        self.named = List[String]()
        self.answers = List[PidAnswer]()
        self.failing = List[String]()
        self.removed = List[String]()
        self.asked = List[String]()

    def say(mut self, name: String, var answer: PidAnswer):
        """Makes `state` of the container `name` answer `answer`."""
        self.named.append(name.copy())
        self.answers.append(answer^)

    def lease_user(mut self, lease: String) -> UInt32:
        """The user every lease is run as."""
        return self.user

    def pid(mut self, name: String, lease: String) -> PidAnswer:
        """The scripted answer; a container with none fails as `crun` does for
        one it does not know."""
        self.asked.append(name.copy())
        for i in range(len(self.named)):
            if self.named[i] == name:
                return PidAnswer(self.answers[i].pid, self.answers[i].why.copy())
        return PidAnswer.failed("crun state: the container does not exist")

    def remove(mut self, name: String, lease: String) -> Optional[String]:
        """Notes the removal; it fails for a container the test made fail."""
        self.removed.append(name.copy())
        for i in range(len(self.failing)):
            if self.failing[i] == name:
                return Optional[String]("crun delete: refused")
        return None


struct Node(Movable):
    """A directory tree of a test: `<root>/oci` the store (the ledger is in it),
    `<root>/runs` the runs' directories with the leases beside them,
    `<root>/cgroup` a cgroup mount whose `js.slice/actions` holds the leases'
    cgroups."""

    var root: String
    """The root of the tree, a real path."""
    var host_id: String
    """The id of the agent."""

    def __init__(out self, var host_id: String = "agent-a") raises:
        self.root = realpath(mkdtemp())
        self.host_id = host_id^
        makedirs(self.root + "/oci", exist_ok=True)
        makedirs(self.root + "/runs", exist_ok=True)
        makedirs(self.root + "/cgroup/js.slice/actions", exist_ok=True)

    def layout(self) -> Layout:
        """The layout a runtime on this tree has."""
        return Layout(
            self.root + "/cgroup",
            "/js.slice/actions",
            self.root + "/oci",
            Optional[String](self.root + "/runs"),
        )

    def ledger(self) raises -> Ledger:
        """The ledger of the agent in this tree's store."""
        return Ledger.open(self.root + "/oci", self.host_id)

    def name(self, run: String) raises -> String:
        """The lease name of `run`."""
        return container_name(self.host_id, run)

    def entry(self, run: String) raises -> Entry:
        """The sidecar of the run `run` in the state running, as a start of
        this agent writes it: every field set, the labels agreeing with them,
        the lease, cgroup, exit record and scratch directory the ones the
        layout names, and the supervisor 7 started at 99 (the lease's cgroup
        and directories are not made: see `stand`)."""
        var name = self.name(run)
        var gpus = List[UInt32]()
        gpus.append(0)
        gpus.append(1)
        var labels = TextMap()
        _ = labels.insert(String(LABEL_RUN), run.copy())
        _ = labels.insert(String(LABEL_LEASE), "lease-1")
        _ = labels.insert(String(LABEL_WALL_MS), "60000")
        _ = labels.insert(String(LABEL_CPU_MILLIS), "1500")
        _ = labels.insert(String(LABEL_MEMORY_BYTES), "1073741824")
        _ = labels.insert(String(LABEL_DISK_BYTES), "2048")
        _ = labels.insert(String(LABEL_GPUS), "0,1")
        _ = labels.insert(String(LABEL_SLOT), "2")
        _ = labels.insert(String(LABEL_KEYING), String(KEYING_JOB))
        var made = Entry.new(self.host_id, run, name, labels)
        made.allocation = Optional[String]("lease-1")
        made.booked = Optional[Booked](Booked(1500, UInt64(1) << 30, Optional[UInt64](2048), gpus^, 2))
        made.wall_ms = Optional[UInt64](60000)
        var lease = self.root + "/runs/.lease-" + name
        made.lease_dir = Optional[String](lease.copy())
        made.cgroup = Optional[String](self.root + "/cgroup/js.slice/actions/" + name)
        made.scratch = Optional[String](self.root + "/runs/" + run)
        made.exit_record = Optional[String](lease + "/exit.json")
        made.image_digest = Optional[String]("sha256:" + String("ab") * 32)
        return made.running(1000, Supervisor(7, 99))

    def stand(self, entry: Entry) raises:
        """Makes the lease directory, the cgroup and the scratch directory
        `entry` names."""
        makedirs(entry.lease_dir.value(), exist_ok=True)
        makedirs(entry.cgroup.value(), exist_ok=True)
        makedirs(entry.scratch.value(), exist_ok=True)

    def remove(self):
        """Removes the tree."""
        _ = removed(self.root)
