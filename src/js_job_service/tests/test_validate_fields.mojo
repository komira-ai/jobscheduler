# =============================================================================
# test_validate_fields.mojo: the refusal each fault is answered with, and the
# fields of a submitted job that the service-level tests of the Rust crate
# refuse through SubmitJob: the job id grammar, the environment, the history
# key, the native options, the retry policy, and the files.
#
# The port of `refused` (submit.rs) as `Fault.status`, and of the cases of
# submit_id_tests.rs, submit_env_tests.rs, submit_key_tests.rs,
# submit_native_tests.rs, submit_retry_tests.rs and submit_tests.rs that
# `validate::job` decides alone (the answers a client reads are their texts).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from connect import GRPC_STATUS_ALREADY_EXISTS, GRPC_STATUS_INVALID_ARGUMENT
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import ExecMode as ExecModeMsg
from js_proto.job import JobFile as JobFileMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import Layer as LayerMsg
from js_proto.job import NativeOptions
from js_proto.job import RefusalCode
from js_proto.job import RetryPolicy as RetryPolicyMsg
from js_types import JobIdFault

from js_job_service.validate import Fault
from js_job_service.validate_host import default_constraints
from js_job_service.validate_rig import (
    caps_text,
    constraints_spec,
    fault,
    host_layers,
    repeat,
    valid,
    wire,
)


def _invalid(got: Fault, message: String) raises:
    var status = got.status()
    assert_equal(status.code, GRPC_STATUS_INVALID_ARGUMENT)
    assert_equal(status.message, message)
    assert_false(Bool(status.refusal))
    assert_false(status.hidden)


def test_each_fault_is_answered_as_the_service_answers_it() raises:
    _invalid(
        Fault.job_id(JobIdFault.TooLong(101)),
        "field: spec.jobId: is 101 bytes, more than 100",
    )
    _invalid(
        Fault.job_id(JobIdFault.Byte(1)),
        "field: spec.jobId: has a byte other than a letter, a digit, '.', '_' or '-' at offset 1",
    )
    _invalid(Fault.field("spec.image"), "field: spec.image")
    _invalid(
        Fault.wire("spec.env", "invalid-env"), "field: spec.env: invalid-env"
    )
    _invalid(Fault.port(2, "hostPort"), "field: spec.ports[2].hostPort")
    _invalid(
        Fault.entry("layers", 1, "provider.ref"),
        "field: spec.layers[1].provider.ref",
    )
    _invalid(
        Fault.entry("hostPorts", 0, "protocol"),
        "field: spec.hostPorts[0].protocol",
    )
    _invalid(
        Fault.no_source("mounts", 3),
        "field: spec.mounts[3]: no source this server knows",
    )


def test_a_wall_limit_fault_is_a_refusal_with_its_code() raises:
    var low = Fault.wall_not_positive().status()
    assert_equal(low.code, GRPC_STATUS_INVALID_ARGUMENT)
    assert_equal(low.message, "the job has no wall limit, or one of 0")
    assert_equal(
        low.refusal.value().code.value,
        RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE,
    )
    assert_equal(low.refusal.value().detail, low.message)
    var high = Fault.wall_above_ceiling().status()
    assert_equal(high.code, GRPC_STATUS_INVALID_ARGUMENT)
    assert_equal(
        high.message, "the job's wall limit is above the service's ceiling"
    )
    assert_equal(
        high.refusal.value().code.value,
        RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING,
    )
    assert_false(GRPC_STATUS_ALREADY_EXISTS == high.code)


def test_a_fault_writes_the_message_of_its_answer() raises:
    assert_equal(String(Fault.field("spec.network")), "field: spec.network")
    assert_equal(
        String(Fault.port(0, "containerPort")),
        "field: spec.ports[0].containerPort",
    )


