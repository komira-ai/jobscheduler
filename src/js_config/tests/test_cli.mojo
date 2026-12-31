# =============================================================================
# test_cli.mojo: the command line of js-lease-server as `server_command`
# declares it, and `given_flags`, the record of which flags a command line
# typed.
#
# Ported from crates/js-lease-server: `the_flags_have_their_names_and_no_default`
# (src/config/tunings_tests.rs), `every_flag_beside_config_is_refused_by_name`,
# `the_refused_flags_are_every_flag` and `the_first_flag_given_is_the_one_named`
# (tests/server/config_one_file.rs: which flag is recorded, wherever `--config`
# is), `a_server_given_a_removed_lease_flag_refuses_to_start`
# (tests/server/startup.rs: an unknown flag is refused naming it), and the
# NEED_AGENT_POOL list of src/flags.rs. Added: the declaration of every flag
# (order, hidden, repeatable, value names, defaults), `--help` and
# `--version`, and the boundaries of `given_flags` (a value is not a flag, a
# flag typed twice is recorded once, a default is not typed).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from cli_flags import Command

from js_config.cli import (
    ABOUT,
    NEED_AGENT_POOL,
    PROGRAM,
    given_flags,
    server_command,
)
from js_config.text import contains_word, joined

comptime VERSION = "0.1.0"
comptime MORE = "\n\nFor more information, try '--help'.\n"
comptime USAGE = "\n\nUsage: js-lease-server [OPTIONS]"


def _command() -> Command:
    return server_command(String(VERSION))


def _refusal(args: List[String]) -> String:
    """The text of the refusal of `args`; `accepted` when they parse."""
    try:
        _ = _command().parse(args)
    except e:
        return e.text.copy()
    return String("accepted")


def _status(args: List[String]) -> Int:
    """The exit status of the refusal of `args`; -1 when they parse."""
    try:
        _ = _command().parse(args)
    except e:
        return e.exit_status
    return -1


def _given(args: List[String]) -> String:
    return joined(given_flags(args, _command()), ",")


def _names() -> String:
    var command = _command()
    var out = List[String]()
    for i in range(len(command.flags)):
        out.append(command.flags[i].name.copy())
    return joined(out, ",")


def test_the_command_declares_every_flag_of_the_rust_cli_in_its_order() raises:
    assert_equal(String(PROGRAM), "js-lease-server")
    assert_equal(len(_command().flags), 58)
    assert_equal(
        _names(),
        "config,listen,job-listen,metrics-listen,ready-listen,state-file,boot,"
        "pool-config,token-file,client-token,client-class,agent-token-file,"
        "agent-pool-config,agent-hello-burst,agent-hello-interval,"
        "require-host-credential,placement,cpu-slack,pack-limit,score-balance,"
        "score-slack-tolerance-ppm,key-share-percent,backfill-bounds-enforced,"
        "backfill-margin,placement-curves,curve-hosts,placement-kind-curves,"
        "curve-max-wait-seconds,memory-curve-hosts,cold-cpu-millis,"
        "cold-memory-bytes,cold-memory-bytes-on,cold-cpu-millis-on,"
        "estimate-feed,tick,tls-cert,tls-key,agent-client-ca,max-connections,"
        "handshake-timeout,header-timeout,read-timeout,write-timeout,"
        "max-requests,drain-timeout,drain-hold,usage-db,usage-off,"
        "profile-store-bytes,history-retention-days,job-retention,"
        "job-feed-retention,job-allocation-retention,max-job-wall,store,"
        "allow-sqlite-store,store-unreachable-after,log-level",
    )


def test_exactly_four_flags_are_hidden() raises:
    var command = _command()
    var hidden = List[String]()
    for i in range(len(command.flags)):
        if command.flags[i].is_hidden:
            hidden.append(command.flags[i].name.copy())
    assert_equal(
        joined(hidden, ","),
        "pool-config,agent-token-file,require-host-credential,"
        "curve-max-wait-seconds",
    )


