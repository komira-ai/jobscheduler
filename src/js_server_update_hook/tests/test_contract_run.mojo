# =============================================================================
# test_contract_run.mojo: the rest of the hook's contract with the updater: the
# record's rules, the reason tokens, the verb's `run` and the exit codes with
# their last lines.
#
# The ported tests of crates/js-lease-server/tests/update_hook/contract_run.rs.
# The exit codes are read from the Rust test's golden file
# (`golden/exit_codes.txt`, BUCK `test_data`, the same bytes).
#
# Differences from the Rust tests:
# - a closed standard output cannot be tested: an `Output` cannot fail
#   (`a_closed_stdout_still_gives_the_exit_code` is not ported);
# - `the_server_answers_the_verb_before_its_flags_are_parsed` runs
#   `js_server_update_hook.verb.run`, the function the server program calls, as
#   the server's Mojo program does not exist yet (step J33);
# - a record is built in Mojo: the record's JSON is not compared with a fixture.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_hook import Outcome, Step, is_reason_token

from js_server_update_hook.args import DEFAULT_UNIT, Invocation
from js_server_update_hook.done import Done
from js_server_update_hook.params import Params
from js_server_update_hook.reason import Reason, Report
from js_server_update_hook.record import RECORD_SCHEMA, Invalid, Record, Rollback, validate
from js_server_update_hook.testing import Rig, free, held, status, unreachable
from js_server_update_hook.ports import Schema
from js_server_update_hook.verb import StepHost, StringOutput, is_verb, run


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


def _words(*words: String) -> List[String]:
    var out = List[String]()
    for w in words:
        out.append(w)
    return out^


# ----------------------------------------------------------------- record.rs


def _invalid(rig: Rig, record: Record) -> Optional[Invalid]:
    """The rule `record` breaks, none when it is valid."""
    try:
        validate(record, rig.env.declaration, rig.params)
    except e:
        return Optional[Invalid](e^)
    return None


def _without(value: JsonValue, key: String) raises -> JsonValue:
    """`value`, an object, with the member `key` taken out."""
    var out = JsonValue.empty_object()
    for i in range(value.num_members()):
        if value.key_at(i) != key:
            out.set_member(value.key_at(i), value.value_at(i))
    return out^


def test_a_record_of_this_update_is_valid() raises:
    """A record `prepare` wrote for the params validates, and both `Invalid` rules say their texts."""
    var rig = Rig()
    var record = rig.prepared(Optional[String]("old"))
    assert_false(Bool(_invalid(rig, record)))
    assert_equal(
        String(Invalid.of_unit("x")),
        'the record\'s unit "x" is not the declared unit named by --unit',
    )
    assert_equal(
        String(Invalid.other_update()),
        "the record is of another update than the params table's",
    )


def test_a_record_of_another_unit_is_refused() raises:
    """A record whose unit is not the declaration's, or not the params' `--unit`, is `Unit` carrying the record's unit, even when the update also differs."""
    var rig = Rig()
    var record = rig.prepared(None)
    rig.env.declaration.unit = "other.service"
    assert_true(_invalid(rig, record).value() == Invalid.of_unit(record.unit))
    rig.env.declaration.unit = record.unit
    rig.params.unit = "flag.service"
    assert_true(_invalid(rig, record).value() == Invalid.of_unit(record.unit))
    rig.params.unit = record.unit
    var both = record.copy()
    both.unit = "third.service"
    both.target = "9.9.9"
    assert_true(_invalid(rig, both).value() == Invalid.of_unit("third.service"))


def _other_update(rig: Rig, record: Record) -> Bool:
    var found = _invalid(rig, record)
    return Bool(found) and found.value() == Invalid.other_update()


def test_a_record_of_another_update_is_refused() raises:
    """A record whose staged release, target version or previous release differs from the params' is `OtherUpdate`, including a previous release for a first install and none for an update."""
    var rig = Rig()
    var good = rig.prepared(None)
    var staged = good.copy()
    staged.staged = rig.path("releases/3.0.0")
    var target = good.copy()
    target.target = "3.0.0"
    var previous = good.copy()
    previous.previous_target = Optional[String](rig.path("releases/0.9.0"))
    var none_for_some = good.copy()
    none_for_some.previous_target = None
    assert_true(_other_update(rig, staged))
    assert_true(_other_update(rig, target))
    assert_true(_other_update(rig, previous))
    assert_true(_other_update(rig, none_for_some))
    var first = Rig.first_install()
    var with_previous = first.prepared(None)
    with_previous.previous_target = Optional[String](first.previous())
    assert_true(_other_update(first, with_previous))
    assert_false(Bool(_invalid(first, first.prepared(None))))


