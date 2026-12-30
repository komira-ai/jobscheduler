# =============================================================================
# test_first_launch_state.mojo: the state file of the first-launch runner and
# the sync of its directory.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/durable.rs (five
# tests, by name) and two tests of the file's format. The API assumed of
# `js_provider_lambdalabs.first_launch_state`:
#   - `trait DirSync`: `def sync_dir(self, dir: String) raises` (the Rust
#     `DirSync` closure); `RealSync` is the one the runner uses, over the free
#     function `sync_dir(dir: String) raises`.
#   - `State(acquire: AcquireId, launched_unix: UInt64, key_name, instance_type,
#     region, price_cents_per_hour: UInt64, instances: List[HostRef])` with
#     `create[S: DirSync](self, path, sync: S) raises StateError`,
#     `replace[S: DirSync](self, path, sync: S) raises StateError` and
#     `State.read(path) raises StateError -> State`.
#   - `StateError` (Writable): `Io(path, why)` written `<path>: <why>`, and
#     `Format(path)` written `<path>: is not a state file of this runner`.
#   - `parent_of(path: String) -> String`: the directory that holds `path`, `.`
#     for a bare file name.
# The Rust test `a_bare_file_name_syncs_the_current_directory` writes a file in
# the current directory of the test; here the rule is tested on `parent_of`,
# and the run's two syncs on a path under the scratch directory.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostRef, HostStatus
from js_provider_lambdalabs import Call, InstanceId
from js_provider_lambdalabs.first_launch_rig import (
    FIRST,
    Rig,
    SleepAction,
    exists,
    make_dir,
    mode_of,
    read_file,
    write_file,
)
from js_provider_lambdalabs.first_launch_state import DirSync, RealSync, State, StateError, parent_of, sync_dir
from runtime_paths import test_tmpdir

comptime _GOOD = (
    "first-launch-state=1\n"
    "acquire=first-launch-abc\n"
    "launched_unix=5\n"
    "key_name=k\n"
    "instance_type=gpu_1x_a10\n"
    "region=r\n"
    "price_cents_per_hour=75\n"
    "instances=fake0001\n"
)


struct _Recorder(DirSync, Copyable, Movable):
    """A directory sync that records what it was asked to sync and fails at
    the one it is told to (1-based; 0 for none)."""

    var log: ArcPointer[List[String]]
    var fails_at: Int

    def __init__(out self, fails_at: Int = 0):
        self.log = ArcPointer[List[String]](List[String]())
        self.fails_at = fails_at

    def sync_dir(self, dir: String) raises:
        self.log[].append(dir)
        if self.fails_at == len(self.log[]):
            raise Error("sync refused")


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/state-" + name
    make_dir(dir)
    return dir^


def _state(instances: List[HostRef]) raises -> State:
    return State(
        acquire=AcquireId.new("first-launch-abc"),
        launched_unix=5,
        key_name="k",
        instance_type="gpu_1x_a10",
        region="r",
        price_cents_per_hour=75,
        instances=instances.copy(),
    )


def _format_error(path: String) raises -> StateError:
    """The error `State.read` raises for the file at `path`."""
    try:
        _ = State.read(path)
    except e:
        return e^
    raise Error("the file was read: " + read_file(path))


def test_the_directory_is_synced_after_the_create_and_after_the_rename() raises:
    """A launch syncs the state file's directory twice, once after the file is
    created and once after it is rewritten with the instance, both before the
    first pause of the wait."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.on_sleep(1, SleepAction.Observe())
    r.on_sleep(1, SleepAction.Activate())
    var run = r.exec(args)
    assert_equal(run.status, 0, run.out)
    var seen = r.seen_synced()
    assert_equal(len(seen), 1)
    assert_equal(seen[0], 2)
    var synced = r.synced()
    assert_equal(len(synced), 2)
    assert_equal(synced[0], r.dir)
    assert_equal(synced[1], r.dir)


def test_a_bare_file_name_syncs_the_current_directory() raises:
    """The directory of a bare file name is `.`, that of a path is its parent,
    and `State.create` and `State.replace` sync that directory after the
    write."""
    assert_equal(parent_of("first-launch-durable-test-state"), ".")
    assert_equal(parent_of("dir/state"), "dir")
    assert_equal(parent_of("/state"), "/")
    assert_equal(parent_of("/a/b/state"), "/a/b")
    var dir = _scratch("sync")
    var path = dir + "/state"
    var sync = _Recorder()
    var state = _state(List[HostRef]())
    state.create(path, sync)
    state.replace(path, sync)
    var log = sync.log[].copy()
    assert_equal(len(log), 2)
    assert_equal(log[0], dir)
    assert_equal(log[1], dir)


def test_a_failed_sync_after_the_rename_tears_the_instance_down_at_once() raises:
    """When the second sync fails, the run forces the teardown at once: the
    instance is terminating, the output says why, and no wait happened."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.fail_sync_at(2)
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the state file could not be updated" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())
    assert_equal(len(r.sleeps_ms()), 0)