def test_exactly_seven_flags_repeat() raises:
    var command = _command()
    var repeated = List[String]()
    for i in range(len(command.flags)):
        if command.flags[i].is_repeatable:
            repeated.append(command.flags[i].name.copy())
    assert_equal(
        joined(repeated, ","),
        "client-token,client-class,agent-pool-config,curve-hosts,"
        "memory-curve-hosts,cold-memory-bytes-on,cold-cpu-millis-on",
    )


def test_exactly_four_flags_are_switches() raises:
    var command = _command()
    var switches = List[String]()
    for i in range(len(command.flags)):
        if not command.flags[i].takes_value():
            switches.append(command.flags[i].name.copy())
    assert_equal(
        joined(switches, ","),
        "require-host-credential,estimate-feed,usage-off,allow-sqlite-store",
    )


def test_no_flag_is_declared_required_or_conflicting() raises:
    # clap's `required_unless_present` and `conflicts_with` are applied by
    # `read_flags`, which names the flags as clap names them.
    var command = _command()
    for i in range(len(command.flags)):
        assert_false(command.flags[i].is_required)
        assert_equal(len(command.flags[i].conflicting), 0)
        assert_equal(len(command.flags[i].required_with), 0)


def test_the_value_names_are_the_ones_clap_prints() raises:
    var command = _command()
    var specs = List[String]()
    for i in range(len(command.flags)):
        var name = command.flags[i].name.copy()
        if (
            name == "client-token"
            or name == "client-class"
            or name == "curve-hosts"
            or name == "memory-curve-hosts"
            or name == "curve-max-wait-seconds"
            or name == "cold-memory-bytes-on"
            or name == "cold-cpu-millis-on"
            or name == "listen"
            or name == "agent-hello-burst"
            or name == "log-level"
            or name == "estimate-feed"
        ):
            specs.append(command.flags[i].spec())
    assert_equal(
        joined(specs, "; "),
        "--listen <LISTEN>; --client-token <NAME=PATH>;"
        " --client-class <NAME=CLASS>; --agent-hello-burst"
        " <AGENT_HELLO_BURST>; --curve-hosts <HOST,...>;"
        " --curve-max-wait-seconds <SECONDS>; --memory-curve-hosts"
        " <HOST,...>; --cold-memory-bytes-on <OS=BYTES>;"
        " --cold-cpu-millis-on <OS=MILLIS>; --estimate-feed;"
        " --log-level <LOG_LEVEL>",
    )


def test_the_defaults_are_those_of_the_rust_cli_and_the_tunings_have_none() raises:
    var command = _command()
    var rows = List[String]()
    for i in range(len(command.flags)):
        if command.flags[i].default_value:
            rows.append(
                command.flags[i].name
                + "="
                + command.flags[i].default_value.value()
            )
    assert_equal(
        joined(rows, ";"),
        "listen=127.0.0.1:7300;agent-hello-burst=60;agent-hello-interval=1s;"
        "placement-curves=off;placement-kind-curves=on;cold-cpu-millis=22000;"
        "cold-memory-bytes=4294967296;tick=5s;max-connections=256;"
        "handshake-timeout=10s;header-timeout=10s;read-timeout=30s;"
        "write-timeout=10s;max-requests=100;drain-timeout=10s;"
        "drain-hold=15s;profile-store-bytes=268435456;"
        "history-retention-days=90;job-retention=7d;"
        "job-feed-retention=100000;job-allocation-retention=14d;"
        "store-unreachable-after=60s;log-level=info",
    )
    # A tuning left out reads as none, so it is told apart from js-sched's
    # own default given on the command line.
    for i in range(len(command.flags)):
        var name = command.flags[i].name.copy()
        if (
            name == "score-balance"
            or name == "score-slack-tolerance-ppm"
            or name == "key-share-percent"
        ):
            assert_false(Bool(command.flags[i].default_value))


