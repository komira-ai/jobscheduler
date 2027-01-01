# =============================================================================
# test_ledger.mojo: the sidecar ledger and its start-up pass, over a scratch
# directory and a stand-in for the removal of a lease.
#
# Ports every test of crates/js-agent/src/crun/ledger_tests.rs, in their
# order:
#   a_sweep_removes_this_agents_leases_and_sidecars,
#   two_agents_on_one_store_never_sweep_each_others_leases,
#   a_sidecar_that_is_malformed_is_left_alone_and_reported,
#   a_crash_between_the_sidecar_and_the_lease_is_swept,
#   a_lease_that_cannot_be_removed_keeps_its_sidecar_for_the_next_sweep,
#   a_sidecar_is_read_back_with_its_labels_and_forgotten_by_name,
#   a_sidecar_is_never_written_over_and_a_bad_name_is_refused,
#   a_sidecar_that_cannot_be_removed_is_an_error_and_a_failed_lease,
#   a_ledger_cannot_open_over_a_file_and_is_private,
#   a_sidecar_is_recorded_rewritten_and_forgotten_with_no_sync_of_its_directory,
#   a_torn_sidecar_of_this_agent_is_removed_with_its_lease_not_left_alone,
#   a_file_that_is_not_a_torn_sidecar_of_this_agent_is_left_alone,
#   a_sweep_removes_this_agents_temporary_files_and_only_those,
#   a_version_2_sidecar_is_read_back_with_every_field,
#   a_version_1_sidecar_is_read_as_this_agents_without_the_new_fields,
#   a_sidecar_is_rewritten_whole_and_a_failed_rewrite_leaves_the_old_one,
#   a_sweep_keeps_the_leases_the_judge_takes_over_and_removes_the_rest_with_the_reason
#   and a_sidecar_says_its_version_whatever_else_it_holds.
#
# Differences from the Rust tests: the stand-in for the removal of leases is a
# `SweepHost` (it keeps the run ids it judged and the names it was asked to
# remove in lists; a lease is the directory `<root>/<name>`); the file named
# `js-\xff.json` of the malformed-sidecar test is not made (a Mojo `String`
# holds UTF-8, and komira's `list_dir` refuses such a name: the pass would
# fail with a `LedgerError`), so that test counts ten files left alone, not
# eleven; the sweep's removals and judgements are asserted in the order the
# pass makes them (torn sidecars first, then the others, each in file-name
# order), where Rust sorts the names before it compares; the text of a failed
# system call is komira's, so a test asserts the words of the ledger's own
# reasons and the kinds; the test of the ledger's directory closed to reading
# states its reason and does nothing when the user is root (for whom a closed
# directory opens). A test removes its directories when it ends; one that
# fails leaves them.
#
# Catches: a sweep that leaves this agent's leases or sidecars behind, one that
# removes another agent's lease, one that acts on a file that is not a
# well-formed sidecar of its own name, a lease whose sidecar was lost to a
# crash, a sidecar dropped for a lease that could not be removed, a sidecar
# written over another, a name that reaches outside the ledger, a `forget`
# that reports a removal that did not happen, a ledger that opens over a file
# or in a directory others can read, a start that waits for a sync of the
# ledger's directory, a torn sidecar kept for ever or a file that is not one
# taken for one, temporary files reported or left, a field of version 2 lost
# on the way to the disk and back, a sidecar of version 1 refused, a rewrite
# that is not whole, a lease the judge kept that was removed, and a version a
# file says that is not reported.
# =============================================================================

from std.os import listdir, makedirs, mkdir, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import OpenFlags, at_cwd, fchmodat, openat
from libc.dir_walk import list_dir
from libc.path_calls import lstat
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid

from js_types import TextMap

from js_agent_crun.labels import LABEL_AGENT, LABEL_RUN
from js_agent_crun.ledger import Ledger
from js_agent_crun.ledger_read import version_of
from js_agent_crun.ledger_types import (
    Booked,
    Entry,
    Failed,
    IoErrorKind,
    Left,
    LedgerError,
    LedgerIoError,
    LeftKind,
    Phase,
    Read,
    ReadKind,
    Reason,
    Removed,
    Supervisor,
    SweepHost,
    SweepReport,
    TORN,
)
from js_agent_crun.names import agent_tag, container_name


# ---- helpers ----------------------------------------------------------------


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _scratch() raises -> String:
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _put(path: String, body: List[UInt8]) raises:
    """Makes the file `path` hold `body`."""
    var file = RawWriteFd.open_truncate(path)
    if len(body) > 0:
        file.write_bytes(Span(body))
    file.close()


