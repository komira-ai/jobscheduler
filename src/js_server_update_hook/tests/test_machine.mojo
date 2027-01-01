# =============================================================================
# test_machine.mojo: the hook over the machine's own ports: the program runner,
# the `/healthz` look, the store probe over SQLite, the store file, and
# `Machine.run_step` wired over a declaration, a state directory and a store of
# the test's own.
#
# The ported tests of crates/js-lease-server/tests/update_hook/machine.rs (the
# Postgres ones are in test_machine_postgres.mojo).
#
# Differences from the Rust tests:
# - the runner of a `Machine` is copied into the steps, so a test's runner keeps
#   no record of its calls; the test runner fails every call instead, and a step
#   that ran a program would end in failure (the Rust test reads the record);
# - `the_system_machine_looks_at_the_directory_it_is_given` is not ported: the
#   standard library opens no directory descriptor to look at;
# - the answers of `/healthz` are those of komira's HTTP client: an answer that
#   is not HTTP reads as a failed look with one fixed reason, so
#   `an_answer_that_is_not_http_is_an_error` is not ported (the receiver only
#   answers well-formed HTTP);
# - the program of the runner's tests are `/bin/echo`, `/bin/false` and
#   `/usr/bin/env`;
# - the store file's words for a file that cannot be read are those of the call
#   that failed: the tests pin the prefix that names the flag and the path.
# =============================================================================

from std.os import listdir, makedirs, mkdir, remove, rmdir, symlink
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from hostkeeper_hook import CommandRunner, Outcome, RunFailed, Step, Streams
from js_alert import Header, Receiver, ReceiverLeg, http_call
from js_state.postgres import PostgresConfig
from js_state.postgres.config import Supported
from js_state.sqlite import StoreLock

from js_server_update_hook.args import Flags, Invocation
from js_server_update_hook.done import Done
from js_server_update_hook.declaration import DECLARATION_PATH
from js_server_update_hook.machine import (
    HEALTHZ_LIMIT_NS,
    HttpHealth,
    Machine,
    StoreProbe,
    SystemRunner,
    judge,
    store_target,
)
from js_server_update_hook.ports import HealthError, Schema, StoreUnreachable
from js_server_update_hook.reason import Reason
from js_server_update_hook.testing import AsRoot, Rig, assert_success
from js_server_update_hook.verb import MachineHost, StringOutput, run, run_machine

comptime MARKER = "MARKER-SECRET-7f3a91"


def _remove_tree(path: String):
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        for name in listdir(path):
            _remove_tree(path + "/" + String(name))
        rmdir(path)
    except:
        pass


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _write_mode(path: String, text: String, mode: Int) raises:
    with open(path, "w") as f:
        f.write(text)
    fchmodat(at_cwd(), path, mode)


def _closed_port() raises -> UInt16:
    """A loopback port nothing listens on: one a receiver held and let go."""
    var receiver = Receiver.start(200)
    return receiver.port()


def _refused(path: String) -> String:
    """What `store_target` refuses `path` with."""
    try:
        _ = store_target(path)
    except e:
        return String(e)
    return String("accepted")


# ---------------------------------------------------------------- SystemRunner


def test_a_program_that_exits_zero_returns_its_output() raises:
    """A program that exits 0 gives back what it printed, and runs with an empty environment unless it is given one."""
    var runner = SystemRunner()
    var out = runner.run("/bin/echo", ["hello", "there"])
    assert_equal(out, "hello there\n")
    assert_equal(runner.run("/usr/bin/env", List[String]()), "")
    var env = List[String]()
    env.append("A=b")
    assert_equal(runner.run_in("/usr/bin/env", List[String](), env), "A=b\n")


def test_a_program_that_fails_or_is_missing_is_an_error_naming_it() raises:
    """A program that exits with a failure status is an error naming the program and the status; one that does not exist, one that is not executable and one with an `=` in its path are errors naming the program."""
    var runner = SystemRunner()
    var failed = String("")
    try:
        _ = runner.run("/bin/false", List[String]())
    except e:
        failed = String(e)
    assert_equal(failed, "/bin/false: exit status: 1")

    var dir = _scratch()
    var missing = dir + "/no-such-program"
    try:
        _ = runner.run(missing, List[String]())
    except e:
        failed = String(e)
    assert_true(failed.startswith(missing + ": "), failed)
    var plain = dir + "/plain"
    _write_mode(plain, "x", 0o600)
    try:
        _ = runner.run(plain, List[String]())
    except e:
        failed = String(e)
    assert_true(failed.startswith(plain + ": "), failed)
    var equal = dir + "/a=b"
    _write_mode(equal, "#!/bin/sh\n", 0o700)
    try:
        _ = runner.run(equal, List[String]())
    except e:
        failed = String(e)
    assert_true(failed.startswith(equal + ": "), failed)
    var streams = String("")
    try:
        _ = runner.run_streams("/bin/echo", List[String](), List[String](), 10, 1000)
    except e:
        streams = String(e)
    assert_equal(streams, "/bin/echo: this runner reads no standard error")
    _remove_tree(dir)