def test_the_choices_are_those_of_the_enums() raises:
    var command = _command()
    var rows = List[String]()
    for i in range(len(command.flags)):
        if len(command.flags[i].choices) > 0:
            rows.append(
                command.flags[i].name + ":" + joined(command.flags[i].choices, "|")
            )
    assert_equal(
        joined(rows, ";"),
        "boot:initialise|resume;backfill-bounds-enforced:true|false;"
        "log-level:error|warn|info|debug|trace",
    )


def test_the_agent_pool_list_is_the_rust_one() raises:
    var need = NEED_AGENT_POOL()
    assert_equal(len(need), 21)
    assert_equal(
        joined(need, " "),
        "--agent-hello-burst --agent-hello-interval --require-host-credential"
        " --placement --estimate-feed --cpu-slack --pack-limit"
        " --backfill-bounds-enforced --backfill-margin --score-balance"
        " --score-slack-tolerance-ppm --key-share-percent --placement-curves"
        " --placement-kind-curves --curve-hosts --memory-curve-hosts"
        " --cold-cpu-millis --cold-memory-bytes --cold-memory-bytes-on"
        " --cold-cpu-millis-on --job-listen",
    )
    for flag in ["--agent-token-file", "--client-token", "--client-class",
                 "--curve-max-wait-seconds", "--log-level",
                 "--agent-pool-config", "--listen", "--config"]:
        assert_false(contains_word(need, String(flag)))
    # Every name in the list is a flag the command declares.
    var command = _command()
    for flag in need:
        var found = False
        for i in range(len(command.flags)):
            if "--" + command.flags[i].name == flag:
                found = True
        assert_true(found)


def test_version_prints_the_program_and_its_version_on_stdout() raises:
    assert_equal(_refusal(["--version"]), "js-lease-server 0.1.0\n")
    assert_equal(_status(["--version"]), 0)
    assert_equal(_refusal(["-V"]), "js-lease-server 0.1.0\n")
    assert_equal(_status(["-V"]), 0)


def test_help_prints_the_about_the_usage_and_only_the_visible_flags() raises:
    var help = _command().help()
    assert_true(help.startswith(String(ABOUT) + "\n\nUsage: js-lease-server [OPTIONS]\n"))
    assert_true("--listen <LISTEN>" in help)
    assert_true("[default: 127.0.0.1:7300]" in help)
    assert_true("--boot <BOOT>" in help)
    assert_true("[possible values: initialise, resume]" in help)
    assert_true("--cold-memory-bytes-on <OS=BYTES>" in help)
    assert_true("--client-token <NAME=PATH>" in help)
    for hidden in ["--pool-config", "--agent-token-file",
                   "--require-host-credential", "--curve-max-wait-seconds"]:
        assert_false(hidden in help)
    assert_equal(_refusal(["--help"]), help)
    assert_equal(_refusal(["-h"]), help)
    assert_equal(_status(["--help"]), 0)


def test_an_unknown_flag_is_refused_naming_it() raises:
    for flag in ["--no-such-flag", "--default-ttl", "--max-ttl",
                 "--cpu-floor-permille"]:
        var text = _refusal([String(flag)])
        assert_equal(
            text,
            String("error: unexpected argument '", flag, "' found", USAGE, MORE),
        )
        assert_equal(_status([String(flag)]), 2)
    # With `=` the name alone is named.
    assert_equal(
        _refusal(["--default-ttl=60s"]),
        "error: unexpected argument '--default-ttl' found" + USAGE + MORE,
    )
    # A word, and a short flag, are no flag either.
    assert_equal(
        _refusal(["word"]),
        "error: unexpected argument 'word' found" + USAGE + MORE,
    )
    assert_equal(
        _refusal(["-x"]),
        "error: unexpected argument '-x' found" + USAGE + MORE,
    )