def test_faults_of_one_kind_differ_by_every_member() raises:
    assert_true(Fault.field("a") == Fault.field("a"))
    assert_true(Fault.field("a") != Fault.field("b"))
    assert_true(Fault.field("a") != Fault.wire("a", "x"))
    assert_true(Fault.wire("a", "x") != Fault.wire("a", "y"))
    assert_true(Fault.port(0, "a") != Fault.port(1, "a"))
    assert_true(Fault.entry("layers", 0, "a") != Fault.entry("mounts", 0, "a"))
    assert_true(Fault.no_source("layers", 0) != Fault.no_source("layers", 1))
    assert_true(
        Fault.job_id(JobIdFault.Byte(1)) != Fault.job_id(JobIdFault.Byte(2))
    )
    assert_true(Fault.wall_not_positive() != Fault.wall_above_ceiling())


def test_the_id_grammar_is_enforced() raises:
    # An empty id is the store's to mint; 101 bytes, a space, a slash and a
    # non-ASCII letter are refused with the exact message naming the length or
    # the offset of the first byte outside the alphabet, never the id; 100
    # bytes are accepted.
    assert_false(Bool(valid(wire("")).id))
    var bad_byte = "has a byte other than a letter, a digit, '.', '_' or '-' at offset "
    var ids: List[String] = [repeat("a", 101), "a b", "a/b", "é"]
    var reasons: List[String] = [
        "is 101 bytes, more than 100",
        String(bad_byte, 1),
        String(bad_byte, 1),
        String(bad_byte, 0),
    ]
    for i in range(4):
        var status = fault(wire(ids[i])).status()
        assert_equal(status.code, GRPC_STATUS_INVALID_ARGUMENT)
        assert_equal(status.message, String("field: spec.jobId: ", reasons[i]))
    var longest = repeat("a", 100)
    assert_equal(valid(wire(longest)).id.value().as_str(), longest)


def _env_fault(name: String, value: String) raises -> Fault:
    var spec = wire("env-bad")
    spec.env[name.copy()] = value.copy()
    return fault(spec)


def test_an_environment_the_wire_refuses_is_refused_naming_spec_env() raises:
    var names: List[String] = [
        "HOME",
        "TMPDIR",
        "LD_PRELOAD",
        "JS_X",
        "DYLD_INSERT_LIBRARIES",
        "IFS",
        "1BAD",
        "MODE",
    ]
    var values: List[String] = [
        "/scratch",
        "/scratch",
        "/scratch/hook.so",
        "1",
        "/scratch/hook.dylib",
        ",",
        "1",
        String("fa", chr(0), "st"),
    ]
    for i in range(len(names)):
        var got = _env_fault(names[i], values[i])
        assert_equal(got, Fault.wire("spec.env", "invalid-env"))
        assert_equal(got.status().message, "field: spec.env: invalid-env")


def test_an_environment_the_wire_carries_is_accepted_and_recorded_as_given() raises:
    var names: List[String] = ["LD", "home", "MY_HOME", "MODE"]
    for name in names:
        var spec = wire("env-ok")
        spec.env[name.copy()] = String("/x")
        var got = valid(spec)
        assert_equal(got.spec.env.get(name).value(), "/x")
    assert_equal(len(valid(wire("env-none")).spec.env), 0)


def _class(text: String) raises -> Fault:
    var spec = wire("class-bad")
    spec.history_key = text.copy()
    return fault(spec)


def test_a_history_key_is_one_to_512_printable_bytes() raises:
    assert_equal(
        _class(repeat("k", 513)), Fault.wire("spec.historyKey", "bad-length")
    )
    var unprintable: List[String] = ["a\nb", "a\tb", String("a", chr(127)), "café"]
    for text in unprintable:
        assert_equal(
            _class(text), Fault.wire("spec.historyKey", "not-printable-ascii")
        )
    assert_equal(
        _class(repeat("k", 513)).status().message,
        "field: spec.historyKey: bad-length",
    )
    var accepted: List[String] = [
        repeat("k", 512),
        "cell//pkg:name rust_compile build",
    ]
    for text in accepted:
        var spec = wire("class-ok")
        spec.history_key = text.copy()
        assert_equal(valid(spec).spec.history_key.value().as_str(), text)
    assert_false(Bool(valid(wire("class-none")).spec.history_key))