def _put_text(path: String, text: String) raises:
    """Makes the file `path` hold `text`."""
    _put(path, _bytes(text))


def _read_text(path: String) raises -> String:
    """The text of the file `path`."""
    with open(path, "r") as f:
        return f.read()


def _json_of(entry: Entry) -> String:
    """The text of the bytes the ledger writes for `entry`."""
    var bytes = entry.to_json()
    return String(unsafe_from_utf8=Span(bytes))


def _name(agent: String, run: String) raises -> String:
    """The lease name of `agent`'s run `run`."""
    return container_name(agent, run)


def _entry(agent: String, run: String) raises -> Entry:
    """The sidecar of `agent`'s run `run`."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), run.copy())
    return Entry.new(agent, run, _name(agent, run), labels)


def _file_of(ledger: Ledger, entry: Entry) -> String:
    """The file the sidecar of `entry` is in."""
    return ledger.dir + "/" + entry.name + ".json"


def _files(ledger: Ledger) raises -> List[String]:
    """Everything in the ledger's directory, by name."""
    var names = List[String]()
    for item in list_dir(ledger.dir):
        names.append(item.path.copy())
    return names^


def _only(name: String) -> List[String]:
    """A list of the one name."""
    var names = List[String]()
    names.append(name.copy())
    return names^


def _is_read(got: Optional[Read], want: Read) -> Bool:
    """Whether `got` is `want`."""
    return Bool(got) and got.value() == want


def _has(text: String, part: String) -> Bool:
    """Whether `text` holds `part`."""
    return Bool(text.find(part))


def _record_error(ledger: Ledger, entry: Entry) -> Optional[LedgerIoError]:
    """Why `record` of `entry` fails, or none."""
    try:
        ledger.record(entry)
    except e:
        return Optional[LedgerIoError](e.copy())
    return None


def _rewrite_error(ledger: Ledger, entry: Entry) -> Optional[LedgerIoError]:
    """Why `rewrite` of `entry` fails, or none."""
    try:
        ledger.rewrite(entry)
    except e:
        return Optional[LedgerIoError](e.copy())
    return None


def _forget_error(ledger: Ledger, name: String) -> Optional[LedgerIoError]:
    """Why `forget` of `name` fails, or none."""
    try:
        ledger.forget(name)
    except e:
        return Optional[LedgerIoError](e.copy())
    return None


def _open_error(scratch: String, agent: String) -> Optional[LedgerError]:
    """Why the ledger of `agent` cannot be opened in `scratch`, or none."""
    try:
        _ = Ledger.open(scratch, agent)
    except e:
        return Optional[LedgerError](e.copy())
    return None


struct Leases(SweepHost):
    """A stand-in for the removal of leases: a lease is a directory
    `<root>/<name>`, which may not exist (a crash before it was made). What
    the pass asks is recorded."""

    var root: String
    """The directory the leases are in."""
    var ledger_dir: String
    """The ledger's directory (for the mode that replaces a sidecar)."""
    var mode: Int
    """0: the lease is removed; 1: it cannot be (`busy`); 2: its sidecar is
    replaced by a directory."""
    var keep_run: String
    """The run id `judge` takes over (none when empty)."""
    var refuse: Reason
    """Why `judge` refuses a run that is not `keep_run`."""
    var asked: List[String]
    """The names `tear_down` was asked for, in order."""
    var judged: List[String]
    """The run ids `judge` was asked about, in order."""
    var kept: List[String]
    """The names of the leases `judge` took over (its values)."""

    def __init__(out self, root: String, ledger_dir: String):
        self.root = root.copy()
        self.ledger_dir = ledger_dir.copy()
        self.mode = 0
        self.keep_run = String()
        self.refuse = Reason.never_ran()
        self.asked = List[String]()
        self.judged = List[String]()
        self.kept = List[String]()

    def make(self, name: String) raises:
        """Makes the lease `name`: a directory with a file in it."""
        makedirs(self.root + "/" + name + "/root", exist_ok=True)
        _put_text(self.root + "/" + name + "/root/file", "x")

    def judge(mut self, entry: Entry) -> Optional[Reason]:
        """Takes over the run `keep_run`, refuses the rest with `refuse`."""
        self.judged.append(entry.run_id.copy())
        if entry.run_id == self.keep_run:
            self.kept.append(entry.name.copy())
            return None
        return Optional[Reason](self.refuse.copy())

    def tear_down(mut self, entry: Entry) -> Optional[String]:
        """Removes the lease directory, or fails as `mode` says."""
        self.asked.append(entry.name.copy())
        if self.mode == 1:
            return Optional[String]("busy")
        if self.mode == 2:
            var path = self.ledger_dir + "/" + entry.name + ".json"
            try:
                remove(path)
                mkdir(path)
            except e:
                return Optional[String](String(e))
            return None
        _remove_tree(self.root + "/" + entry.name)
        return None


