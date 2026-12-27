# =============================================================================
# test_plan.mojo: the planner and the executor on the fake host.
#
# Ports these tests of crates/js-host-step/tests/plan.rs, in their order:
#   a_dry_run_lists_names_sizes_and_modes_and_never_contents,
#   apply_does_each_step_with_exact_modes_and_owners,
#   a_second_plan_after_an_apply_is_empty,
#   a_different_mode_owner_content_or_kind_is_planned,
#   a_service_is_enabled_started_or_restarted_as_needed,
#   applying_without_root_is_refused_and_does_nothing,
#   a_failing_step_stops_the_plan_and_names_itself,
#   a_user_is_made_before_what_it_owns_and_with_no_login,
#   as_user_wraps_and_lookups_read_getent_exit_codes and
#   a_plan_formatted_with_debug_shows_no_file_contents.
# The tests of the same file that are about the fake host are ported in
# test_fake.mojo.
#
# Differences from the Rust tests: a Rust `&dyn Host` is a generic `H: Host`
# the call takes as `mut host`, because a command run is recorded; a Rust
# `io::Write` is the package's `Sink`; the failure of an executor is an
# `ExecError` the helper `_run` returns instead of a `Result`; the Rust
# `{:#?}` (pretty) form of the Debug test has no Mojo twin, and the failed
# equality assertion that prints through Debug is the message of
# `assert_equal` on two steps. The tests at the end are new: a plan that
# cannot be written out (the Rust `ExecError::Write`), the text of every
# step, and the lookups of a step whose host fails.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_host_step import (
    Account,
    Cmd,
    DRY_RUN_NOTE,
    ExecError,
    FakeHost,
    GETENT,
    Host,
    HostError,
    Ids,
    Kind,
    Mode,
    NOTHING_TO_DO,
    Plan,
    Planner,
    Sink,
    Step,
    StringSink,
    SYSTEMCTL,
    USERADD,
    UnitVerb,
    execute,
    ids,
)