def test_a_switch_given_twice_a_value_for_a_switch_and_a_missing_value_are_refused() raises:
    assert_equal(
        _refusal(["--usage-off", "--usage-off"]),
        "error: the argument '--usage-off' cannot be used multiple times"
        + USAGE + MORE,
    )
    assert_equal(
        _refusal(["--tick=1s", "--tick=2s"]),
        "error: the argument '--tick <TICK>' cannot be used multiple times"
        + USAGE + MORE,
    )
    assert_equal(
        _refusal(["--usage-off=yes"]),
        "error: unexpected value 'yes' for '--usage-off' found; no more were"
        " expected" + USAGE + MORE,
    )
    assert_equal(
        _refusal(["--tick"]),
        "error: a value is required for '--tick <TICK>' but none was supplied"
        + MORE,
    )
    # A value that starts with a dash is the flag's only as `--flag=value`.
    assert_equal(
        _refusal(["--score-balance", "-1"]),
        "error: a value is required for '--score-balance <SCORE_BALANCE>' but"
        " none was supplied" + MORE,
    )
    # The range of the flag is `read_flags`'s: the parser takes any i64.
    assert_equal(_refusal(["--score-balance=-1"]), "accepted")


def test_a_repeatable_flag_may_be_given_again() raises:
    assert_equal(
        _refusal([
            "--client-token=a=/a", "--client-token=b=/b",
            "--agent-pool-config=/p", "--agent-pool-config=/q",
            "--cold-memory-bytes-on=macos=1", "--cold-memory-bytes-on=linux=2",
        ]),
        "accepted",
    )


def test_a_boot_mode_and_a_backfill_switch_and_a_log_level_outside_their_words_are_refused() raises:
    assert_equal(
        _refusal(["--boot=restart"]),
        "error: invalid value 'restart' for '--boot <BOOT>'\n"
        "  [possible values: initialise, resume]" + MORE,
    )
    assert_equal(
        _refusal(["--backfill-bounds-enforced=yes"]),
        "error: invalid value 'yes' for '--backfill-bounds-enforced"
        " <BACKFILL_BOUNDS_ENFORCED>'\n  [possible values: true, false]" + MORE,
    )
    assert_equal(
        _refusal(["--log-level=verbose"]),
        "error: invalid value 'verbose' for '--log-level <LOG_LEVEL>'\n"
        "  [possible values: error, warn, info, debug, trace]" + MORE,
    )
    assert_equal(_status(["--log-level=INFO"]), 2)
    assert_equal(_refusal(["--log-level=trace"]), "accepted")


def test_a_number_flag_is_read_as_clap_reads_it() raises:
    # The u32 and u16 flags are read as i64, the u64 flags as u64.
    assert_equal(
        _refusal(["--max-connections=abc"]),
        "error: invalid value 'abc' for '--max-connections <MAX_CONNECTIONS>':"
        " invalid digit found in string" + MORE,
    )
    assert_equal(
        _refusal(["--max-requests="]),
        "error: invalid value '' for '--max-requests <MAX_REQUESTS>': cannot"
        " parse integer from empty string" + MORE,
    )
    assert_equal(
        _refusal(["--agent-hello-burst=9223372036854775808"]),
        "error: invalid value '9223372036854775808' for '--agent-hello-burst"
        " <AGENT_HELLO_BURST>': number too large to fit in target type" + MORE,
    )
    assert_equal(
        _refusal(["--cold-cpu-millis=-1"]),
        "error: invalid value '-1' for '--cold-cpu-millis <COLD_CPU_MILLIS>':"
        " invalid digit found in string" + MORE,
    )
    assert_equal(
        _refusal(["--history-retention-days=18446744073709551616"]),
        "error: invalid value '18446744073709551616' for"
        " '--history-retention-days <HISTORY_RETENTION_DAYS>': number too"
        " large to fit in target type" + MORE,
    )


def test_given_flags_lists_the_typed_flags_in_command_line_order() raises:
    assert_equal(
        _given(["--tick", "3s", "--listen", "127.0.0.1:0", "--usage-off"]),
        "--tick,--listen,--usage-off",
    )
    assert_equal(_given(List[String]()), "")