# ---------------------------------------------------------------- HttpHealth


struct _Look(ReceiverLeg):
    """One look at `/healthz` of an address."""

    var addr: String
    var status: Int
    var failed: String

    def __init__(out self, addr: String):
        self.addr = addr
        self.status = 0
        self.failed = String()

    def run(mut self) raises:
        var health = HttpHealth(self.addr, HEALTHZ_LIMIT_NS)
        try:
            self.status = health.get()
        except e:
            self.failed = String(e)


def test_healthz_status_is_read_from_the_answer() raises:
    """A 200 answer reads as 200 and a 503 as 503, and the request the server received is `GET /healthz`."""
    var ok = Receiver.start(200)
    var leg = _Look(ok.addr())
    ok.during(leg)
    assert_equal(leg.status, 200)
    var seen = ok.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].path, "/healthz")
    var down = Receiver.start(503)
    var other = _Look(down.addr())
    down.during(other)
    assert_equal(other.status, 503)


def test_a_closed_port_is_an_error_naming_the_url() raises:
    """A port nothing listens on is an error that starts with the request's URL."""
    var port = _closed_port()
    var health = HttpHealth("127.0.0.1:" + String(Int(port)), HEALTHZ_LIMIT_NS)
    var failed = String("")
    try:
        _ = health.get()
    except e:
        failed = String(e)
    assert_true(
        failed.startswith("GET http://127.0.0.1:" + String(Int(port)) + "/healthz: "),
        failed,
    )


# ---------------------------------------------------------------- judge


def test_a_schema_below_the_oldest_is_too_old() raises:
    """A version below the oldest is too old; the oldest, one between and one above the newest run."""
    var range = Supported(3, 5)
    var old = judge(2, range)
    assert_true(old.kind == Schema.TOO_OLD)
    assert_equal(old.found, 2)
    assert_equal(old.min, 3)
    for found in [3, 4, 9]:
        var runs = judge(UInt32(found), range)
        assert_true(runs.kind == Schema.RUNS)
        assert_equal(runs.found, UInt32(found))


# ---------------------------------------------------------------- StoreProbe, SQLite


def test_a_sqlite_probe_reports_the_holder_and_never_takes_the_lock() raises:
    """A SQLite store nobody holds is free and unchecked; a held one reports the holder's own text; probing never takes the lock, and the store is free again once the holder lets go."""
    var dir = _scratch()
    var file = dir + "/state.db"
    var probe = StoreProbe(Optional[String](file), None)
    assert_false(probe.writer().is_held)
    assert_true(probe.schema().kind == Schema.UNCHECKED)

    var held = StoreLock.take(file)
    var state = probe.writer()
    assert_true(state.is_held)
    assert_equal(probe.writer().holder, state.holder)
    var refused = False
    try:
        _ = StoreLock.take(file)
    except:
        refused = True
    assert_true(refused)
    _ = held^
    assert_false(probe.writer().is_held)
    _ = StoreLock.take(file)
    _remove_tree(dir)


def test_a_sqlite_lock_file_that_cannot_be_read_is_unreachable() raises:
    """A SQLite lock file that cannot be read as a token (a directory in its place) makes the store unreachable."""
    var dir = _scratch()
    mkdir(dir + "/state.db.lock")
    var probe = StoreProbe(Optional[String](dir + "/state.db"), None)
    var unreachable = False
    try:
        _ = probe.writer()
    except e:
        unreachable = String(e) == "the store could not be reached"
    assert_true(unreachable)
    _remove_tree(dir)


# ---------------------------------------------------------------- StoreProbe, Postgres


def test_an_unreachable_postgres_is_store_unreachable() raises:
    """A server that cannot be reached makes both the writer probe and the schema read `StoreUnreachable`, whose text carries nothing of the URL."""
    var url = "postgres://u:" + MARKER + "@127.0.0.1:" + String(Int(_closed_port())) + "/db"
    var config = PostgresConfig.parse(url).with_application_name("js-lease-server")
    var probe = StoreProbe(None, Optional[PostgresConfig](config^))
    var writer = String("")
    try:
        _ = probe.writer()
    except e:
        writer = String(e)
    assert_equal(writer, "the store could not be reached")
    var schema = String("")
    try:
        _ = probe.schema()
    except e:
        schema = String(e)
    assert_equal(schema, "the store could not be reached")