def _b(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _svc() -> Account:
    return Account("svc", "svc")


def _l1(a: String) -> List[String]:
    return List[String](a)


def _l2(a: String, b: String) -> List[String]:
    return List[String](a, b)


struct _Ran(Copyable, Movable):
    """What `execute` did: the error it raised, if any, and what it printed."""

    var error: Optional[ExecError]
    var shown: String

    def __init__(out self, var error: Optional[ExecError], var shown: String):
        self.error = error^
        self.shown = shown^


def _run[H: Host](plan: Plan, mode: Mode, mut host: H) -> _Ran:
    """`execute` of `plan`, with what it printed and what it raised."""
    var out = StringSink()
    try:
        execute(plan, mode, host, out)
    except e:
        return _Ran(Optional[ExecError](e^), out.text.copy())
    return _Ran(Optional[ExecError](), out.text.copy())


def _done[H: Host](plan: Plan, mode: Mode, mut host: H) raises -> String:
    """What `execute` printed; raises when it failed."""
    var ran = _run(plan, mode, host)
    if ran.error:
        raise Error("the plan failed: " + ran.error.value().text())
    return ran.shown.copy()


def _lines(*lines: String) -> String:
    """The lines, each ended by a newline."""
    var out = String()
    for line in lines:
        out += line + "\n"
    return out^


def _words_of(call: List[String]) -> String:
    return " ".join(call)


def test_a_dry_run_lists_names_sizes_and_modes_and_never_contents() raises:
    """A plan line names path, mode, owner and size only: a secret written by a
    step is not in a dry run, and a dry run changes nothing and runs only
    lookups."""
    var host = FakeHost(0)
    host.add_user("svc", 900)
    var p = Planner()
    assert_true(p.dir(host, "/srv/x", 0o700, _svc()))
    assert_true(p.file(host, "/srv/x/key", 0o600, Account.root(), _b("TOPSECRET")))
    p.unit(UnitVerb.DAEMON_RELOAD, List[String]())
    p.unit(UnitVerb.ENABLE, _l2("a.service", "b.timer"))
    p.run(Cmd("/bin/tool").arg("go"))
    host.reply(List[String](GETENT, "passwd", "other"), 2, "")
    assert_true(p.user(host, "other", "/var/lib/other"))
    assert_false(p.absent(host, "/nope"))
    var plan = p.finish()
    var shown = _done(plan, Mode.DRY_RUN, host)
    assert_equal(
        shown,
        _lines(
            "DRY-RUN: mkdir /srv/x mode 0700 owner svc:svc",
            "DRY-RUN: write /srv/x/key mode 0600 owner root:root (9 bytes)",
            "DRY-RUN: systemctl daemon-reload",
            "DRY-RUN: systemctl enable -- a.service b.timer",
            "DRY-RUN: run /bin/tool go",
            "DRY-RUN: useradd other (system user and group, home /var/lib/other, no login)",
            DRY_RUN_NOTE,
        ),
    )
    assert_false("TOPSECRET" in shown)
    assert_false(Bool(host.node("/srv/x")))
    var calls = host.calls()
    assert_true(len(calls) > 0)
    for call in calls:
        assert_equal(call[0], GETENT)
    print("  test_a_dry_run_lists_names_sizes_and_modes_and_never_contents: PASS")


def test_apply_does_each_step_with_exact_modes_and_owners() raises:
    """An apply does every step in order, with the mode and the owner asked
    for, and prints each step first."""
    var host = FakeHost(0)
    host.add_user("svc", 900)
    host.reply(List[String](SYSTEMCTL, "disable", "--now", "--", "x.service"), 0, "")
    host.reply(List[String](SYSTEMCTL, "restart", "--", "x.service"), 0, "")
    host.reply(List[String]("/bin/tool", "go"), 0, "")
    var p = Planner()
    _ = p.dir(host, "/srv/x", 0o750, _svc())
    _ = p.file(host, "/srv/x/f", 0o640, _svc(), _b("abc"))
    p.unit(UnitVerb.DISABLE_NOW, _l1("x.service"))
    p.unit(UnitVerb.RESTART, _l1("x.service"))
    p.run(Cmd("/bin/tool").arg("go"))
    var shown = _done(p.finish(), Mode.APPLY, host)
    assert_true(shown.startswith("+ mkdir /srv/x mode 0750 owner svc:svc\n"))
    var dir = host.node("/srv/x").value()
    assert_equal(dir.kind, Kind.DIR)
    assert_equal(dir.mode, 0o750)
    assert_equal(dir.uid, 900)
    assert_equal(dir.gid, 900)
    var file = host.node("/srv/x/f").value()
    assert_equal(file.mode, 0o640)
    assert_equal(file.uid, 900)
    assert_equal(file.gid, 900)
    assert_true(file.bytes == _b("abc"))
    var ran = List[String]()
    var calls = host.calls()
    for call in calls:
        if call[0] != GETENT:
            ran.append(_words_of(call))
    assert_equal(len(ran), 3)
    assert_equal(ran[0], "/usr/bin/systemctl disable --now -- x.service")
    assert_equal(ran[1], "/usr/bin/systemctl restart -- x.service")
    assert_equal(ran[2], "/bin/tool go")
    print("  test_apply_does_each_step_with_exact_modes_and_owners: PASS")


def _plan_it(mut host: FakeHost) raises -> Plan:
    var p = Planner()
    _ = p.dir(host, "/srv/x", 0o750, _svc())
    _ = p.file(host, "/srv/x/f", 0o640, _svc(), _b("abc"))
    return p.finish()


def test_a_second_plan_after_an_apply_is_empty() raises:
    """A rerun finds nothing to change and says so."""
    var host = FakeHost(0)
    host.add_user("svc", 900)
    var first = _plan_it(host)
    assert_equal(len(first.steps), 2)
    _ = _done(first, Mode.APPLY, host)
    var second = _plan_it(host)
    assert_equal(len(second.steps), 0)
    assert_equal(_done(second, Mode.APPLY, host), NOTHING_TO_DO + "\n")
    assert_equal(_done(second, Mode.DRY_RUN, host), NOTHING_TO_DO + "\n")
    print("  test_a_second_plan_after_an_apply_is_empty: PASS")


def _dir_steps(mut host: FakeHost, path: String, mode: Int, owner: Account) raises -> Int:
    var p = Planner()
    _ = p.dir(host, path, mode, owner)
    return len(p.finish().steps)


def _file_steps(mut host: FakeHost, path: String, mode: Int, owner: Account, bytes: String) raises -> Int:
    var p = Planner()
    _ = p.file(host, path, mode, owner, _b(bytes))
    return len(p.finish().steps)


def _absent_steps(mut host: FakeHost, path: String) raises -> Int:
    var p = Planner()
    _ = p.absent(host, path)
    return len(p.finish().steps)


def test_a_different_mode_owner_content_or_kind_is_planned() raises:
    """A planner that sees the same mode, owner, content and kind plans
    nothing, and each difference is a step; a user that does not exist yet
    cannot own anything yet, so what it owns is planned."""
    var host = FakeHost(0)
    host.add_user("svc", 900)
    host.put_dir("/d", 0o750, Ids(900, 900))
    host.put_file("/f", 0o640, Ids(900, 900), _b("abc"))
    host.reply(List[String](GETENT, "passwd", "later"), 2, "")
    host.reply(List[String](GETENT, "group", "later"), 2, "")
    assert_equal(_dir_steps(host, "/d", 0o750, _svc()), 0)
    assert_equal(_dir_steps(host, "/d", 0o700, _svc()), 1)
    assert_equal(_dir_steps(host, "/d", 0o750, Account.root()), 1)
    assert_equal(_dir_steps(host, "/f", 0o640, _svc()), 1)
    assert_equal(_file_steps(host, "/f", 0o640, _svc(), "abc"), 0)
    assert_equal(_file_steps(host, "/f", 0o640, _svc(), "abd"), 1)
    assert_equal(_file_steps(host, "/f", 0o600, _svc(), "abc"), 1)
    assert_equal(_file_steps(host, "/f", 0o640, Account.root(), "abc"), 1)
    assert_equal(_file_steps(host, "/d", 0o640, _svc(), ""), 1)
    assert_equal(_absent_steps(host, "/f"), 1)
    assert_equal(_dir_steps(host, "/d", 0o750, Account("later", "later")), 1)
    print("  test_a_different_mode_owner_content_or_kind_is_planned: PASS")


def test_a_service_is_enabled_started_or_restarted_as_needed() raises:
    """Enabled and active with no change is no step; a change restarts; an
    idle service is started; a service that is not enabled is enabled first."""
    var host = FakeHost(0)
    host.reply(List[String](SYSTEMCTL, "is-enabled", "up.service"), 0, "")
    host.reply(List[String](SYSTEMCTL, "is-active", "up.service"), 0, "")
    host.reply(List[String](SYSTEMCTL, "is-enabled", "idle.service"), 1, "")
    host.reply(List[String](SYSTEMCTL, "is-active", "idle.service"), 3, "")
    var p = Planner()
    assert_false(p.service(host, "up.service", False))
    assert_true(p.service(host, "up.service", True))
    assert_true(p.service(host, "idle.service", False))
    assert_true(p.service(host, "idle.service", True))
    var lines = List[String]()
    var plan = p.finish()
    for step in plan.steps:
        lines.append(step.describe())
    assert_equal(len(lines), 5)
    assert_equal(lines[0], "systemctl restart -- up.service")
    assert_equal(lines[1], "systemctl enable -- idle.service")
    assert_equal(lines[2], "systemctl start -- idle.service")
    assert_equal(lines[3], "systemctl enable -- idle.service")
    assert_equal(lines[4], "systemctl restart -- idle.service")
    print("  test_a_service_is_enabled_started_or_restarted_as_needed: PASS")


def test_applying_without_root_is_refused_and_does_nothing() raises:
    """An apply without root is refused before any step; a dry run needs no
    root at this layer (the verbs decide)."""
    var host = FakeHost(1000)
    host.add_user("svc", 900)
    var p = Planner()
    _ = p.dir(host, "/srv/x", 0o700, _svc())
    var plan = p.finish()
    var ran = _run(plan, Mode.APPLY, host)
    assert_true(Bool(ran.error))
    var err = ran.error.value()
    assert_true(err.is_not_root())
    assert_false(err.is_step())
    assert_false(err.is_write())
    assert_equal(err.euid, 1000)
    assert_equal(err.text(), "applying a plan needs root (effective uid is 1000)")
    assert_equal(String(err), "applying a plan needs root (effective uid is 1000)")
    assert_equal(ran.shown, "")
    assert_false(Bool(host.node("/srv/x")))
    _ = _done(plan, Mode.DRY_RUN, host)
    print("  test_applying_without_root_is_refused_and_does_nothing: PASS")


def test_a_failing_step_stops_the_plan_and_names_itself() raises:
    """The executor stops at the first failed step and names it; the error
    holds the exit status and nothing the program printed."""
    var host = FakeHost(0)
    host.reply(List[String]("/bin/bad"), 7, "SECRET-IN-OUTPUT")
    host.reply(List[String]("/bin/good"), 0, "")
    var p = Planner()
    p.run(Cmd("/bin/bad"))
    p.run(Cmd("/bin/good"))
    var ran = _run(p.finish(), Mode.APPLY, host)
    var err = ran.error.value()
    assert_true(err.is_step())
    assert_equal(err.index, 1)
    assert_equal(err.what, "run /bin/bad")
    assert_equal(err.why, "exit status 7")
    assert_equal(err.text(), "step 1 (run /bin/bad) failed: exit status 7")
    assert_false("SECRET" in ran.shown)
    assert_false("SECRET" in err.text())
    var seen = host.calls()
    for call in seen:
        assert_true(call[0] != "/bin/good")
    print("  test_a_failing_step_stops_the_plan_and_names_itself: PASS")


def test_a_user_is_made_before_what_it_owns_and_with_no_login() raises:
    """The owner of a step is looked up when the step runs, after the user is
    made; `useradd` has the flags that make a system user with no login and no
    home; a failing `useradd` is a failed step."""
    var host = FakeHost(0)
    host.reply(List[String](GETENT, "passwd", "svc"), 2, "")
    host.reply(List[String](GETENT, "group", "svc"), 2, "")
    var p = Planner()
    assert_true(p.user(host, "svc", "/var/lib/svc"))
    _ = p.dir(host, "/var/lib/svc", 0o700, _svc())
    var plan = p.finish()
    host.reply(
        List[String](
            USERADD,
            "--system",
            "--user-group",
            "--home-dir",
            "/var/lib/svc",
            "--no-create-home",
            "--shell",
            "/usr/sbin/nologin",
            "svc",
        ),
        0,
        "",
    )
    # The user is not there yet when the directory step looks it up: no such user.
    var ran = _run(plan, Mode.APPLY, host)
    assert_equal(
        ran.error.value().text(),
        "step 2 (mkdir /var/lib/svc mode 0700 owner svc:svc) failed: no user svc or group svc",
    )
    host.add_user("svc", 901)
    _ = _done(plan, Mode.APPLY, host)
    assert_equal(host.node("/var/lib/svc").value().uid, 901)
    # A failing useradd is a failed step.
    var other = FakeHost(0)
    other.reply(List[String](GETENT, "passwd", "svc"), 2, "")
    other.reply_prefix(List[String](USERADD), 9, "")
    var q = Planner()
    _ = q.user(other, "svc", "/h")
    var failed = _run(q.finish(), Mode.APPLY, other)
    assert_true(failed.error.value().text().endswith("exit status 9"))
    print("  test_a_user_is_made_before_what_it_owns_and_with_no_login: PASS")


def test_as_user_wraps_and_lookups_read_getent_exit_codes() raises:
    """`Cmd.as_user` puts the user switch ahead of the command, and a lookup
    reads a failing or garbled `getent` as no such user."""
    var cmd = Cmd("/bin/x").arg("a").as_user("svc")
    assert_equal(cmd.line(), "/usr/sbin/runuser -u svc -- /bin/x a")
    var host = FakeHost(0)
    host.reply(List[String](GETENT, "passwd", "ghost"), 2, "")
    host.reply(List[String](GETENT, "group", "ghost"), 0, "ghost:x:5:\n")
    assert_false(Bool(ids(host, Account("ghost", "ghost"))))
    host.reply(List[String](GETENT, "passwd", "odd"), 0, "garbage")
    host.reply(List[String](GETENT, "group", "odd"), 0, "odd:x:5:\n")
    assert_false(Bool(ids(host, Account("odd", "odd"))))
    var root = ids(host, Account.root())
    assert_true(Bool(root))
    assert_true(root.value() == Ids(0, 0))
    host.reply(List[String](GETENT, "passwd", "half"), 0, "half:x:7:7:::\n")
    host.reply(List[String](GETENT, "group", "half"), 2, "")
    assert_false(Bool(ids(host, Account("half", "half"))))
    host.add_user("svc", 900)
    assert_true(ids(host, Account("svc", "svc")).value() == Ids(900, 900))
    print("  test_as_user_wraps_and_lookups_read_getent_exit_codes: PASS")


def test_a_plan_formatted_with_debug_shows_no_file_contents() raises:
    """The text of every step prints the length of a file's bytes and never
    the bytes, whether a plan, a step or a failed equality assertion prints
    it."""
    var plan = Plan()
    plan.steps.append(Step.Dir("/d", 0o700, Account.root()))
    plan.steps.append(Step.File("/s", 0o600, Account.root(), _b("TOPSECRET-VALUE")))
    plan.steps.append(Step.Absent("/a"))
    plan.steps.append(Step.User("svc", "/h"))
    plan.steps.append(Step.Unit(UnitVerb.RESTART, _l1("a.service")))
    plan.steps.append(Step.Run(Cmd("/bin/x").arg("go")))
    var shown = String(plan)
    assert_false("TOPSECRET" in shown)
    assert_true("File" in shown and "15 bytes" in shown and "0600" in shown)
    var words = List[String]("Dir", "Absent", "User", "Unit", "Run", "Restart", "a.service", "/bin/x")
    for word in words:
        assert_true(word in shown)
    assert_equal(
        String(plan.steps[1]),
        'File { path: "/s", mode: 0600, owner: Account { user: "root", group: "root" }, bytes: 15 bytes }',
    )
    # A failed equality assertion prints through the same text.
    var other = Step.File("/s", 0o600, Account.root(), _b("OTHER-SECRET"))
    var message = String()
    try:
        assert_equal(plan.steps[1], other)
    except e:
        message = String(e)
    assert_true(len(message) > 0)
    assert_false("TOPSECRET" in message)
    assert_false("OTHER-SECRET" in message)
    print("  test_a_plan_formatted_with_debug_shows_no_file_contents: PASS")


def test_every_step_describes_itself_in_one_line() raises:
    """The plan line of each kind of step, and the debug text of the ones the
    test above does not show exactly."""
    assert_equal(Step.Dir("/d", 0o755, Account("a", "b")).describe(), "mkdir /d mode 0755 owner a:b")
    assert_equal(
        Step.File("/f", 0o4755, Account.root(), _b("")).describe(),
        "write /f mode 4755 owner root:root (0 bytes)",
    )
    assert_equal(Step.Absent("/x").describe(), "remove /x")
    assert_equal(
        Step.User("n", "/h").describe(),
        "useradd n (system user and group, home /h, no login)",
    )
    assert_equal(Step.Unit(UnitVerb.START, _l1("u.service")).describe(), "systemctl start -- u.service")
    assert_equal(Step.Unit(UnitVerb.DAEMON_RELOAD, List[String]()).describe(), "systemctl daemon-reload")
    assert_equal(
        Step.Unit(UnitVerb.DISABLE_NOW, _l2("-odd.service", "b.service")).describe(),
        "systemctl disable --now -- -odd.service b.service",
    )
    assert_equal(Step.Run(Cmd("/bin/t").arg("a b")).describe(), "run /bin/t a b")
    assert_equal(String(Step.Dir("/d", 0o700, Account.root())), 'Dir { path: "/d", mode: 0700, owner: Account { user: "root", group: "root" } }')
    assert_equal(String(Step.Absent("/a")), 'Absent { path: "/a" }')
    assert_equal(String(Step.User("svc", "/h")), 'User { name: "svc", home: "/h" }')
    assert_equal(String(Step.Unit(UnitVerb.RESTART, _l1("a.service"))), 'Unit { verb: Restart, units: ["a.service"] }')
    assert_equal(String(Step.Run(Cmd("/bin/x").arg("go"))), 'Run(Cmd { program: "/bin/x", args: ["go"] })')
    print("  test_every_step_describes_itself_in_one_line: PASS")


def test_steps_compare_by_every_member() raises:
    """Two steps are equal when their kind and every member of it are."""
    assert_true(Step.Absent("/a") == Step.Absent("/a"))
    assert_true(Step.Absent("/a") != Step.Absent("/b"))
    assert_true(Step.Absent("/a") != Step.User("/a", ""))
    assert_true(Step.Dir("/d", 0o700, Account.root()) == Step.Dir("/d", 0o700, Account.root()))
    assert_true(Step.Dir("/d", 0o700, Account.root()) != Step.Dir("/d", 0o750, Account.root()))
    assert_true(Step.Dir("/d", 0o700, Account.root()) != Step.Dir("/d", 0o700, _svc()))
    assert_true(Step.File("/f", 0o600, Account.root(), _b("a")) == Step.File("/f", 0o600, Account.root(), _b("a")))
    assert_true(Step.File("/f", 0o600, Account.root(), _b("a")) != Step.File("/f", 0o600, Account.root(), _b("b")))
    assert_true(Step.User("n", "/h") != Step.User("n", "/i"))
    assert_true(Step.Unit(UnitVerb.START, _l1("a")) != Step.Unit(UnitVerb.START, _l1("b")))
    assert_true(Step.Unit(UnitVerb.START, _l1("a")) != Step.Unit(UnitVerb.RESTART, _l1("a")))
    assert_true(Step.Run(Cmd("/x")) == Step.Run(Cmd("/x")))
    assert_true(Step.Run(Cmd("/x")) != Step.Run(Cmd("/y")))
    var plan = Plan()
    plan.steps.append(Step.Absent("/a"))
    var same = Plan()
    same.steps.append(Step.Absent("/a"))
    assert_true(plan == same)
    assert_true(plan != Plan())
    print("  test_steps_compare_by_every_member: PASS")


struct _FailingSink(Sink):
    """A sink that cannot be written to."""

    def put(mut self, text: String) raises HostError:
        raise HostError.other("disk full")


def test_a_plan_that_cannot_be_written_out_is_an_error_naming_why() raises:
    """The Rust `ExecError::Write`: a sink that fails stops the plan, in a dry
    run and in an apply, and a step whose line cannot be printed is not done."""
    var host = FakeHost(0)
    host.add_user("svc", 900)
    var p = Planner()
    _ = p.dir(host, "/srv/x", 0o700, _svc())
    var plan = p.finish()
    var failing = _FailingSink()
    var said = String()
    try:
        execute(plan, Mode.DRY_RUN, host, failing)
    except e:
        assert_true(e.is_write())
        assert_false(e.is_step())
        said = e.text()
    assert_equal(said, "cannot write the plan out: disk full")
    var again = _FailingSink()
    var applied = String()
    try:
        execute(plan, Mode.APPLY, host, again)
    except e:
        applied = e.text()
    assert_equal(applied, "cannot write the plan out: disk full")
    assert_false(Bool(host.node("/srv/x")))
    # An empty plan has to be written out as well.
    var empty = _FailingSink()
    var nothing = String()
    try:
        execute(Plan(), Mode.DRY_RUN, host, empty)
    except e:
        nothing = e.text()
    assert_equal(nothing, "cannot write the plan out: disk full")
    print("  test_a_plan_that_cannot_be_written_out_is_an_error_naming_why: PASS")


def test_a_host_that_fails_a_lookup_fails_the_planner_with_its_error() raises:
    """A stat that is denied and a command the host does not know are errors
    of the planner call, not a step that is guessed at."""
    var host = FakeHost(0)
    host.put_dir("/d", 0o700, Ids(0, 0))
    host.deny_stat("/d")
    var p = Planner()
    var denied = String()
    try:
        _ = p.dir(host, "/d", 0o700, Account.root())
    except e:
        denied = e.text()
    assert_equal(denied, "permission denied")
    var absent = String()
    try:
        _ = p.absent(host, "/d")
    except e:
        absent = e.text()
    assert_equal(absent, "permission denied")
    host.put_file("/f", 0o600, Ids(0, 0), _b("x"))
    host.deny_read("/f")
    var unread = String()
    try:
        _ = p.file(host, "/f", 0o600, Account.root(), _b("x"))
    except e:
        unread = e.text()
    assert_equal(unread, "permission denied")
    var unknown = String()
    try:
        _ = p.service(host, "x.service", False)
    except e:
        unknown = e.text()
    assert_equal(unknown, "fake host: unexpected command /usr/bin/systemctl is-enabled x.service")
    assert_equal(len(p.finish().steps), 0)
    print("  test_a_host_that_fails_a_lookup_fails_the_planner_with_its_error: PASS")


def test_a_step_that_a_host_refuses_is_named_with_the_hosts_words() raises:
    """A host error inside a step is the `why` of the failed step; a user that
    does not exist for a file is named the same way."""
    var host = FakeHost(0)
    host.reply(List[String](GETENT, "passwd", "gone"), 2, "")
    host.reply(List[String](GETENT, "group", "gone"), 2, "")
    var plan = Plan()
    plan.steps.append(Step.File("/f", 0o600, Account("gone", "gone"), _b("x")))
    var ran = _run(plan, Mode.APPLY, host)
    assert_equal(ran.shown, "+ write /f mode 0600 owner gone:gone (1 bytes)\n")
    assert_equal(
        ran.error.value().text(),
        "step 1 (write /f mode 0600 owner gone:gone (1 bytes)) failed: no user gone or group gone",
    )
    var removal = Plan()
    removal.steps.append(Step.Absent("/f"))
    host.put_file("/f", 0o600, Ids(0, 0), _b("x"))
    _ = _done(removal, Mode.APPLY, host)
    assert_false(Bool(host.node("/f")))
    var unit = Plan()
    unit.steps.append(Step.Unit(UnitVerb.START, _l1("nope.service")))
    var failed = _run(unit, Mode.APPLY, host)
    assert_equal(
        failed.error.value().text(),
        "step 1 (systemctl start -- nope.service) failed: fake host: unexpected command /usr/bin/systemctl start -- nope.service",
    )
    print("  test_a_step_that_a_host_refuses_is_named_with_the_hosts_words: PASS")


def main() raises:
    test_a_dry_run_lists_names_sizes_and_modes_and_never_contents()
    test_apply_does_each_step_with_exact_modes_and_owners()
    test_a_second_plan_after_an_apply_is_empty()
    test_a_different_mode_owner_content_or_kind_is_planned()
    test_a_service_is_enabled_started_or_restarted_as_needed()
    test_applying_without_root_is_refused_and_does_nothing()
    test_a_failing_step_stops_the_plan_and_names_itself()
    test_a_user_is_made_before_what_it_owns_and_with_no_login()
    test_as_user_wraps_and_lookups_read_getent_exit_codes()
    test_a_plan_formatted_with_debug_shows_no_file_contents()
    test_every_step_describes_itself_in_one_line()
    test_steps_compare_by_every_member()
    test_a_plan_that_cannot_be_written_out_is_an_error_naming_why()
    test_a_host_that_fails_a_lookup_fails_the_planner_with_its_error()
    test_a_step_that_a_host_refuses_is_named_with_the_hosts_words()
    print("test_plan: PASS")