def test_given_flags_leaves_out_config_wherever_it_is() raises:
    # tests/server/config_one_file.rs: `--tick 3s` written before `--config`
    # is still the first flag.
    assert_equal(
        _given(["--tick", "3s", "--config", "js.toml", "--listen", "a"]),
        "--tick,--listen",
    )
    assert_equal(_given(["--config", "js.toml"]), "")
    assert_equal(_given(["--config=js.toml", "--tick=3s"]), "--tick")
    assert_equal(
        _given(["--cpu-slack", "1.1", "--config", "js.toml", "--listen", "a"]),
        "--cpu-slack,--listen",
    )
    assert_equal(
        _given(["--listen", "a", "--cpu-slack", "1.1", "--config", "js.toml"]),
        "--listen,--cpu-slack",
    )


def test_given_flags_does_not_take_a_value_for_a_flag() raises:
    # The value of a flag that takes one is skipped, even when it spells a
    # flag; a value written with `=` is part of its argument.
    assert_equal(_given(["--state-file=--listen"]), "--state-file")
    assert_equal(
        _given(["--state-file=--listen", "--tick", "3s"]), "--state-file,--tick"
    )
    # A lone dash is a value, and is skipped as one.
    assert_equal(_given(["--tick", "-", "--usage-off"]), "--tick,--usage-off")


def test_given_flags_records_a_flag_typed_twice_once_in_its_first_place() raises:
    assert_equal(
        _given([
            "--client-token", "a=/a", "--tick", "1s",
            "--client-token=b=/b", "--curve-hosts", "h",
        ]),
        "--client-token,--tick,--curve-hosts",
    )
    assert_equal(_given(["--usage-off", "--usage-off"]), "--usage-off")


def test_given_flags_counts_a_flag_typed_with_its_default_value() raises:
    assert_equal(_given(["--listen", "127.0.0.1:7300"]), "--listen")
    assert_equal(_given(["--log-level=info", "--tick=5s"]), "--log-level,--tick")


def test_given_flags_records_a_switch_and_the_hidden_flags() raises:
    assert_equal(
        _given([
            "--require-host-credential", "--agent-token-file", "/f",
            "--pool-config=/p", "--curve-max-wait-seconds", "30",
            "--estimate-feed",
        ]),
        "--require-host-credential,--agent-token-file,--pool-config,"
        "--curve-max-wait-seconds,--estimate-feed",
    )


def _beside() -> List[String]:
    """Every flag of the command line but `--config`, each with a value that
    parses (the table of `beside()` in tests/server/config_one_file.rs, and
    the four hidden flags)."""
    return [
        "--listen=127.0.0.1:0", "--state-file=/state", "--boot=resume",
        "--agent-hello-burst=5", "--agent-hello-interval=5s",
        "--placement=js-sched", "--cpu-slack=1.1", "--pack-limit=0.8",
        "--backfill-bounds-enforced=false", "--backfill-margin=2m",
        "--score-balance=2", "--score-slack-tolerance-ppm=5000",
        "--key-share-percent=40", "--cold-cpu-millis=2000",
        "--cold-memory-bytes=8589934592", "--cold-memory-bytes-on=macos=4294967296",
        "--cold-cpu-millis-on=macos=1000", "--placement-curves=shadow",
        "--placement-kind-curves=on", "--curve-hosts=h-1,h-2",
        "--memory-curve-hosts=h-1", "--tick=3s", "--tls-cert=/cert",
        "--tls-key=/key", "--agent-client-ca=/ca", "--max-connections=7",
        "--handshake-timeout=3s", "--header-timeout=4s", "--read-timeout=5s",
        "--write-timeout=6s", "--max-requests=9", "--drain-timeout=7s",
        "--drain-hold=8s", "--usage-db=/usage.db", "--profile-store-bytes=5",
        "--history-retention-days=5", "--job-retention=3d",
        "--job-feed-retention=500", "--job-allocation-retention=3d",
        "--job-listen=127.0.0.1:0", "--max-job-wall=12h", "--store=/store",
        "--store-unreachable-after=90s", "--log-level=debug",
        "--metrics-listen=127.0.0.1:9100", "--ready-listen=127.0.0.1:9101",
        "--usage-off", "--estimate-feed", "--allow-sqlite-store",
        "--token-file=/file", "--agent-pool-config=/file",
        "--client-token=a=/file", "--client-class=a=release",
        "--agent-token-file=/file", "--require-host-credential",
        "--pool-config=/file", "--curve-max-wait-seconds=30",
    ]