def _mac() -> ConstraintsMsg:
    var constraints = default_constraints()
    constraints.os = "macos"
    return constraints^


def _native(
    constraints: ConstraintsMsg, unix_sockets: Bool, local_mounts: Bool
) -> JobSpecMsg:
    var spec = constraints_spec(constraints)
    spec.native = Optional[NativeOptions](NativeOptions(unix_sockets, local_mounts))
    return spec^


def test_a_mac_job_asking_for_native_options_is_recorded_as_capabilities() raises:
    var sockets = valid(_native(_mac(), True, False))
    assert_equal(caps_text(sockets), "unix-sockets=true")
    assert_equal(sockets.spec.constraints.os.value(), "macos")
    assert_equal(caps_text(valid(_native(_mac(), False, True))), "local-mounts=true")
    assert_equal(
        caps_text(valid(_native(_mac(), True, True))),
        "local-mounts=true;unix-sockets=true",
    )


def test_the_mode_or_the_system_makes_a_job_native_and_an_empty_message_asks_for_nothing() raises:
    var by_mode = default_constraints()
    by_mode.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_SANDBOX_EXEC)
    assert_equal(
        caps_text(valid(_native(by_mode, True, True))),
        "local-mounts=true;unix-sockets=true",
    )
    assert_equal(caps_text(valid(_native(_mac(), False, False))), "")
    assert_equal(caps_text(valid(wire("absent"))), "")


def test_a_job_that_does_not_run_natively_cannot_ask_for_native_options() raises:
    var linux = default_constraints()
    linux.os = "linux"
    var container = default_constraints()
    container.os = "macos"
    container.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_CONTAINER)
    var no_system = default_constraints()
    var cases: List[ConstraintsMsg] = [linux^, container^, no_system^]
    for i in range(len(cases)):
        assert_equal(
            fault(_native(cases[i], True, False)), Fault.field("spec.native")
        )
    var layers = _native(_mac(), True, False)
    layers.layers = host_layers(1)
    assert_equal(fault(layers), Fault.field("spec.native"))
    var no_image = _native(_mac(), True, False)
    no_image.image = ""
    no_image.command = "/bin/run"
    no_image.layers = host_layers(1)
    assert_equal(fault(no_image), Fault.field("spec.native"))
    var only_mounts = default_constraints()
    only_mounts.os = "linux"
    assert_equal(
        fault(_native(only_mounts, False, True)), Fault.field("spec.native")
    )
    assert_equal(
        fault(_native(only_mounts, False, True)).status().message,
        "field: spec.native",
    )
    # Neither option on is no ask, whatever the job runs on.
    var linux_empty = default_constraints()
    linux_empty.os = "linux"
    assert_equal(caps_text(valid(_native(linux_empty, False, False))), "")


def _retry(max_attempts: UInt32, initial: Optional[UInt32], longest: Optional[UInt32]) -> JobSpecMsg:
    var spec = wire("retry")
    spec.retry = Optional[RetryPolicyMsg](
        RetryPolicyMsg(max_attempts, initial.copy(), longest.copy())
    )
    return spec^


def test_a_backoff_cap_below_its_initial_wait_is_refused() raises:
    # Below an initial wait given (5 and 4, 1 and 0, 3600 and 3599), below the
    # default of 10 seconds when none is given (9, 0), and below the initial
    # wait cut to an hour (7200 given, 3599 refused).
    var given: List[Bool] = [True, True, True, False, False, True]
    var initials: List[UInt32] = [5, 1, 3600, 0, 0, 7200]
    var longests: List[UInt32] = [4, 0, 3599, 9, 0, 3599]
    for i in range(len(longests)):
        var initial = Optional[UInt32]()
        if given[i]:
            initial = initials[i]
        var got = fault(_retry(3, initial, Optional[UInt32](longests[i])))
        assert_equal(got, Fault.field("spec.retry.maxBackoffSeconds"))
        assert_equal(
            got.status().message, "field: spec.retry.maxBackoffSeconds"
        )
        assert_false(Bool(got.status().refusal))