def _sweep_all(ledger: Ledger, mut leases: Leases) raises -> SweepReport:
    """The sweep of `ledger` that takes over no lease."""
    return ledger.sweep(leases)


def _removed(entry: Entry) -> Removed:
    """The report of the removal of `entry`'s lease for no start."""
    return Removed(entry.run_id.copy(), entry.name.copy(), entry.labels.copy(), Reason.never_ran())


def _full(agent: String, run: String) raises -> Entry:
    """The sidecar of a run of `agent` that runs, every field of version 2 set."""
    var made = _entry(agent, run)
    made.allocation = Optional[String]("lease-1")
    var gpus = List[UInt32]()
    gpus.append(0)
    gpus.append(3)
    made.booked = Optional[Booked](Booked(1500, UInt64(1) << 30, Optional[UInt64](4096), gpus^, 1))
    made.wall_ms = Optional[UInt64](60000)
    made.lease_dir = Optional[String]("/leases/one")
    made.cgroup = Optional[String]("/cgroup/one")
    made.scratch = Optional[String]("/runs/r1")
    made.exit_record = Optional[String]("/leases/one/exit.json")
    made.image_digest = Optional[String]("sha256:abc")
    return made.running(1_700_000, Supervisor(42, 777))


# ---- the tests --------------------------------------------------------------


# Catches: a sweep that leaves this agent's leases or sidecars behind, or reports a lease it did not remove.
def test_a_sweep_removes_this_agents_leases_and_sidecars() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var one = _entry("agent-a", "r1")
    var two = _entry("agent-a", "r2")
    ledger.record(one)
    leases.make(one.name)
    ledger.record(two)
    leases.make(two.name)
    var report = _sweep_all(ledger, leases)
    var removed = List[Removed]()
    removed.append(_removed(one))
    removed.append(_removed(two))
    assert_true(report.removed == removed, "both leases are reported with their run, name and labels")
    assert_equal(report.removed[0].labels.get(String(LABEL_AGENT)).value(), "agent-a")
    assert_true(len(report.failed) == 0 and len(report.left) == 0)
    assert_true(len(_files(ledger)) == 0, "a sidecar stayed")
    assert_false(isdir(dir + "/leases/" + one.name))
    assert_false(isdir(dir + "/leases/" + two.name))
    _remove_tree(dir)


# Catches: two agents on one host removing each other's leases, or reading the other's sidecar as their own.
def test_two_agents_on_one_store_never_sweep_each_others_leases() raises:
    var dir = _scratch()
    var a = Ledger.open(dir, "agent-a")
    var b = Ledger.open(dir, "agent-b")
    var leases = Leases(dir + "/leases", a.dir)
    var mine = _entry("agent-a", "r1")
    var theirs = _entry("agent-b", "r1")
    assert_true(mine.name != theirs.name, "one run id, two leases")
    a.record(mine)
    leases.make(mine.name)
    b.record(theirs)
    leases.make(theirs.name)
    assert_true(_is_read(a.read(theirs.name), Read.foreign(theirs.copy())))
    assert_true(_is_read(b.read(mine.name), Read.foreign(mine.copy())))

    var report = _sweep_all(a, leases)
    assert_true(leases.asked == _only(mine.name), "only a's lease is asked for")
    assert_equal(len(report.removed), 1)
    var left = List[Left]()
    left.append(Left.foreign(_file_of(b, theirs), "agent-b"))
    assert_true(report.left == left)
    assert_true(isdir(leases.root + "/" + theirs.name), "b's lease went")
    assert_true(_files(a) == _only(theirs.name + ".json"))

    report = _sweep_all(b, leases)
    assert_equal(len(report.removed), 1)
    assert_equal(len(report.left), 0)
    assert_equal(len(_files(b)), 0)
    _remove_tree(dir)