# ---------------------------------------------------------------- store_target


def test_an_owner_only_sqlite_file_names_the_store() raises:
    """A 0600 file holding `sqlite:<absolute path>` names that SQLite store."""
    var dir = _scratch()
    var file = dir + "/store"
    _write_mode(file, "sqlite:/abs/path/state.db\n", 0o600)
    var probe = store_target(file)
    assert_equal(probe.sqlite.value(), "/abs/path/state.db")
    assert_false(Bool(probe.postgres))
    _remove_tree(dir)


def test_an_owner_only_postgres_file_names_the_store() raises:
    """A 0600 file holding a Postgres URL names a Postgres store."""
    var dir = _scratch()
    var file = dir + "/store"
    _write_mode(file, "postgres://js:pw@127.0.0.1:5432/js\n", 0o600)
    var probe = store_target(file)
    assert_true(Bool(probe.postgres))
    assert_false(Bool(probe.sqlite))
    _remove_tree(dir)


def test_a_store_file_that_is_not_private_or_not_one_line_is_refused() raises:
    """A file others can read is refused by the exact text naming the path; a directory, a missing file and a file that is not one store line are refused; a Postgres URL that does not parse is refused without its secret."""
    var dir = _scratch()
    var open_file = dir + "/open"
    _write_mode(open_file, "sqlite:/abs/x\n", 0o644)
    assert_equal(
        _refused(open_file),
        "--store: " + open_file + ": must be a regular file that only its owner can read or write",
    )
    var sub = dir + "/sub"
    mkdir(sub)
    fchmodat(at_cwd(), sub, 0o600)
    assert_true(_refused(sub).startswith("--store: " + sub + ": "))
    var missing = dir + "/missing"
    assert_true(_refused(missing).startswith("--store: " + missing + ": "))
    var junk = dir + "/junk"
    _write_mode(junk, "mysql://nope\n", 0o600)
    assert_equal(
        _refused(junk),
        "--store: "
        + junk
        + " must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>",
    )
    var secret = dir + "/secret"
    _write_mode(secret, "postgres://js:" + MARKER + "@host:notaport/js\n", 0o600)
    var refused = _refused(secret)
    assert_false(MARKER in refused, refused)
    assert_true(refused.startswith("--store: " + secret + ": "), refused)
    _remove_tree(dir)


# ---------------------------------------------------------------- Machine


struct NeverRun(CommandRunner, Copyable, Movable):
    """A runner that fails every call: a step that ran a program would end in
    failure."""

    def __init__(out self):
        pass

    def run(mut self, program: String, args: List[String]) raises RunFailed -> String:
        raise RunFailed("the test's runner was run: " + program)

    def run_in(
        mut self, program: String, args: List[String], env: List[String]
    ) raises RunFailed -> String:
        raise RunFailed("the test's runner was run: " + program)

    def run_streams(
        mut self,
        program: String,
        args: List[String],
        env: List[String],
        keep: Int,
        limit_ms: Int,
    ) raises RunFailed -> Streams:
        raise RunFailed("the test's runner was run: " + program)


struct Hosted(Movable):
    """A rig whose declaration is written to a file, with the release link in place."""

    var rig: Rig
    var declaration: String

    def __init__(out self) raises:
        self.rig = Rig()
        symlink(self.rig.previous(), self.rig.path("link/current"))
        var t = self.rig.env.declaration.timeouts
        var paths = String()
        for i in range(len(self.rig.env.declaration.write_paths)):
            if i > 0:
                paths += ", "
            paths += '"' + self.rig.env.declaration.write_paths[i] + '"'
        var text = (
            'state_dir = "' + self.rig.env.declaration.state_dir + '"\n'
            '[hook]\nunits = ["' + self.rig.env.declaration.unit + '"]\n'
            "write_paths = [" + paths + "]\n"
            "[hook.timeout_secs]\n"
            "prepare = " + String(t.prepare) + "\n"
            "cutover = " + String(t.cutover) + "\n"
            "verify = " + String(t.verify) + "\n"
            "rollback = " + String(t.rollback) + "\n"
            "cleanup = " + String(t.cleanup) + "\n"
        )
        self.declaration = self.rig.path("declaration.toml")
        with open(self.declaration, "w") as f:
            f.write(text)

    def machine(self) -> Machine[NeverRun, AsRoot]:
        return Machine(self.declaration, AsRoot(), NeverRun())

    def store_file(self, text: String) raises -> String:
        var file = self.rig.path("store")
        _write_mode(file, text, 0o600)
        return file

    def invocation(
        self, step: Step, store: Optional[String], healthz: Optional[String]
    ) -> Invocation:
        var flags = Flags()
        flags.store = store.copy()
        flags.healthz = healthz.copy()
        flags.release_link = self.rig.params.release_link.copy()
        return Invocation(flags^, step, None, self.rig.path("params.toml"))

    def run(
        self, step: Step, store: Optional[String], healthz: Optional[String]
    ) -> Done:
        return self.machine().run_step(self.invocation(step, store, healthz), self.rig.params)