def test_a_record_is_the_update_with_no_marks_and_round_trips() raises:
    """`Record(params, previous)` copies the update from the params with every mark clear, and a record round-trips through JSON; an unknown field or a missing one is refused."""
    var rig = Rig()
    var record = Record(rig.params, Optional[String](rig.previous()))
    assert_equal(record.schema, RECORD_SCHEMA)
    assert_equal(RECORD_SCHEMA, 1)
    assert_equal(record.target, "2.0.0")
    assert_equal(record.previous.value(), "1.0.0")
    assert_equal(record.staged, rig.staged())
    assert_equal(record.previous_target.value(), rig.previous())
    assert_equal(record.unit, DEFAULT_UNIT)
    assert_false(Bool(record.holder))
    assert_false(Bool(record.store_schema))
    assert_false(record.stop_begun or record.link_moved)
    assert_false(record.start_issued or record.verify_ok)
    assert_true(record.rb == Rollback())
    assert_false(Bool(record.rb_holder))

    var json = record.to_json()
    assert_true(Record.from_json(json) == record)
    var extra = record.to_json()
    extra.set_member("surprise", JsonValue.from_bool(True))
    var refused = False
    try:
        _ = Record.from_json(extra)
    except:
        refused = True
    assert_true(refused)
    var lacking = record.to_json()
    lacking = _without(lacking, "target")
    refused = False
    try:
        _ = Record.from_json(lacking)
    except:
        refused = True
    assert_true(refused)
    var rb = JsonValue.empty_object()
    rb.set_member("stop_begun", JsonValue.from_bool(True))
    rb.set_member("link_restored", JsonValue.from_bool(False))
    rb.set_member("start_issued", JsonValue.from_bool(False))
    rb.set_member("serving_ok", JsonValue.from_bool(False))
    rb.set_member("extra", JsonValue.from_u64(1))
    refused = False
    try:
        _ = Rollback.from_json(rb)
    except:
        refused = True
    assert_true(refused)


# ----------------------------------------------------------------- report.rs


def test_every_reason_is_a_valid_distinct_token() raises:
    """Every reason in `Reason.all()` is a token the updater accepts, the tokens are distinct, and `all()` lists every reason once and in order."""
    var seen = List[String]()
    var all = Reason.all()
    for i in range(len(all)):
        assert_equal(all[i].index(), i)
        var token = String(all[i].as_str())
        assert_true(is_reason_token(token), token)
        for other in seen:
            assert_true(other != token, token + " is given twice")
        seen.append(token)
    assert_equal(len(seen), 15)
    var expected = _words(
        "bad_args", "bad_params", "locked", "state_invalid",
        "store_unreachable", "schema_unsupported", "stop_failed",
        "lock_not_released", "link_failed", "start_failed", "no_lock",
        "not_serving", "no_previous_release", "rollback_not_serving",
        "not_verified",
    )
    for i in range(15):
        assert_equal(seen[i], expected[i])


# ----------------------------------------------------------------- verb


struct Seen(StepHost, Movable):
    """A host that keeps what its step was given and ends with `outcome`."""

    var calls: Int
    """How many steps ran."""
    var last_step: Step
    """The step of the last call."""
    var store: Optional[String]
    """The `--store` of the last call."""
    var healthz: Optional[String]
    """The `--healthz-url` address of the last call."""
    var params: Optional[Params]
    """The params of the last call."""
    var outcome: Outcome
    """How every step ends."""
    var detail: Optional[String]
    """What it says."""
    var releases: List[Optional[String]]
    """The release link of each call's params."""
    var units: List[String]
    """The unit of each call's params."""

    def __init__(out self, outcome: Outcome = Outcome.SUCCESS):
        self.calls = 0
        self.last_step = Step.CLEANUP
        self.store = None
        self.healthz = None
        self.params = None
        self.outcome = outcome
        self.detail = None
        self.releases = List[Optional[String]]()
        self.units = List[String]()

    def step(mut self, invocation: Invocation, params: Params) -> Done:
        """Keeps the call and answers."""
        self.calls += 1
        self.last_step = invocation.step
        self.store = invocation.flags.store.copy()
        self.healthz = invocation.flags.healthz.copy()
        self.params = Optional[Params](params.copy())
        self.releases.append(params.release_link.copy())
        self.units.append(params.unit)
        var done = Done(self.outcome, Report())
        done.report.detail = self.detail.copy()
        return done^