def test_a_policy_at_the_boundary_is_taken_and_recorded_in_nanoseconds() raises:
    var at_initial = valid(_retry(3, Optional[UInt32](5), Optional[UInt32](5)))
    assert_equal(at_initial.spec.retry.value().max_attempts, 3)
    assert_equal(at_initial.spec.retry.value().initial_backoff_ns.value(), 5_000_000_000)
    assert_equal(at_initial.spec.retry.value().max_backoff_ns.value(), 5_000_000_000)
    # At the default initial wait of 10 seconds.
    assert_true(Bool(valid(_retry(3, None, Optional[UInt32](10))).spec.retry))
    # An initial wait above the hour is cut to it, and a cap of it is taken.
    assert_true(Bool(valid(_retry(3, Optional[UInt32](7200), Optional[UInt32](3600))).spec.retry))
    # No cap given, and no attempts ceiling: 0 and the largest count are kept.
    var none = valid(_retry(0, Optional[UInt32](5), None))
    assert_equal(none.spec.retry.value().max_attempts, 0)
    assert_false(Bool(none.spec.retry.value().max_backoff_ns))
    var most = valid(_retry(UInt32.MAX, None, None))
    assert_equal(most.spec.retry.value().max_attempts, UInt32.MAX)
    assert_false(Bool(valid(wire("no-retry")).spec.retry))


def test_files_are_recorded_as_bytes_and_a_bad_name_is_refused() raises:
    var spec = wire("files")
    spec.files = [
        JobFileMsg(String("b-name"), String("two")),
        JobFileMsg(String("a-name"), String("one")),
    ]
    var got = valid(spec)
    var contents = got.spec.files.contents().value().copy()
    assert_equal(len(contents), 2)
    assert_equal(len(contents.get("a-name").value()), 3)
    var twice = wire("files")
    twice.files = [
        JobFileMsg(String("same"), String("x")),
        JobFileMsg(String("same"), String("y")),
    ]
    assert_equal(fault(twice), Fault.field("spec.files"))
    var nul = wire("files")
    nul.files = [JobFileMsg(String("nul"), String("a", chr(0), "b"))]
    assert_equal(fault(nul), Fault.field("spec.files"))


def test_a_layer_message_with_no_source_is_refused_by_its_index() raises:
    var spec = wire("job-1")
    spec.layers = [LayerMsg(0, None, None, None)]
    assert_equal(fault(spec), Fault.no_source("layers", 0))


def main() raises:
    test_each_fault_is_answered_as_the_service_answers_it()
    test_a_wall_limit_fault_is_a_refusal_with_its_code()
    test_a_fault_writes_the_message_of_its_answer()
    test_faults_of_one_kind_differ_by_every_member()
    test_the_id_grammar_is_enforced()
    test_an_environment_the_wire_refuses_is_refused_naming_spec_env()
    test_an_environment_the_wire_carries_is_accepted_and_recorded_as_given()
    test_a_history_key_is_one_to_512_printable_bytes()
    test_a_mac_job_asking_for_native_options_is_recorded_as_capabilities()
    test_the_mode_or_the_system_makes_a_job_native_and_an_empty_message_asks_for_nothing()
    test_a_job_that_does_not_run_natively_cannot_ask_for_native_options()
    test_a_backoff_cap_below_its_initial_wait_is_refused()
    test_a_policy_at_the_boundary_is_taken_and_recorded_in_nanoseconds()
    test_files_are_recorded_as_bytes_and_a_bad_name_is_refused()
    test_a_layer_message_with_no_source_is_refused_by_its_index()
    print("test_validate_fields: PASS")