def test_a_missing_declaration_is_state_invalid() raises:
    """A declaration that is missing fails the step with exit 1 `state_invalid`."""
    var hosted = Hosted()
    remove(hosted.declaration)
    var store = hosted.store_file("sqlite:/abs/x\n")
    var done = hosted.run(Step.CLEANUP, Optional[String](store), Optional[String]("127.0.0.1:9"))
    assert_true(done.outcome == Outcome.FAILURE)
    assert_true(done.report.reason.value() == Reason.STATE_INVALID)


def test_the_flags_the_hook_needs_are_required() raises:
    """A missing `--store` or `--healthz-url`, or a store file that cannot be read, fails with `bad_params` and the text naming the flag."""
    var hosted = Hosted()
    var store = hosted.store_file("sqlite:/abs/x\n")
    var addr = Optional[String]("127.0.0.1:9")
    var done = hosted.run(Step.CLEANUP, None, addr)
    assert_true(done.outcome == Outcome.FAILURE)
    assert_true(done.report.reason.value() == Reason.BAD_PARAMS)
    assert_equal(done.report.detail.value(), "--store is required")
    done = hosted.run(Step.CLEANUP, Optional[String](store), None)
    assert_true(done.report.reason.value() == Reason.BAD_PARAMS)
    assert_equal(done.report.detail.value(), "--healthz-url is required")
    var gone = hosted.rig.path("no-such-store")
    done = hosted.run(Step.CLEANUP, Optional[String](gone), addr)
    assert_true(done.report.reason.value() == Reason.BAD_PARAMS)
    assert_true(done.report.detail.value().startswith("--store: " + gone + ": "))


def test_cleanup_without_a_record_succeeds_over_the_machine() raises:
    """`cleanup` with no record succeeds over the wired ports, touching the state directory only (a step that ran a program would fail)."""
    var hosted = Hosted()
    var store = hosted.store_file("sqlite:/abs/x\n")
    var done = hosted.run(Step.CLEANUP, Optional[String](store), Optional[String]("127.0.0.1:9"))
    assert_success(done)


def test_prepare_over_a_sqlite_store_and_a_real_link_writes_the_record() raises:
    """`prepare` over a SQLite store and a real release link succeeds and writes the record with no holder (nobody holds the lock) and no schema."""
    var hosted = Hosted()
    var db = hosted.rig.path("store.db")
    var store = hosted.store_file("sqlite:" + db + "\n")
    var done = hosted.run(Step.PREPARE, Optional[String](store), Optional[String]("127.0.0.1:9"))
    assert_success(done)
    var record = hosted.rig.record().value().copy()
    assert_false(Bool(record.holder))
    assert_false(Bool(record.store_schema))
    assert_equal(record.previous_target.value(), hosted.rig.previous())


# ---------------------------------------------------------------- no_step_prints_the_connection


def _args_of(
    hosted: Hosted, store: String, healthz: String, step: String, params: String
) -> List[String]:
    var args = List[String]()
    args.append("js-lease-server")
    args.append("update-hook")
    args.append("--release-link=" + hosted.rig.path("link/current"))
    args.append("--store=" + store)
    args.append("--healthz-url=" + healthz)
    args.append(step)
    if step == "prepare":
        args.append(hosted.rig.staged())
    args.append("--params")
    args.append(params)
    return args^


def _params_file(hosted: Hosted) raises -> String:
    var path = hosted.rig.path("params.toml")
    var p = hosted.rig.params.copy()
    with open(path, "w") as f:
        f.write(
            '"updater.staged_release" = "' + p.staged_release + '"\n'
            '"updater.previous_release" = "' + p.previous_release.value() + '"\n'
            '"updater.target_version" = "2.0.0"\n'
            '"updater.previous_version" = "1.0.0"\n'
            "defer_retry_secs = 60\n"
        )
    return path


def _steps() -> List[String]:
    var steps = List[String]()
    steps.append("prepare")
    steps.append("cutover")
    steps.append("verify")
    steps.append("rollback")
    steps.append("cleanup")
    return steps^