struct Ran(Movable):
    """What a run of the verb did."""

    var code: Int
    var out: String
    var err: String

    def __init__(out self, code: Int, var out: String, var err: String):
        self.code = code
        self.out = out^
        self.err = err^


def _invoke(words: List[String], mut host: Seen) -> Ran:
    var out = StringOutput()
    var err = StringOutput()
    var code = run(words, out, err, host)
    return Ran(code, out.text, err.text)


def _params_file(dir: String, staged: String) raises -> String:
    var file = dir + "/params.toml"
    with open(file, "w") as f:
        f.write(
            '"updater.staged_release" = "' + staged + '"\n'
            '"updater.target_version" = "2.0.0"\n'
            "defer_retry_secs = 60\n"
        )
    return file


def test_a_refused_command_line_exits_1_with_bad_args() raises:
    """A refused command line exits 1 without running a step, with the refusal on stderr prefixed `js-lease-server update-hook: ` and a `bad_args` failure with the same words as the last line."""
    var host = Seen()
    var got = _invoke(_words("js-lease-server", "update-hook", "frob"), host)
    assert_equal(got.code, 1)
    assert_equal(host.calls, 0)
    assert_equal(got.err, 'js-lease-server update-hook: unknown step "frob"\n')
    var line = Report.failure(Reason.BAD_ARGS, 'unknown step "frob"').to_line()
    assert_equal(got.out, line + "\n")
    assert_true('"reason":"bad_args"' in line)
    assert_true('"class":"release"' in line)


def test_an_unreadable_params_file_exits_1_with_bad_params() raises:
    """A params file that cannot be read or is wrong exits 1 as `bad_params`, with the words on both streams, and no step runs."""
    var dir = realpath(mkdtemp())
    var host = Seen()
    var missing = dir + "/absent.toml"
    var got = _invoke(
        _words("js-lease-server", "update-hook", "cleanup", "--params", missing),
        host,
    )
    assert_equal(got.code, 1)
    assert_equal(host.calls, 0)
    var prefix = "js-lease-server update-hook: cannot read the params file: "
    assert_true(got.err.startswith(prefix), got.err)
    assert_true(missing in got.err, got.err)
    assert_true(got.err.endswith("\n"))
    assert_true('"reason":"bad_params"' in got.out, got.out)
    assert_true(got.out.endswith("\n"))

    var wrong = dir + "/wrong.toml"
    with open(wrong, "w") as f:
        f.write("defer_retry_secs = 1\n")
    got = _invoke(
        _words("js-lease-server", "update-hook", "cleanup", "--params", wrong),
        host,
    )
    var said = 'params key "updater.staged_release" is required'
    assert_equal(got.err, "js-lease-server update-hook: " + said + "\n")
    assert_equal(got.out, Report.failure(Reason.BAD_PARAMS, said).to_line() + "\n")
    assert_equal(host.calls, 0)
    _remove_tree(dir)


def test_a_prepare_artifact_that_is_not_the_staged_release_is_refused() raises:
    """`prepare` given a directory other than the table's staged release exits 1 as `bad_args` with the exact words and runs no step; given the same directory it reaches the step."""
    var dir = realpath(mkdtemp())
    var params = _params_file(dir, "/staged/2.0.0")
    var host = Seen()
    var got = _invoke(
        _words("js-lease-server", "update-hook", "prepare", "/other/2.0.0", "--params", params),
        host,
    )
    var detail = 'the artifact "/other/2.0.0" is not the staged release updater.staged_release names ("/staged/2.0.0")'
    assert_equal(got.code, 1)
    assert_equal(host.calls, 0)
    assert_equal(got.err, "js-lease-server update-hook: " + detail + "\n")
    assert_equal(got.out, Report.failure(Reason.BAD_ARGS, detail).to_line() + "\n")
    var ok = _invoke(
        _words("js-lease-server", "update-hook", "prepare", "/staged/2.0.0", "--params", params),
        host,
    )
    assert_equal(host.calls, 1)
    assert_equal(ok.code, 0)
    assert_equal(ok.err, "")
    _remove_tree(dir)


