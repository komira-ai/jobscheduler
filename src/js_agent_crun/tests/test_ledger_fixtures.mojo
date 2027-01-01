# =============================================================================
# test_ledger_fixtures.mojo: the sidecar, byte for byte, against the fixture
# files the Rust crate `js-agent` holds under
# crates/js-agent/tests/fixtures/crun_ledger/ (BUCK `test_data` stages them in
# this test's directory as fixtures/crun_ledger).
#
# The Rust tests of crates/js-agent/src/crun/ledger_fixture_tests.rs make the
# same entries with the Rust ledger, check the same bytes and read the same
# files:
#   the_rust_writer_makes_the_bytes_of_each_fixture,
#   the_rust_reader_parses_the_mojo_fixture_and_writes_it_again_as_it_is,
#   the_rust_ledger_reads_every_fixture_as_its_entry and
#   the_fixture_directory_holds_the_listed_files;
# each is ported here: the Mojo writer makes the bytes of each file (the Mojo
# fixture, which only this test's language writes, and the ones the Rust
# writer made), the Mojo ledger reads every file as the entry the Rust test
# made of it (with the scratch root in place of `@ROOT@`), and what is read is
# written again as the same bytes.
#
# Differences from the Rust tests: the Mojo test also writes each entry
# through the ledger (`record`) and compares the file it leaves, and reads the
# files through `decode_entry` for the round trip; the directory listing is
# sorted here by a loop (the listing of the directory is not ordered). A test
# removes its directory when it ends; one that fails leaves it.
#
# Catches: a Mojo writer whose bytes a Rust agent reads as another entry or
# refuses (a member out of order, a member that is none written, `gpus` left
# out, a label whose escapes differ), a Mojo reader that refuses what a Rust
# agent wrote (the members in the order of the struct, a version 1 file, a
# torn file) or reads a member wrongly, a path that the placeholder is not
# replaced in, and a fixture added and left out of both languages' tests.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from js_types import TextMap

from js_agent_crun.labels import (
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
from js_agent_crun.ledger import Ledger
from js_agent_crun.ledger_read import decode_entry
from js_agent_crun.ledger_types import Booked, Entry, Phase, Read, Supervisor
from js_agent_crun.names import container_name

# Where the BUCK file puts the fixtures, from the test's current directory.
comptime DIR = "fixtures/crun_ledger/"
# The literal the fixtures write in place of the root of a scratch directory.
comptime ROOT = "@ROOT@"


def _remove_tree(path: String):
    """Removes `path` and everything under it; what cannot be removed is
    left."""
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


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _file(name: String) raises -> String:
    """The text of the fixture file `name`."""
    with open(String(DIR) + name, "r") as f:
        return f.read()


def _json_of(entry: Entry) -> String:
    """The text of the bytes the ledger writes for `entry`."""
    var bytes = entry.to_json()
    return String(unsafe_from_utf8=Span(bytes))


def _name(run: String) raises -> String:
    """The lease name of `agent-a`'s run `run`."""
    return container_name("agent-a", run)


def _labels_of(run: String, lease: String, booked: Booked, wall_ms: UInt64) -> TextMap:
    """The labels a run carries that booked `booked` under the lease `lease`:
    what the adoption checks against the members."""
    var gpus = String()
    for i in range(len(booked.gpus)):
        if i > 0:
            gpus += ","
        gpus += String(booked.gpus[i])
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), run.copy())
    _ = labels.insert(String(LABEL_LEASE), lease.copy())
    _ = labels.insert(String(LABEL_CPU_MILLIS), String(booked.cpu_millis))
    _ = labels.insert(String(LABEL_MEMORY_BYTES), String(booked.memory_bytes))
    _ = labels.insert(String(LABEL_GPUS), gpus^)
    _ = labels.insert(String(LABEL_SLOT), String(booked.slot))
    _ = labels.insert(String(LABEL_WALL_MS), String(wall_ms))
    _ = labels.insert(String(LABEL_KEYING), String(KEYING_JOB))
    if booked.disk_bytes:
        _ = labels.insert(String(LABEL_DISK_BYTES), String(booked.disk_bytes.value()))
    return labels^


def _starting() raises -> Entry:
    """`rust-starting.json`: the sidecar of run `r2` before its lease is made."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), "r2")
    return Entry.new("agent-a", "r2", _name("r2"), labels)


def _running(root: String) raises -> Entry:
    """`rust-running.json` with `root` where the fixture says `@ROOT@`."""
    var name = _name("r1")
    var gpus = List[UInt32]()
    gpus.append(0)
    gpus.append(1)
    var booked = Booked(1500, UInt64(1) << 30, Optional[UInt64](2048), gpus^, 2)
    var made = Entry.new("agent-a", "r1", name, _labels_of("r1", "lease-1", booked, 60000))
    made.allocation = Optional[String]("lease-1")
    made.booked = Optional[Booked](booked^)
    made.wall_ms = Optional[UInt64](60000)
    made.lease_dir = Optional[String](root + "/runs/.lease-" + name)
    made.cgroup = Optional[String](root + "/cgroup/js.slice/actions/" + name)
    made.scratch = Optional[String](root + "/runs/r1")
    made.exit_record = Optional[String](root + "/runs/.lease-" + name + "/exit.json")
    made.image_digest = Optional[String]("sha256:" + String("ab") * 32)
    return made.running(1_700_000_000_000, Supervisor(7, 99))


def _mojo_running(root: String) raises -> Entry:
    """`mojo-running.json` with `root` where the fixture says `@ROOT@`."""
    var name = _name("m1")
    var booked = Booked(2500, UInt64(1) << 40, Optional[UInt64](), List[UInt32](), 3)
    var labels = _labels_of("m1", "lease-m1", booked, 120000)
    _ = labels.insert("com.example/note", 'a "q" b\\s\té' + chr(1))
    var made = Entry.new("agent-a", "m1", name, labels)
    made.allocation = Optional[String]("lease-m1")
    made.booked = Optional[Booked](booked^)
    made.wall_ms = Optional[UInt64](120000)
    made.lease_dir = Optional[String](root + "/runs/.lease-" + name)
    made.cgroup = Optional[String](root + "/cgroup/js.slice/actions/" + name)
    made.scratch = Optional[String](root + "/runs/m1")
    made.exit_record = Optional[String](root + "/runs/.lease-" + name + "/exit.json")
    made.image_digest = Optional[String]("sha256:" + String("cd") * 32)
    return made.running(1_700_000_100_000, Supervisor(4_194_304, 1_234_567_890_123))


def _version_1() raises -> Entry:
    """`v1.json`: the sidecar of run `r1` as a version 1 agent wrote it, with
    none of the members of version 2."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), "r1")
    var made = Entry.new("agent-a", "r1", _name("r1"), labels)
    made.version = 1
    made.state = None
    return made^