def _flag_of(arg: String) -> String:
    var eq = arg.find("=").or_else(-1)
    if eq < 0:
        return arg.copy()
    return String(arg[byte=0:eq])


def test_given_flags_passes_over_words_that_are_not_flags_of_the_command() raises:
    # A word that does not start with two dashes, a bare `--`, and a long flag
    # the command does not declare are not recorded.
    assert_equal(_given(["word", "--tick", "3s", "-x", "--"]), "--tick")
    assert_equal(_given(["--not-a-flag", "--listen", "a"]), "--listen")
    assert_equal(_given(["--not-a-flag=1", "--tick=3s"]), "--tick")


def test_the_beside_config_table_names_every_flag_but_config_once() raises:
    var rows = _beside()
    var command = _command()
    assert_equal(len(rows), len(command.flags) - 1)
    for i in range(len(command.flags)):
        var name = "--" + command.flags[i].name
        var count = 0
        for row in rows:
            if _flag_of(row) == name:
                count += 1
        if command.flags[i].name == "config":
            assert_equal(count, 0)
        else:
            assert_equal(count, 1)


def test_each_flag_beside_config_is_recorded_before_and_after_it() raises:
    for row in _beside():
        var flag = _flag_of(row)
        assert_equal(_given([row, "--config", "js.toml"]), flag)
        assert_equal(_given(["--config", "js.toml", row]), flag)
        assert_equal(_given(["--config=js.toml", row]), flag)


def test_the_first_flag_typed_is_the_first_recorded() raises:
    assert_equal(
        _given(["--config", "js.toml", "--cpu-slack", "1.1", "--listen", "a"]),
        "--cpu-slack,--listen",
    )
    assert_equal(
        _given(["--config", "js.toml", "--listen", "a", "--cpu-slack", "1.1"]),
        "--listen,--cpu-slack",
    )


def main() raises:
    test_the_command_declares_every_flag_of_the_rust_cli_in_its_order()
    test_exactly_four_flags_are_hidden()
    test_exactly_seven_flags_repeat()
    test_exactly_four_flags_are_switches()
    test_no_flag_is_declared_required_or_conflicting()
    test_the_value_names_are_the_ones_clap_prints()
    test_the_defaults_are_those_of_the_rust_cli_and_the_tunings_have_none()
    test_the_choices_are_those_of_the_enums()
    test_the_agent_pool_list_is_the_rust_one()
    test_version_prints_the_program_and_its_version_on_stdout()
    test_help_prints_the_about_the_usage_and_only_the_visible_flags()
    test_an_unknown_flag_is_refused_naming_it()
    test_a_switch_given_twice_a_value_for_a_switch_and_a_missing_value_are_refused()
    test_a_repeatable_flag_may_be_given_again()
    test_a_boot_mode_and_a_backfill_switch_and_a_log_level_outside_their_words_are_refused()
    test_a_number_flag_is_read_as_clap_reads_it()
    test_given_flags_lists_the_typed_flags_in_command_line_order()
    test_given_flags_leaves_out_config_wherever_it_is()
    test_given_flags_does_not_take_a_value_for_a_flag()
    test_given_flags_records_a_flag_typed_twice_once_in_its_first_place()
    test_given_flags_counts_a_flag_typed_with_its_default_value()
    test_given_flags_records_a_switch_and_the_hidden_flags()
    test_given_flags_passes_over_words_that_are_not_flags_of_the_command()
    test_the_beside_config_table_names_every_flag_but_config_once()
    test_each_flag_beside_config_is_recorded_before_and_after_it()
    test_the_first_flag_typed_is_the_first_recorded()
    print("test_cli: PASS")