def test_a_good_invocation_reaches_the_step_with_the_flags_in_the_params() raises:
    """A good invocation reaches the host's step with the invocation and the params the file holds with the flags put in, with no flags the default unit and no link; the step's report is the stdout line."""
    var dir = realpath(mkdtemp())
    var params = _params_file(dir, "/staged/2.0.0")
    var host = Seen()
    host.detail = Optional[String]("hello")
    var got = _invoke(
        _words(
            "js-lease-server", "update-hook", "--release-link=/opt/link",
            "--unit=u.service", "--store=/opt/store",
            "--healthz-url=http://127.0.0.1:99", "verify", "--params", params,
        ),
        host,
    )
    assert_equal(host.calls, 1)
    assert_true(host.last_step == Step.VERIFY)
    assert_equal(host.store.value(), "/opt/store")
    assert_equal(host.healthz.value(), "127.0.0.1:99")
    assert_equal(host.releases[0].value(), "/opt/link")
    assert_equal(host.units[0], "u.service")
    assert_equal(host.params.value().target_version, "2.0.0")
    assert_equal(host.params.value().defer_retry_secs, 60)
    var plain = _invoke(
        _words("js-lease-server", "update-hook", "verify", "--params", params),
        host,
    )
    assert_false(Bool(host.releases[1]))
    assert_equal(host.units[1], DEFAULT_UNIT)
    var report = Report()
    report.detail = Optional[String]("hello")
    assert_equal(got.out, report.to_line() + "\n")
    assert_equal(plain.out, got.out)
    assert_equal(got.err, "")
    _remove_tree(dir)


def test_the_exit_status_is_the_steps_outcome() raises:
    """Each outcome a step returns is the process's exit status: 0, 1, 75 and 76."""
    var dir = realpath(mkdtemp())
    var params = _params_file(dir, "/staged/2.0.0")
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.SUCCESS)
    outcomes.append(Outcome.FAILURE)
    outcomes.append(Outcome.DEFERRED)
    outcomes.append(Outcome.HALT)
    var codes = List[Int]()
    codes.append(0)
    codes.append(1)
    codes.append(75)
    codes.append(76)
    for i in range(4):
        var host = Seen(outcomes[i])
        var got = _invoke(
            _words("js-lease-server", "update-hook", "cleanup", "--params", params),
            host,
        )
        assert_equal(got.code, codes[i])
    _remove_tree(dir)


def test_only_the_second_word_selects_the_verb() raises:
    """`is_verb` is true only when the second word is `update-hook`: false for another verb, no arguments, the program name alone and the verb in first place."""
    assert_true(is_verb(_words("js-lease-server", "update-hook")))
    assert_true(is_verb(_words("x", "update-hook", "cleanup")))
    assert_false(is_verb(_words("js-lease-server", "--listen")))
    assert_false(is_verb(_words("js-lease-server", "update-hooks")))
    assert_false(is_verb(_words("js-lease-server", "")))
    assert_false(is_verb(List[String]()))
    assert_false(is_verb(_words("js-lease-server")))
    assert_false(is_verb(_words("update-hook")))
    assert_false(is_verb(_words("update-hook", "js-lease-server")))


def test_the_server_answers_the_verb_before_its_flags_are_parsed() raises:
    """`update-hook` alone exits 1 with `bad_args` `no step given`, the refusal on stderr, and no usage text from the server's flag parser on either stream."""
    var host = Seen()
    var got = _invoke(_words("js-lease-server", "update-hook"), host)
    assert_equal(got.code, 1)
    assert_equal(got.err, "js-lease-server update-hook: no step given\n")
    assert_equal(got.out, Report.failure(Reason.BAD_ARGS, "no step given").to_line() + "\n")
    assert_false("Usage" in got.out or "Usage" in got.err)


# ----------------------------------------------------------------- the exit codes


def _started(mut rig: Rig) raises -> Record:
    """A record as cutover leaves it after its start, with the link on the staged release."""
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    record.link_moved = True
    record.start_issued = True
    rig.put(record)
    rig.fakes().link_target = Optional[String](rig.staged())
    return record^