def test_a_failed_sync_after_the_create_launches_nothing() raises:
    """When the first sync fails, nothing is launched and the run says so."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.fail_sync_at(1)
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("; nothing was launched" in run.out, run.out)
    assert_equal(r.fake.count(Call.Launch), 0)


def test_a_stale_staging_file_is_replaced_by_an_owner_only_one() raises:
    """A staging file left by an earlier run is removed, the new one is made
    owner-only and renamed over the state file, which keeps that mode."""
    var r = Rig()
    var stale = r.dir + "/state.new"
    write_file(stale, "stale", 0o666)
    var args = r.go_args(List[String]())
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    assert_false(exists(stale), "the staging file was renamed away")
    assert_equal(mode_of(r.state), 0o600)
    assert_true(("instances=" + String(FIRST) + "\n") in r.state_text(), r.state_text())


def test_the_state_file_reads_back_what_was_written() raises:
    """A state file made by `create` is owner-only, has the lines of the
    format in order, and `read` gives the same state back, for none, one and
    two instances; `create` does not replace a file that exists."""
    var dir = _scratch("readback")
    var path = dir + "/state"
    var instances = List[HostRef]()
    var first = _state(instances)
    var sync = _Recorder()
    first.create(path, sync)
    assert_equal(mode_of(path), 0o600)
    assert_true(
        read_file(path).endswith("price_cents_per_hour=75\ninstances=\n"),
        read_file(path),
    )
    var none = State.read(path)
    assert_equal(len(none.instances), 0)
    instances.append(InstanceId.new("fake0001").host_ref())
    instances.append(InstanceId.new("fake0002").host_ref())
    var second = _state(instances)
    second.replace(path, sync)
    assert_equal(
        read_file(path),
        "first-launch-state=1\nacquire=first-launch-abc\nlaunched_unix=5\nkey_name=k\n"
        "instance_type=gpu_1x_a10\nregion=r\nprice_cents_per_hour=75\ninstances=fake0001,fake0002\n",
    )
    var read = State.read(path)
    assert_equal(read.acquire.as_str(), "first-launch-abc")
    assert_equal(read.launched_unix, UInt64(5))
    assert_equal(read.key_name, "k")
    assert_equal(read.instance_type, "gpu_1x_a10")
    assert_equal(read.region, "r")
    assert_equal(read.price_cents_per_hour, UInt64(75))
    assert_equal(len(read.instances), 2)
    assert_equal(read.instances[0].as_str(), "fake0001")
    assert_equal(read.instances[1].as_str(), "fake0002")
    var refused = False
    try:
        second.create(path, sync)
    except e:
        refused = True
        assert_true(String(e).startswith(path + ": "), String(e))
    assert_true(refused)


def test_a_state_file_with_a_wrong_line_is_a_format_error() raises:
    """A file cut after any line, a wrong version, a key with spaces, a
    number that is not one and an instance id that is invalid are each a
    format error naming the path; a missing file is an I/O error naming the
    path."""
    var dir = _scratch("format")
    var path = dir + "/state"
    var lines = String(_GOOD).split("\n")
    for keep in range(len(lines) - 1):
        var cut = String("")
        for i in range(keep):
            if i > 0:
                cut += "\n"
            cut += lines[i]
        write_file(path, cut, 0o600)
        assert_equal(String(_format_error(path)), path + ": is not a state file of this runner")
    var edits: List[List[String]] = [
        ["first-launch-state=1", "first-launch-state=2"],
        ["acquire=first-launch-abc", "acquire=a b"],
        ["acquire=first-launch-abc", "acquire first-launch-abc"],
        ["launched_unix=5", "launched_unix=soon"],
        ["price_cents_per_hour=75", "price_cents_per_hour=-1"],
        ["instances=fake0001", "instances=fake 1"],
        ["key_name=k", "region=r"],
    ]
    for edit in edits:
        write_file(path, String(_GOOD).replace(edit[0], edit[1]), 0o600)
        assert_equal(
            String(_format_error(path)), path + ": is not a state file of this runner", edit[1]
        )
    write_file(path, _GOOD, 0o600)
    assert_equal(len(State.read(path).instances), 1)
    var missing = _format_error(dir + "/absent")
    assert_true(String(missing).startswith(dir + "/absent: "), String(missing))
    assert_false("is not a state file" in String(missing), String(missing))


def test_a_missing_state_file_says_why_in_the_words_of_the_failed_call() raises:
    """A state file that does not exist is an I/O error written
    `<path>: entity not found`, as the writers word a failed call."""
    var path = _scratch("missing") + "/absent"
    assert_equal(String(_format_error(path)), path + ": entity not found")


def test_a_state_file_with_windows_line_ends_reads_as_one_with_unix_ones() raises:
    """The `\\r` before each `\\n` is not part of a value: the file reads back
    the same state."""
    var path = _scratch("crlf") + "/state"
    write_file(path, String(_GOOD).replace("\n", "\r\n"), 0o600)
    var read = State.read(path)
    assert_equal(read.key_name, "k")
    assert_equal(read.region, "r")
    assert_equal(len(read.instances), 1)


def test_the_directory_sync_of_a_real_directory_succeeds_and_of_a_missing_one_fails() raises:
    """`sync_dir` makes the entries of an existing directory durable and
    raises for a directory that does not exist; `RealSync` is that function."""
    var dir = _scratch("realsync")
    sync_dir(dir)
    RealSync().sync_dir(dir)
    var failed = False
    try:
        sync_dir(dir + "/absent")
    except:
        failed = True
    assert_true(failed)


def main() raises:
    test_the_directory_is_synced_after_the_create_and_after_the_rename()
    test_a_bare_file_name_syncs_the_current_directory()
    test_a_failed_sync_after_the_rename_tears_the_instance_down_at_once()
    test_a_failed_sync_after_the_create_launches_nothing()
    test_a_stale_staging_file_is_replaced_by_an_owner_only_one()
    test_the_state_file_reads_back_what_was_written()
    test_a_state_file_with_a_wrong_line_is_a_format_error()
    test_a_missing_state_file_says_why_in_the_words_of_the_failed_call()
    test_a_state_file_with_windows_line_ends_reads_as_one_with_unix_ones()
    test_the_directory_sync_of_a_real_directory_succeeds_and_of_a_missing_one_fails()
    print("test_first_launch_state: PASS")