def _torn_entry() raises -> Entry:
    """The sidecar of run `t1` in the state starting that `torn.json` is half
    of."""
    return Entry.new("agent-a", "t1", _name("t1"), TextMap())


# Catches: a Mojo writer whose bytes a Rust agent reads as another entry or refuses (escapes, no disk, empty gpus, big numbers).
def test_the_mojo_writer_makes_the_bytes_of_the_mojo_fixture() raises:
    assert_equal(_json_of(_mojo_running(ROOT)), _file("mojo-running.json"))
    var dir = realpath(mkdtemp())
    var ledger = Ledger.open(dir, "agent-a")
    var entry = _mojo_running(dir)
    ledger.record(entry)
    with open(ledger.dir + "/" + entry.name + ".json", "r") as f:
        assert_equal(f.read(), _file("mojo-running.json").replace(ROOT, dir), "the file the ledger leaves")
    _remove_tree(dir)


# Catches: a Mojo writer whose bytes differ from what the Rust writer makes of the same entry, and a torn file that is not half a sidecar.
def test_the_mojo_writer_makes_the_bytes_of_the_rust_fixtures() raises:
    assert_equal(_json_of(_starting()), _file("rust-starting.json"))
    assert_equal(_json_of(_running(ROOT)), _file("rust-running.json"))
    assert_equal(_json_of(_version_1()), _file("v1.json"))
    var whole = _json_of(_torn_entry())
    assert_equal(String(whole[byte = 0 : whole.byte_length() // 2]), _file("torn.json"), "the torn file is half a sidecar")


# Catches: a Mojo reader that refuses what a Rust agent wrote or reads a member wrongly, or a placeholder that is not replaced.
def test_the_mojo_ledger_reads_every_fixture_as_its_entry() raises:
    var dir = realpath(mkdtemp())
    var ledger = Ledger.open(dir, "agent-a")
    var names = List[String]()
    var entries = List[Entry]()
    names.append("rust-starting.json")
    entries.append(_starting())
    names.append("rust-running.json")
    entries.append(_running(dir))
    names.append("mojo-running.json")
    entries.append(_mojo_running(dir))
    names.append("v1.json")
    entries.append(_version_1())
    for i in range(len(names)):
        var path = ledger.dir + "/" + entries[i].name + ".json"
        with open(path, "w") as f:
            f.write(_file(names[i]).replace(ROOT, dir))
        var read = ledger.read(entries[i].name)
        assert_true(Bool(read) and read.value() == Read.mine(entries[i].copy()), names[i])
    var torn = _torn_entry()
    with open(ledger.dir + "/" + torn.name + ".json", "w") as f:
        f.write(_file("torn.json"))
    var read = ledger.read(torn.name)
    assert_true(Bool(read) and read.value() == Read.torn(torn.copy()), "torn.json")
    assert_true(torn.state.value() == Phase.STARTING)
    _remove_tree(dir)


# Catches: a decode and encode that do not give back the file (a member lost or reordered).
def test_what_is_read_from_a_fixture_is_written_again_as_the_same_bytes() raises:
    var names: List[String] = ["rust-starting.json", "rust-running.json", "mojo-running.json", "v1.json"]
    for name in names:
        var text = _file(name)
        var entry = decode_entry(_bytes(text))
        assert_equal(_json_of(entry), text, name)


def _sorted(var names: List[String]) -> List[String]:
    """`names` in byte order."""
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            if names[j] < names[i]:
                var held = names[i].copy()
                names[i] = names[j].copy()
                names[j] = held^
    return names^


# Catches: a fixture added to the directory and left out of the tests of both languages.
def test_the_fixture_directory_holds_the_listed_files() raises:
    var listed: List[String] = [
        "README.md",
        "mojo-running.json",
        "rust-running.json",
        "rust-starting.json",
        "torn.json",
        "v1.json",
    ]
    assert_true(_sorted(listdir(String(DIR))) == listed)


def main() raises:
    test_the_mojo_writer_makes_the_bytes_of_the_mojo_fixture()
    test_the_mojo_writer_makes_the_bytes_of_the_rust_fixtures()
    test_the_mojo_ledger_reads_every_fixture_as_its_entry()
    test_what_is_read_from_a_fixture_is_written_again_as_the_same_bytes()
    test_the_fixture_directory_holds_the_listed_files()
    print("test_ledger_fixtures: PASS")
