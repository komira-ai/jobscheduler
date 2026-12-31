# =============================================================================
# test_commands.mojo: `commands()`, the command table of `js` the Rust
# generator js-job-surface writes as a Mojo table (commands.mojo).
#
# The ported cases of `the_job_service_requires_eight_flags_and_keys_submit_on_its_id`
# (crates/xtask/tests/job_surface.rs), the commands each call becomes, and
# one flag of each kind the table holds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_job_surface import Command, Flag, Kind, calls, commands

# The commands, one per call of the job service, in the definition's order.
comptime COMMANDS = "job submit,job get,job list,job cancel,job result,job logs,host list,host cordon,host uncordon,host host-taint,host retire,pool list,provider list,usage"


def _joined(words: List[String], sep: String) -> String:
    var out = String()
    for i in range(len(words)):
        if i > 0:
            out += sep
        out += words[i]
    return out^


def _command(table: List[Command], words: String) raises -> Command:
    for i in range(len(table)):
        if _joined(table[i].path, " ") == words:
            return table[i].copy()
    raise Error(String("no command ") + words)


def _flag(command: Command, name: String) raises -> Flag:
    for i in range(len(command.flags)):
        if command.flags[i].name == name:
            return command.flags[i].copy()
    raise Error(String("no flag --") + name)


def test_each_call_is_one_command_in_the_definitions_order() raises:
    var table = commands()
    var calls_ = calls()
    var paths = List[String]()
    assert_equal(len(table), len(calls_))
    for i in range(len(table)):
        paths.append(_joined(table[i].path, " "))
        assert_equal(table[i].rpc, calls_[i].rpc)
        assert_equal(table[i].request, calls_[i].request)
        assert_equal(table[i].response, calls_[i].response)
        assert_equal(table[i].streaming, calls_[i].streaming)
        assert_equal(table[i].idempotency, calls_[i].idempotency)
        assert_true(table[i].doc.byte_length() > 0, table[i].rpc)
    assert_equal(_joined(paths, ","), COMMANDS)


def test_the_job_service_requires_eight_flags() raises:
    var table = commands()
    var required = List[String]()
    for i in range(len(table)):
        for j in range(len(table[i].flags)):
            if table[i].flags[j].required:
                required.append(_joined(table[i].path, " ") + " --" + table[i].flags[j].name)
    assert_equal(
        _joined(required, ","),
        "job get --job-id,job cancel --job-id,job result --job-id,job logs --job-id,host cordon --host-id,host uncordon --host-id,host host-taint --host-id,host retire --host-id",
    )


def test_submit_is_keyed_on_its_id_flag() raises:
    var table = commands()
    var keyed = List[String]()
    for i in range(len(table)):
        if table[i].retry_key:
            var key = table[i].retry_key.value().copy()
            var flags = List[String]()
            for j in range(len(table[i].flags)):
                if _joined(table[i].flags[j].field, ".") == _joined(key, "."):
                    flags.append(table[i].flags[j].name)
            keyed.append(_joined(table[i].path, " ") + ": " + _joined(key, ".") + " --" + _joined(flags, ","))
    assert_equal(_joined(keyed, ";"), "job submit: spec.job_id --id")
    # The key's flag is not required: the command fills it when it is not
    # given.
    var submit = _command(table, "job submit")
    assert_false(_flag(submit, "id").required)


def test_a_flag_of_each_kind() raises:
    var submit = _command(commands(), "job submit")
    var cpu = _flag(submit, "spec.needs.cpu-millis")
    assert_equal(cpu.kind.code, Kind.U64)
    assert_equal(_joined(cpu.field, "."), "spec.needs.cpu_millis")
    assert_false(cpu.repeated)
    assert_equal(_flag(submit, "spec.needs.whole-host").kind.code, Kind.BOOL)
    assert_equal(_flag(submit, "spec.priority").kind.code, Kind.I32)
    assert_equal(_flag(submit, "spec.needs.gpus").kind.code, Kind.U32)
    var args = _flag(submit, "spec.args")
    assert_equal(args.kind.code, Kind.TEXT)
    assert_true(args.repeated)
    assert_equal(_flag(submit, "spec.wall-limit-seconds").kind.code, Kind.SECONDS)
    var network = _flag(submit, "spec.network")
    assert_equal(network.kind.code, Kind.ENUM)
    var shorts = List[String]()
    var names = List[String]()
    for i in range(len(network.kind.choices)):
        shorts.append(network.kind.choices[i].short)
        names.append(network.kind.choices[i].name)
    assert_equal(_joined(shorts, ","), "unspecified,none,allow-list,open")
    assert_equal(
        _joined(names, ","),
        "NETWORK_LEVEL_UNSPECIFIED,NETWORK_LEVEL_NONE,NETWORK_LEVEL_ALLOW_LIST,NETWORK_LEVEL_OPEN",
    )
    var env = _flag(submit, "spec.env")
    assert_equal(env.kind.code, Kind.PAIR)
    assert_equal(env.kind.key.value(), Kind.TEXT)
    assert_equal(env.kind.value.value(), Kind.TEXT)
    assert_equal(len(env.kind.choices), 0)
    assert_true(env.repeated)
    var ports = _flag(submit, "spec.ports-file")
    assert_equal(ports.kind.code, Kind.FILE)
    assert_equal(_joined(ports.field, "."), "spec.ports")
    assert_false(ports.repeated)
    assert_false(Bool(ports.oneof))


def main() raises:
    test_each_call_is_one_command_in_the_definitions_order()
    test_the_job_service_requires_eight_flags()
    test_submit_is_keyed_on_its_id_flag()
    test_a_flag_of_each_kind()
    print("test_commands: PASS")