def test_no_step_prints_the_connection() raises:
    """With a store file holding a Postgres URL with a secret and a closed port, none of the five steps prints the secret on either stream or in the report; `prepare` defers with exit 75 and `store_unreachable`."""
    var hosted = Hosted()
    var store = hosted.store_file(
        "postgres://js:" + MARKER + "@127.0.0.1:" + String(Int(_closed_port())) + "/js\n"
    )
    var params = _params_file(hosted)
    for step in _steps():
        var args = _args_of(hosted, store, "http://127.0.0.1:9", step, params)
        var out = StringOutput()
        var err = StringOutput()
        var host = MachineHost(hosted.machine())
        var code = run(args, out, err, host)
        assert_false(MARKER in out.text, step + ": " + out.text)
        assert_false(MARKER in err.text, step + ": " + err.text)
        if step == "prepare":
            assert_equal(code, 75)
            assert_true('"reason":"store_unreachable"' in out.text, out.text)


def test_an_unparsable_store_url_is_refused_without_its_secret() raises:
    """A store file whose URL does not parse and holds a secret fails every step with `bad_params` (exit 1) and prints the secret nowhere."""
    var hosted = Hosted()
    var store = hosted.store_file("postgres://js:" + MARKER + "@host:notaport/js\n")
    var params = _params_file(hosted)
    for step in _steps():
        var args = _args_of(hosted, store, "http://127.0.0.1:9", step, params)
        var out = StringOutput()
        var err = StringOutput()
        var host = MachineHost(hosted.machine())
        var code = run(args, out, err, host)
        assert_equal(code, 1, step + ": " + out.text)
        assert_true('"reason":"bad_params"' in out.text, out.text)
        assert_false(MARKER in out.text, step + ": " + out.text)
        assert_false(MARKER in err.text, step + ": " + err.text)


def test_run_answers_the_verb_over_the_machine_before_the_servers_flags() raises:
    """`run_machine` given `update-hook` runs the step over this machine (here a declaration that is not there, so `state_invalid` naming the declaration, exit 1), not the server: the same through `run` over the same machine, with no usage text and nothing on standard error."""
    var dir = _scratch()
    var params = dir + "/params.toml"
    with open(params, "w") as f:
        f.write(
            '"updater.staged_release" = "/opt/js-lease-server/releases/2.0.0"\n'
            '"updater.target_version" = "2.0.0"\n'
            "defer_retry_secs = 60\n"
        )
    var args = List[String]()
    args.append("js-lease-server")
    args.append("update-hook")
    args.append("cleanup")
    args.append("--params")
    args.append(params)
    var out = StringOutput()
    var err = StringOutput()
    var host = MachineHost(Machine(dir + "/no-declaration.toml", AsRoot(), NeverRun()))
    assert_equal(run(args, out, err, host), 1)
    assert_equal(err.text, "")
    assert_true('"reason":"state_invalid"' in out.text, out.text)
    assert_true('"class":"release"' in out.text, out.text)
    assert_true('"reversible":true' in out.text, out.text)
    assert_true("declaration" in out.text, out.text)
    assert_equal(run_machine(args, dir + "/no-declaration.toml"), 1)
    assert_equal(String(DECLARATION_PATH), "/etc/updater.d/js-lease-server.toml")
    _remove_tree(dir)


def main() raises:
    test_a_program_that_exits_zero_returns_its_output()
    test_a_program_that_fails_or_is_missing_is_an_error_naming_it()
    test_healthz_status_is_read_from_the_answer()
    test_a_closed_port_is_an_error_naming_the_url()
    test_a_schema_below_the_oldest_is_too_old()
    test_a_sqlite_probe_reports_the_holder_and_never_takes_the_lock()
    test_a_sqlite_lock_file_that_cannot_be_read_is_unreachable()
    test_an_unreachable_postgres_is_store_unreachable()
    test_an_owner_only_sqlite_file_names_the_store()
    test_an_owner_only_postgres_file_names_the_store()
    test_a_store_file_that_is_not_private_or_not_one_line_is_refused()
    test_a_missing_declaration_is_state_invalid()
    test_the_flags_the_hook_needs_are_required()
    test_cleanup_without_a_record_succeeds_over_the_machine()
    test_prepare_over_a_sqlite_store_and_a_real_link_writes_the_record()
    test_no_step_prints_the_connection()
    test_an_unparsable_store_url_is_refused_without_its_secret()
    test_run_answers_the_verb_over_the_machine_before_the_servers_flags()
    print("test_machine: PASS")