# Catches: a sweep that acts on a file that is not a well-formed sidecar of its own name, or one bad file stopping the good one.
def test_a_sidecar_that_is_malformed_is_left_alone_and_reported() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var good = _entry("agent-a", "good")
    ledger.record(good)
    leases.make(good.name)

    var other = _entry("agent-a", "other")
    var text = _json_of(other)
    var at = ledger.dir + "/"
    _put_text(at + "js-0000000000000001-garbage.json", "not json")
    _put_text(at + "js-0000000000000002-old.json", text.replace('"version":2', '"version":9'))
    _put_text(at + "js-0000000000000003-extra.json", '{"extra":1,' + String(text[byte=1:]))
    # The sidecar of run `other`, under the name of run `moved`.
    _put_text(at + _entry("agent-a", "moved").name + ".json", text)
    _put_text(at + "..json", text)
    # Under its own name, but of an agent that does not give that name.
    _put_text(at + other.name + ".json", text.replace('"agent":"agent-a"', '"agent":"agent-zz"'))
    symlink(at + good.name + ".json", at + "js-0000000000000004-link.json")
    mkdir(at + "js-0000000000000005-dir.json")
    _put_text(at + "js-0000000000000006-big.json", String(" ") * (70 * 1024))
    _put_text(at + ".js-0000000000000007-tmp.tmp", text)
    var before = _files(ledger)

    var report = _sweep_all(ledger, leases)
    assert_true(leases.asked == _only(good.name), "only the good one")
    assert_equal(len(report.removed), 1)
    assert_equal(len(report.failed), 0)
    var kept = List[String]()
    for name in before:
        if name != good.name + ".json":
            kept.append(name.copy())
    assert_true(_files(ledger) == kept, "a malformed file was removed")
    assert_equal(len(kept), 10)
    assert_equal(len(report.left), len(kept))
    for left in report.left:
        assert_true(left.kind == LeftKind.MALFORMED, left.path)
        assert_true(left.path.startswith(ledger.dir) and left.why.byte_length() > 0, left.path)
    assert_true(islink(at + "js-0000000000000004-link.json"))
    _remove_tree(dir)


# Catches: a lease lost to a crash between its sidecar and its directory, or a sidecar swept twice.
def test_a_crash_between_the_sidecar_and_the_lease_is_swept() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var never = _entry("agent-a", "never")
    var partly = _entry("agent-a", "partly")
    ledger.record(never)
    ledger.record(partly)
    makedirs(leases.root + "/" + partly.name, exist_ok=True)

    var report = _sweep_all(ledger, leases)
    var wanted = List[String]()
    wanted.append(never.name.copy())
    wanted.append(partly.name.copy())
    assert_true(leases.asked == wanted, "the removal is asked for each")
    assert_equal(len(report.removed), 2)
    assert_equal(len(_files(ledger)), 0)
    assert_false(isdir(leases.root + "/" + partly.name))
    var again = _sweep_all(ledger, leases)
    assert_true(again == SweepReport(), "nothing is left to sweep")
    _remove_tree(dir)


# Catches: a sidecar dropped for a lease that could not be removed, so nothing would remove it later.
def test_a_lease_that_cannot_be_removed_keeps_its_sidecar_for_the_next_sweep() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var stuck = _entry("agent-a", "stuck")
    ledger.record(stuck)
    leases.make(stuck.name)

    leases.mode = 1
    var report = _sweep_all(ledger, leases)
    assert_equal(len(report.removed), 0)
    var stuck_report = List[Failed]()
    stuck_report.append(Failed("stuck", stuck.name.copy(), "busy"))
    assert_true(report.failed == stuck_report)
    assert_true(_files(ledger) == _only(stuck.name + ".json"))

    leases.mode = 0
    report = _sweep_all(ledger, leases)
    assert_equal(len(report.removed), 1)
    assert_equal(len(_files(ledger)), 0)
    assert_false(isdir(leases.root + "/" + stuck.name))
    _remove_tree(dir)


# Catches: a removal by name that reaches the wrong sidecar, or a read that loses the labels.
def test_a_sidecar_is_read_back_with_its_labels_and_forgotten_by_name() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var one = _entry("agent-a", "r1")
    var two = _entry("agent-a", "r2")
    ledger.record(one)
    ledger.record(two)
    assert_true(_is_read(ledger.read(one.name), Read.mine(one.copy())))
    var read = ledger.read(two.name)
    assert_true(Bool(read) and read.value().kind == ReadKind.MINE, "this agent's")
    var labels = read.value().entry.value().labels.copy()
    assert_equal(labels.get(String(LABEL_RUN)).value(), "r2")
    assert_equal(labels.get(String(LABEL_AGENT)).value(), "agent-a")

    ledger.forget(one.name)
    ledger.forget(one.name)
    assert_false(Bool(ledger.read(one.name)), "a forgotten sidecar is not there")
    assert_true(_is_read(ledger.read(two.name), Read.mine(two.copy())), "the other")
    assert_true(_files(ledger) == _only(two.name + ".json"), "no tmp file")
    _remove_tree(dir)