def _step_of(name: String) -> Step:
    if name.startswith("prepare"):
        return Step.PREPARE
    if name.startswith("cutover"):
        return Step.CUTOVER
    if name.startswith("verify"):
        return Step.VERIFY
    if name.startswith("rollback"):
        return Step.ROLLBACK
    return Step.CLEANUP


def _setup(name: String, mut rig: Rig) raises:
    if name == "prepare_store_unreachable":
        rig.fakes().schema_unreachable = True
    elif name == "prepare_schema_missing":
        rig.fakes().schema_answer = Schema.missing()
    elif name == "prepare_link_outside":
        rig.fakes().link_target = Optional[String](rig.path("elsewhere/1.0.0"))
    elif name == "prepare_after_cutover_began":
        var record = rig.prepared(Optional[String]("old"))
        record.stop_begun = True
        rig.put(record)
    elif name == "cutover_ok":
        assert_true(rig.run(Step.PREPARE).outcome == Outcome.SUCCESS)
        rig.env.ports.answer([free()])
    elif name == "cutover_lock_held":
        assert_true(rig.run(Step.PREPARE).outcome == Outcome.SUCCESS)
    elif name == "verify_ok":
        _ = _started(rig)
        rig.env.ports.answer([held("new")])
    elif name == "verify_no_new_lock":
        _ = _started(rig)
    elif name == "verify_not_serving":
        _ = _started(rig)
        rig.env.ports.answer([held("new")])
        rig.fakes().answers = [status(503)]
    elif name == "verify_unit_died":
        _ = _started(rig)
        rig.env.ports.set_state("inactive", "dead")
    elif name == "rollback_never_stopped" or name == "cleanup_not_verified":
        rig.put(rig.prepared(Optional[String]("old")))
    elif name == "rollback_ok":
        _ = _started(rig)
        rig.env.ports.answer([held("old"), free(), held("new")])
    elif name == "rollback_unknown_release":
        _ = _started(rig)
        rig.fakes().link_target = Optional[String](rig.path("releases/9.9.9"))
    elif name == "cleanup_ok":
        var record = _started(rig)
        record.verify_ok = True
        rig.put(record)


def _line_of(mut rig: Rig, name: String, step: Step) -> String:
    var done = rig.run(step)
    var line = String(done.report.to_line()).replace(rig.root, "<root>")
    return name + " " + String(step.name()) + " " + String(done.outcome.code()) + " " + line + "\n"


def test_exit_codes_are_the_contract() raises:
    """The five steps, run on the rig, end with the exit codes 0, 1, 75 and 76 and the last lines the golden file pins by exact equality, with the rig's root shown as `<root>`."""
    var names = _words(
        "prepare_ok", "prepare_store_unreachable", "prepare_schema_missing",
        "prepare_link_outside", "prepare_after_cutover_began",
        "cutover_without_record", "cutover_ok", "cutover_lock_held",
        "verify_ok", "verify_no_new_lock", "verify_not_serving",
        "verify_unit_died", "rollback_never_stopped", "rollback_ok",
        "rollback_unknown_release", "cleanup_not_verified", "cleanup_ok",
        "cleanup_after_cleanup",
    )
    var actual = String()
    for name in names:
        var rig = Rig()
        _setup(name, rig)
        actual += _line_of(rig, name, _step_of(name))
    var first = Rig.first_install()
    var record = first.prepared(None)
    record.stop_begun = True
    record.link_moved = True
    first.put(record)
    actual += _line_of(first, "rollback_first_install_moved", Step.ROLLBACK)
    with open("golden/exit_codes.txt", "r") as f:
        var golden = f.read()
        assert_equal(actual, golden)


def main() raises:
    test_a_record_of_this_update_is_valid()
    test_a_record_of_another_unit_is_refused()
    test_a_record_of_another_update_is_refused()
    test_a_record_is_the_update_with_no_marks_and_round_trips()
    test_every_reason_is_a_valid_distinct_token()
    test_a_refused_command_line_exits_1_with_bad_args()
    test_an_unreadable_params_file_exits_1_with_bad_params()
    test_a_prepare_artifact_that_is_not_the_staged_release_is_refused()
    test_a_good_invocation_reaches_the_step_with_the_flags_in_the_params()
    test_the_exit_status_is_the_steps_outcome()
    test_only_the_second_word_selects_the_verb()
    test_the_server_answers_the_verb_before_its_flags_are_parsed()
    test_exit_codes_are_the_contract()
    print("test_contract_run: PASS")