# Catches: a sidecar written over another, or a name that reaches outside the ledger.
def test_a_sidecar_is_never_written_over_and_a_bad_name_is_refused() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var first = _entry("agent-a", "r1")
    ledger.record(first)
    var second = first.copy()
    _ = second.labels.insert("k", "v")
    var why = _record_error(ledger, second)
    assert_true(Bool(why) and why.value().kind == IoErrorKind.ALREADY_EXISTS, "a second record")
    assert_true(_is_read(ledger.read(first.name), Read.mine(first.copy())), "the first is as it was")

    var bad: List[String] = ["", ".", "..", ".hidden", "a/b", "../x", String("a") * 256]
    for name in bad:
        var named = first.copy()
        named.name = name.copy()
        var recorded = _record_error(ledger, named)
        assert_true(Bool(recorded) and recorded.value().kind == IoErrorKind.INVALID_INPUT, name)
        var forgotten = _forget_error(ledger, name)
        assert_true(Bool(forgotten) and forgotten.value().kind == IoErrorKind.INVALID_INPUT, name)
        var read = ledger.read(name)
        assert_true(Bool(read) and read.value().kind == ReadKind.MALFORMED, name)
    var again = _record_error(ledger, first)
    assert_true(Bool(again))
    assert_equal(again.value().message, _file_of(ledger, first) + ": File exists")
    assert_true(_files(ledger) == _only(first.name + ".json"))
    assert_true(isdir(dir + "/oci-labels"))
    _remove_tree(dir)


# Catches: a forget that reports a sidecar removed when it could not be, or a sweep that reports such a lease removed.
def test_a_sidecar_that_cannot_be_removed_is_an_error_and_a_failed_lease() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var one = _entry("agent-a", "r1")
    ledger.record(one)
    var file = _file_of(ledger, one)
    remove(file)
    # A directory where the file was is a sidecar that is not one; `forget` cannot remove it.
    mkdir(file)
    assert_true(Bool(_forget_error(ledger, one.name)))

    # The same through a sweep of a sidecar that was read as good before it was replaced.
    var two = _entry("agent-a", "r2")
    ledger.record(two)
    var leases = Leases(dir + "/leases", ledger.dir)
    leases.mode = 2
    var report = _sweep_all(ledger, leases)
    assert_equal(len(report.removed), 0)
    assert_equal(len(report.failed), 1)
    assert_true(_has(report.failed[0].why, "remove the sidecar"), report.failed[0].why)
    _remove_tree(dir)


# Catches: a ledger that opens where it cannot, or one whose directory others can read.
def test_a_ledger_cannot_open_over_a_file_and_is_private() raises:
    var dir = _scratch()
    var first = Ledger.open(dir, "agent-a")
    var found = lstat(first.dir)
    assert_true(Bool(found))
    assert_equal(found.value().mode & 0o777, 0o700)
    # An existing directory is made private too.
    fchmodat(at_cwd(), first.dir, 0o755)
    _ = Ledger.open(dir, "agent-a")
    assert_equal(lstat(first.dir).value().mode & 0o777, 0o700)

    var other = _scratch()
    _put_text(other + "/oci-labels", "a file")
    var why = _open_error(other, "agent-a")
    assert_true(Bool(why))
    assert_equal(why.value().path, other + "/oci-labels")
    assert_true(_has(String(why.value()), "oci-labels"), String(why.value()))
    _remove_tree(dir)
    _remove_tree(other)


# Catches: a start that waits for a sync of the scratch file system (the directory closed to reading is what a sync needs).
def test_a_sidecar_is_recorded_rewritten_and_forgotten_with_no_sync_of_its_directory() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var one = _entry("agent-a", "r1")
    fchmodat(at_cwd(), ledger.dir, 0o300)
    var opened = True
    try:
        _ = openat(at_cwd(), ledger.dir, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    except:
        opened = False
    var recorded = _record_error(ledger, one)
    var running = one.running(5, Supervisor(7, 9))
    var rewritten = _rewrite_error(ledger, running)
    var read = ledger.read(one.name)
    var forgotten = _forget_error(ledger, one.name)
    fchmodat(at_cwd(), ledger.dir, 0o700)
    # For root a directory closed to reading still opens, so it proves nothing there: the
    # record, rewrite, read and forget below run for every user all the same.
    if geteuid() != 0:
        assert_false(opened, "a sync could open it")
    assert_false(Bool(recorded), "recorded")
    assert_false(Bool(rewritten), "rewritten")
    assert_true(_is_read(read, Read.mine(running^)))
    assert_false(Bool(forgotten), "forgotten")
    assert_equal(len(_files(ledger)), 0)
    _remove_tree(dir)


# Catches: a lease whose sidecar a host's stop left torn kept for ever, or a torn sidecar that is judged.
def test_a_torn_sidecar_of_this_agent_is_removed_with_its_lease_not_left_alone() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var good = _entry("agent-a", "good")
    ledger.record(good)
    leases.make(good.name)
    var text = _bytes(_json_of(_entry("agent-a", "r3")))
    var cut = List[UInt8]()
    for i in range(len(text) // 2):
        cut.append(text[i])
    var cut_zeros = cut.copy()
    for _ in range(40):
        cut_zeros.append(0)
    var runs: List[String] = ["r1", "r2", "r3", "r4"]
    var bodies = List[List[UInt8]]()
    bodies.append(List[UInt8]())
    bodies.append(List[UInt8](length=300, fill=UInt8(0)))
    bodies.append(cut.copy())
    bodies.append(cut_zeros^)
    for i in range(4):
        var torn = _entry("agent-a", runs[i])
        _put(_file_of(ledger, torn), bodies[i])
        leases.make(torn.name)
        var bare = Entry.new("agent-a", runs[i], torn.name, TextMap())
        assert_true(bare.state.value() == Phase.STARTING)
        assert_true(_is_read(ledger.read(torn.name), Read.torn(bare^)), runs[i])

    leases.refuse = Reason.never_ran()
    var report = ledger.sweep(leases)
    assert_true(leases.judged == _only("good"), "a torn sidecar is not judged")
    var want = List[String]()
    for run in runs:
        want.append(_name("agent-a", run))
    want.append(good.name.copy())
    assert_true(leases.asked == want, "the removal is asked for each, the torn ones first")
    var torn_reason = Reason.inconsistent(String(TORN))
    assert_equal(len(report.removed), 5)
    for i in range(4):
        assert_equal(report.removed[i].run_id, runs[i])
        assert_true(report.removed[i].reason == torn_reason, runs[i])
    assert_equal(report.removed[4].run_id, "good")
    assert_true(report.removed[4].reason == Reason.never_ran())
    var labels = TextMap()
    _ = labels.insert(String(LABEL_AGENT), "agent-a")
    assert_true(report.removed[0].labels == labels)
    assert_true(len(report.failed) == 0 and len(report.left) == 0)
    assert_equal(len(_files(ledger)), 0)
    assert_equal(
        String(torn_reason),
        "its record does not hold: its sidecar is empty or cut short: the host stopped before it was written out",
    )
    _remove_tree(dir)


# Catches: a file that is not a torn sidecar of this agent taken for one and its lease removed.
def test_a_file_that_is_not_a_torn_sidecar_of_this_agent_is_left_alone() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var theirs = _entry("agent-b", "r1")
    leases.make(theirs.name)
    var prefix = "js-" + agent_tag("agent-a") + "-"
    var long = prefix + String("x") * 200
    var whole = _bytes(_json_of(_entry("agent-a", "r5")))
    for _ in range(8):
        whole.append(0)
    var names = List[String]()
    names.append(theirs.name.copy())
    names.append(prefix.copy())
    names.append(long^)
    names.append(_name("agent-a", "r4"))
    names.append(_name("agent-a", "r5"))
    var bodies = List[List[UInt8]]()
    bodies.append(List[UInt8]())
    bodies.append(List[UInt8]())
    bodies.append(List[UInt8]())
    bodies.append(_bytes("not json"))
    bodies.append(whole^)
    for i in range(5):
        _put(ledger.dir + "/" + names[i] + ".json", bodies[i])
        var read = ledger.read(names[i])
        assert_true(Bool(read) and read.value().kind == ReadKind.MALFORMED, names[i])
    var before = _files(ledger)
    var report = _sweep_all(ledger, leases)
    assert_equal(len(leases.asked), 0)
    assert_equal(len(report.removed), 0)
    assert_equal(len(report.left), 5)
    assert_true(_files(ledger) == before)
    assert_true(isdir(leases.root + "/" + theirs.name))
    _remove_tree(dir)


# Catches: temporary files reported on every start or left for ever, or another agent's removed.
def test_a_sweep_removes_this_agents_temporary_files_and_only_those() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var mine = _entry("agent-a", "r1")
    var theirs = _entry("agent-b", "r1")
    var at = ledger.dir + "/"
    _put_text(at + "." + mine.name + ".tmp", "{")
    _put_text(at + "." + theirs.name + ".tmp", "{")
    var link = at + "." + mine.name + "-link.tmp"
    symlink(dir, link)
    var odd = at + "." + String(mine.name[byte=0 : mine.name.byte_length() - 3]) + "-a b.tmp"
    _put_text(odd, "{")

    var report = _sweep_all(ledger, leases)
    assert_equal(len(_files_named(ledger, "." + mine.name + ".tmp")), 0, "not removed")
    assert_equal(len(_files_named(ledger, "." + theirs.name + ".tmp")), 1)
    assert_true(islink(link) and exists(odd))
    assert_equal(len(report.left), 3)
    assert_true(len(report.removed) == 0 and len(report.failed) == 0)
    _remove_tree(dir)


def _files_named(ledger: Ledger, name: String) raises -> List[String]:
    """The files of the ledger's directory called `name`."""
    var found = List[String]()
    for each in _files(ledger):
        if each == name:
            found.append(each.copy())
    return found^


# Catches: a field of version 2 lost on the way to the disk and back, or written in another form than Rust's.
def test_a_version_2_sidecar_is_read_back_with_every_field() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var started = _full("agent-a", "r1")
    ledger.record(started)
    assert_true(_is_read(ledger.read(started.name), Read.mine(started.copy())))
    var text = _read_text(_file_of(ledger, started))
    assert_true(_has(text, '"version":2'), text)
    assert_true(_has(text, '"state":"running"'), text)
    assert_equal(
        text,
        '{"version":2,"agent":"agent-a","run_id":"r1","name":"js-9c3f6a8a5ba885b0-r1","labels":{"jobscheduler.dev/agent":"agent-a","jobscheduler.dev/run-id":"r1"},"state":"running","allocation":"lease-1","booked":{"cpu_millis":1500,"memory_bytes":1073741824,"disk_bytes":4096,"gpus":[0,3],"slot":1},"started_wall_ms":1700000,"wall_ms":60000,"lease_dir":"/leases/one","cgroup":"/cgroup/one","scratch":"/runs/r1","exit_record":"/leases/one/exit.json","image_digest":"sha256:abc","supervisor":{"pid":42,"start":777}}',
    )

    var making = _entry("agent-a", "r2")
    assert_true(making.state.value() == Phase.STARTING)
    assert_equal(making.version, UInt32(2))
    ledger.record(making)
    text = _read_text(_file_of(ledger, making))
    assert_true(_has(text, '"state":"starting"'), text)
    var absent: List[String] = ["supervisor", "started_wall_ms", "booked", "lease_dir"]
    for word in absent:
        assert_false(_has(text, word), word + " in " + text)
    assert_equal(
        text,
        '{"version":2,"agent":"agent-a","run_id":"r2","name":"js-9c3f6a8a5ba885b0-r2","labels":{"jobscheduler.dev/agent":"agent-a","jobscheduler.dev/run-id":"r2"},"state":"starting"}',
    )
    _remove_tree(dir)


# Catches: a sidecar of version 1 refused as malformed, so its lease would stay for ever.
def test_a_version_1_sidecar_is_read_as_this_agents_without_the_new_fields() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var old = _entry("agent-a", "r1")
    # The keys in the order a map with no insertion order writes them, as the Rust test's `json!` does.
    var body = (
        '{"agent":"agent-a","labels":{"jobscheduler.dev/agent":"agent-a","jobscheduler.dev/run-id":"r1"},"name":"'
        + old.name
        + '","run_id":"r1","version":1}'
    )
    _put_text(_file_of(ledger, old), body)
    var read = ledger.read(old.name)
    assert_true(Bool(read) and read.value().kind == ReadKind.MINE, "this agent's")
    var entry = read.value().entry.value().copy()
    assert_equal(entry.version, UInt32(1))
    assert_false(Bool(entry.state))
    assert_true(not entry.supervisor and not entry.booked and not entry.lease_dir)
    assert_true(entry.labels == old.labels)
    _remove_tree(dir)


# Catches: a rewrite that is not whole, or a failed one that loses the old sidecar.
def test_a_sidecar_is_rewritten_whole_and_a_failed_rewrite_leaves_the_old_one() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var first = _entry("agent-a", "r1")
    ledger.record(first)
    var running = first.running(55, Supervisor(3, 4))
    ledger.rewrite(running)
    assert_true(_is_read(ledger.read(first.name), Read.mine(running.copy())))
    assert_true(_files(ledger) == _only(first.name + ".json"))

    # A directory where the temporary file goes cannot be written over.
    var tmp = ledger.dir + "/." + first.name + ".tmp"
    mkdir(tmp)
    var later = first.running(66, Supervisor(5, 6))
    assert_true(Bool(_rewrite_error(ledger, later)), "not written")
    assert_true(_is_read(ledger.read(first.name), Read.mine(running^)))
    rmdir(tmp)

    var named = first.copy()
    named.name = "a/b"
    var why = _rewrite_error(ledger, named)
    assert_true(Bool(why) and why.value().kind == IoErrorKind.INVALID_INPUT, "not a lease's name")
    assert_true(_files(ledger) == _only(first.name + ".json"))
    _remove_tree(dir)


# Catches: a lease removed that the judge kept, one kept that it refused, or a reason that is not the judge's.
def test_a_sweep_keeps_the_leases_the_judge_takes_over_and_removes_the_rest_with_the_reason() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var leases = Leases(dir + "/leases", ledger.dir)
    var keep = _entry("agent-a", "r1")
    var gone = _entry("agent-a", "r2")
    ledger.record(keep)
    leases.make(keep.name)
    ledger.record(gone)
    leases.make(gone.name)
    leases.keep_run = "r1"
    leases.refuse = Reason.inconsistent("not so")
    var report = ledger.sweep(leases)
    assert_true(leases.kept == _only(keep.name), "the value the judge made")
    assert_true(report.adopted == _only("r1"))
    assert_equal(len(report.removed), 1)
    assert_equal(report.removed[0].run_id, "r2")
    assert_true(report.removed[0].reason == Reason.inconsistent("not so"))
    assert_true(leases.asked == _only(gone.name))
    assert_true(isdir(leases.root + "/" + keep.name))
    assert_true(_files(ledger) == _only(keep.name + ".json"))
    _remove_tree(dir)


# Catches: a version that is not reported where the file gives one, a link followed, or a read past the bound.
def test_a_sidecar_says_its_version_whatever_else_it_holds() raises:
    var dir = _scratch()
    var ledger = Ledger.open(dir, "agent-a")
    var good = _entry("agent-a", "good")
    ledger.record(good)
    var text = _json_of(good)
    var at = ledger.dir + "/"
    _put_text(at + "later.json", text.replace('"version":2', '"version":3,"new":{"x":1}'))
    _put_text(at + "bare.json", '{"version":7}')
    _put_text(at + "garbage.json", "not json")
    _put_text(at + "text.json", '{"version":"3"}')
    symlink(_file_of(ledger, good), at + "link.json")
    _put_text(at + "big.json", '{"version":4,"pad":"' + String("x") * (70 * 1024) + '"}')
    assert_equal(version_of(at + "later.json").value(), UInt64(3))
    assert_equal(version_of(at + "bare.json").value(), UInt64(7))
    var none: List[String] = ["garbage.json", "text.json", "link.json", "big.json", "gone.json"]
    for name in none:
        assert_false(Bool(version_of(at + name)), name)
    _remove_tree(dir)


def main() raises:
    test_a_sweep_removes_this_agents_leases_and_sidecars()
    test_two_agents_on_one_store_never_sweep_each_others_leases()
    test_a_sidecar_that_is_malformed_is_left_alone_and_reported()
    test_a_crash_between_the_sidecar_and_the_lease_is_swept()
    test_a_lease_that_cannot_be_removed_keeps_its_sidecar_for_the_next_sweep()
    test_a_sidecar_is_read_back_with_its_labels_and_forgotten_by_name()
    test_a_sidecar_is_never_written_over_and_a_bad_name_is_refused()
    test_a_sidecar_that_cannot_be_removed_is_an_error_and_a_failed_lease()
    test_a_ledger_cannot_open_over_a_file_and_is_private()
    test_a_sidecar_is_recorded_rewritten_and_forgotten_with_no_sync_of_its_directory()
    test_a_torn_sidecar_of_this_agent_is_removed_with_its_lease_not_left_alone()
    test_a_file_that_is_not_a_torn_sidecar_of_this_agent_is_left_alone()
    test_a_sweep_removes_this_agents_temporary_files_and_only_those()
    test_a_version_2_sidecar_is_read_back_with_every_field()
    test_a_version_1_sidecar_is_read_as_this_agents_without_the_new_fields()
    test_a_sidecar_is_rewritten_whole_and_a_failed_rewrite_leaves_the_old_one()
    test_a_sweep_keeps_the_leases_the_judge_takes_over_and_removes_the_rest_with_the_reason()
    test_a_sidecar_says_its_version_whatever_else_it_holds()
    print("test_ledger: PASS")
