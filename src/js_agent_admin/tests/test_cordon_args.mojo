# =============================================================================
# test_cordon_args.mojo: the command line of `js-agent cordon` and where it connects
# (js_agent_admin.cordon_args).
#
# Ports the unit cases of crates/js-agent/src/cordon/args.rs and the flag cases of
# crates/js-agent/tests/agent/cordon/verb.rs and flags_file.rs that decide on the parsed flags: the
# duration syntax, the holder name, the bounds of `--lease-secs`, the flags that conflict or require
# each other, the hidden flags a script of an earlier release still gives, the help text, the
# settings read from the agent's flags file (read as the agent reads it, by the user `euid`), and
# the certificate the verb sends.
#
# Differences from Rust, each tested here: `--for` is counted in whole seconds and a total past
# the number of seconds a millisecond count holds is refused like any other too large one; the
# words of a refused command line are komira's cli_flags (clap's form), so the tests that name them
# check the parts the Rust tests check; a flags file may carry agent flags this verb does not read,
# which are passed over (js_agent_host's `read_agent_flags` serves no session flag, so the verb reads
# the session flags of the file itself).
#
# Catches: `--for 0` (which would end at once), a bare `--for 3600` whose unit a reader would have
# to guess, a number too large to count taken as small, a holder sent to the server to be refused
# there, a `--lease-secs` of 0 or past the server's cut, a second value that silently wins beside
# `--flags-file`, a host certificate without its key, a flags file the agent would refuse that the verb
# trusts, a refusal that does not name the file or the flag, and a hidden flag that is refused.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.fake import FakeFiles
from js_agent_host.seams import FileFacts

from js_agent_admin.cordon_args import (
    AFTER_HELP,
    Refusal,
    Settings,
    help_text,
    hidden_flag_names,
    login,
    parse_args,
    parse_holder,
    parse_window,
    settings,
    visible_flag_names,
)

comptime FLAGS = "/etc/js-agent/flags"
comptime FACTS = "/var/lib/hostkeeper/facts.json"
comptime CERT = "/var/lib/hostkeeper/identity/host.crt"
comptime KEY = "/var/lib/hostkeeper/identity/host.key"
comptime EUID: UInt32 = 1000
comptime BAD_WINDOW = " is not a duration such as 90m, 2h or 1h30m (units s, m, h, d)"


def _w(text: String) -> List[String]:
    """The words of `text`, split at each space."""
    var out = List[String]()
    for piece in text.split(" "):
        out.append(String(piece))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _refusal(flags: String) -> String:
    """The text with which the command line `flags` is refused, or `accepted`."""
    try:
        _ = parse_args(_w(flags))
    except e:
        return e.text.copy()
    return String("accepted")


def _window_error(text: String) -> String:
    """The reason `--for` text is refused, or `accepted`."""
    try:
        _ = parse_window(text)
    except e:
        return e.reason.copy()
    return String("accepted")


def _file(text: String, mode: Int, uid: UInt32) -> FileFacts:
    return FileFacts(True, mode, uid, _bytes(text))


def _files_with(flags_text: String, mode: Int) -> FakeFiles:
    """A machine whose agent flags file holds `flags_text` (root-owned, mode `mode`)."""
    return FakeFiles().with_facts(FLAGS, _file(flags_text, mode, UInt32(0)))


def _settings_of(flags_text: String, mode: Int) raises Refusal -> Settings:
    var args = parse_args(_w("--flags-file " + String(FLAGS) + " --for 1m"))
    return settings(args, EUID, _files_with(flags_text, mode))


def _settings_error(flags_text: String, mode: Int) -> String:
    """The text with which the settings of the flags file are refused, or `accepted`."""
    try:
        _ = _settings_of(flags_text, mode)
    except e:
        return e.text.copy()
    return String("accepted")


def _certified() -> String:
    """The flags file of a host hostkeeper manages: its id from the facts file, its certificate and key, and
    the lease server and pool."""
    return (
        "# the agent's flags\n--server=https://leases.example:7300\n--pool=farm\n--host-id-from-facts="
        + String(FACTS)
        + "\n--ca-cert=/etc/js-agent/ca.pem\n--host-cert="
        + String(CERT)
        + "\n--host-key="
        + String(KEY)
        + "\n"
    )


def _repeat(ch: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += ch
    return out^


# ---- the duration of `--for` -----------------------------------------------------------------------------


def test_a_window_is_terms_of_a_number_and_a_unit() raises:
    """Sums of `<digits><unit>` terms with the units s, m, h and d are the seconds they say, up to the most seconds a
    millisecond count holds.

    Catches: a unit read wrong and a sum that wraps."""
    assert_equal(parse_window("1s"), UInt64(1))
    assert_equal(parse_window("90m"), UInt64(5400))
    assert_equal(parse_window("1h30m"), UInt64(5400))
    assert_equal(parse_window("2d1s"), UInt64(172_801))
    assert_equal(parse_window("45s"), UInt64(45))
    assert_equal(parse_window("2h"), UInt64(7200))
    assert_equal(parse_window("1h30m5s"), UInt64(5405))
    assert_equal(parse_window("1d"), UInt64(86400))
    assert_equal(parse_window("007s"), UInt64(7))
    assert_equal(parse_window("18446744073709551s"), UInt64(18_446_744_073_709_551))
    assert_equal(parse_window("18446744073709550s1s"), UInt64(18_446_744_073_709_551))


def test_a_window_that_is_not_one_is_refused_with_its_text_quoted() raises:
    """The empty text, zero, a bare number, an unknown unit, a unit with no number, a trailing number, a sign, a
    space, a fraction and numbers too large to count each fail with the text quoted as Rust's `{:?}` quotes it.

    Catches: `--for 0`, which would end at once, and a bare `--for 3600` whose unit a reader would have to guess."""
    for text in [
        "",
        "0s",
        "0h0m",
        "5",
        "2x",
        "h",
        "1h2",
        "-1h",
        " 1h",
        "1.5h",
        "99999999999999999999s",
        "18446744073709551615h",
        "18446744073709551615s1s",
        "18446744073709552s",
        "18446744073709551s1s",
    ]:
        assert_equal(_window_error(String(text)), '"' + String(text) + '"' + BAD_WINDOW)
    assert_equal(_window_error('a"b'), '"a\\"b"' + BAD_WINDOW)


# ---- the holder --------------------------------------------------------------------------------------------


def test_a_holder_is_an_id_and_a_bad_one_says_the_id_rule() raises:
    """`parse_holder` takes a name of 1 to 63 characters of `[a-z0-9._-]` and refuses an empty, upper case,
    spaced or too long one with the id rule's words.

    Catches: a holder sent to the server to be refused there."""
    assert_equal(String(parse_holder("ops-1")), "ops-1")
    assert_equal(String(parse_holder("a.b_c-9")), "a.b_c-9")
    assert_equal(String(parse_holder(_repeat("x", 63))), _repeat("x", 63))
    var bads: List[String] = ["", "Ops", "a b"]
    bads.append(_repeat("x", 64))
    for bad in bads:
        var reason = String()
        try:
            _ = parse_holder(bad)
        except e:
            reason = e.reason.copy()
        assert_true(reason.contains("cordon holder"), bad + ": " + reason)


# ---- the flags ------------------------------------------------------------------------------------------------


def test_the_defaults_are_a_lease_of_300_seconds_and_a_holder_of_the_runs_own() raises:
    """Given only the server and the window the lease is 300 s, no holder is named, no take-over is asked and
    nothing else is set.

    Catches: a default that is not the one the page and the help say."""
    var args = parse_args(_w("--server http://127.0.0.1:7300 --for 2h"))
    assert_equal(args.server.value(), "http://127.0.0.1:7300")
    assert_equal(args.window_secs, UInt64(7200))
    assert_equal(args.lease_secs, UInt64(300))
    assert_false(Bool(args.holder))
    assert_false(args.take_over)
    assert_false(Bool(args.flags_file))
    assert_false(Bool(args.host_cert))
    assert_false(Bool(args.host_key))
    assert_false(Bool(args.ca_cert))
    assert_false(Bool(args.host_id))
    assert_false(Bool(args.host_id_from_facts))
    assert_false(Bool(args.state_root))
    assert_false(Bool(args.token_file))


def test_every_flag_is_read_into_its_field() raises:
    """Each flag the verb has lands in its own field, with the holder checked as an id.

    Catches: two fields read from the wrong flags."""
    var args = parse_args(
        _w(
            "--server https://leases.example:7300 --host-cert /c --host-key /k --ca-cert /ca --host-id h-9 --for 1h30m"
            " --lease-secs 3600 --holder ops.alice-1 --take-over"
        )
    )
    assert_equal(args.server.value(), "https://leases.example:7300")
    assert_equal(args.host_cert.value(), "/c")
    assert_equal(args.host_key.value(), "/k")
    assert_equal(args.ca_cert.value(), "/ca")
    assert_equal(args.host_id.value(), "h-9")
    assert_equal(args.window_secs, UInt64(5400))
    assert_equal(args.lease_secs, UInt64(3600))
    assert_equal(String(args.holder.value()), "ops.alice-1")
    assert_true(args.take_over)
    var facts = parse_args(_w("--server http://127.0.0.1:1 --host-id-from-facts /facts.json --for 1m"))
    assert_equal(facts.host_id_from_facts.value(), "/facts.json")
    var file = parse_args(_w("--flags-file /f --for 1m"))
    assert_equal(file.flags_file.value(), "/f")
    assert_false(Bool(file.server))


def test_the_lease_length_is_from_1_to_3600() raises:
    """`--lease-secs` of 1 and of 3600 are taken; 0, 3601, a negative number and a word are refused naming the flag.

    Catches: a lease of 0, which would renew in a loop, and one past the server's cut."""
    assert_equal(parse_args(_w("--server http://127.0.0.1:1 --for 1m --lease-secs 1")).lease_secs, UInt64(1))
    assert_equal(parse_args(_w("--server http://127.0.0.1:1 --for 1m --lease-secs 3600")).lease_secs, UInt64(3600))
    for bad in ["0", "3601", "-5", "many", "99999999999999999999"]:
        var text = _refusal("--server http://127.0.0.1:1 --for 1m --lease-secs " + String(bad))
        assert_true(text.contains("--lease-secs"), String(bad) + ": " + text)


def test_a_wrong_window_names_the_flag_and_the_text() raises:
    """A `--for` that is not a duration is refused naming `--for` and the text given.

    Catches: a window error that does not say which flag."""
    var text = _refusal("--server http://127.0.0.1:1 --for 2x")
    assert_true(text.contains("--for"), text)
    assert_true(text.contains("2x"), text)
    assert_true(text.contains("is not a duration such as 90m"), text)


def test_a_holder_that_is_not_an_id_is_refused_naming_the_flag() raises:
    """A `--holder` that is empty, upper case, spaced or too long is refused naming `--holder`.

    Catches: a holder that reaches the server."""
    var bads: List[String] = ["Ops"]
    bads.append(_repeat("x", 64))
    for bad in bads:
        var text = _refusal("--server http://127.0.0.1:1 --for 1m --holder " + bad)
        assert_true(text.contains("--holder"), text)
    var args = List[String]()
    for word in _w("--server http://127.0.0.1:1 --for 1m --holder"):
        args.append(word)
    args.append("")
    var empty = String("accepted")
    try:
        _ = parse_args(args)
    except e:
        empty = e.text.copy()
    assert_true(empty.contains("--holder"), empty)


def test_the_window_and_the_server_are_required() raises:
    """With no `--for` the refusal names `--for`; with neither `--flags-file` nor `--server` it names `--server`;
    a flag given twice, an unknown flag and a stray word are refused too.

    Catches: a wrong flag that starts a window."""
    assert_true(_refusal("--server http://127.0.0.1:1").contains("--for"))
    assert_true(_refusal("--for 1h").contains("--server"))
    assert_true(_refusal("--host-id h-1 --for 1m").contains("--server"))
    assert_true(_refusal("--server http://127.0.0.1:1 --for 1m --for 2m").contains("--for"))
    assert_true(_refusal("--server http://127.0.0.1:1 --for 1m --nope").contains("--nope"))
    assert_true(_refusal("--server http://127.0.0.1:1 --for 1m stray").contains("stray"))
    assert_true(_refusal("--server --for 1m").contains("--server"))


def test_a_flag_the_flags_file_names_may_not_be_given_beside_it() raises:
    """`--flags-file` with any of `--server`, `--ca-cert`, `--host-id`, `--host-id-from-facts`, `--host-cert` or
    `--host-key` is refused with the words `cannot be used with`, where a second value would silently win.

    Catches: a second value that silently wins beside the flags file."""
    for pair in [
        "--server https://other:7300",
        "--ca-cert /ca.pem",
        "--host-id node-6",
        "--host-id-from-facts /f.json",
        "--host-cert /c",
        "--host-key /k",
    ]:
        var text = _refusal("--flags-file /f --for 1m " + String(pair))
        assert_true(text.contains("cannot be used with"), String(pair) + ": " + text)
    assert_equal(_refusal("--flags-file /f --for 1m --state-root /s --token-file /t"), "accepted")
    assert_equal(_refusal("--flags-file /f --for 1m --lease-secs 60 --holder me --take-over"), "accepted")


def _requires(given: String, missing: String) raises:
    var text = _refusal("--server http://127.0.0.1:1 --for 1m " + given + " /run/hostkeeper/host.file")
    assert_true(
        text.contains("the following required arguments were not provided:\n  " + missing + " <PATH>"),
        given + ": " + text,
    )


def test_one_host_flag_without_the_other_names_the_other() raises:
    """`--host-cert` without `--host-key`, and the reverse, are refused naming the missing flag in the words of a
    required argument.

    Catches: a host certificate that is sent without its key."""
    _requires("--host-cert", "--host-key")
    _requires("--host-key", "--host-cert")


def test_two_ways_to_name_the_host_conflict() raises:
    """`--host-id` beside `--host-id-from-facts` is refused with `cannot be used with`.

    Catches: a pair of flags where one silently wins."""
    var text = _refusal("--server http://127.0.0.1:1 --for 1m --host-id h-1 --host-id-from-facts /f.json")
    assert_true(text.contains("cannot be used with"), text)


def test_the_flags_of_an_earlier_release_are_accepted_and_hidden() raises:
    """`--state-root` and `--token-file` are read and kept, listed as hidden flags and left out of the help.

    Catches: a verb that refuses the flags a script written for an earlier release gives, and a help that lists them."""
    var args = parse_args(
        _w("--server http://127.0.0.1:1 --for 1m --state-root /no/such/state --token-file /no/such/token")
    )
    assert_equal(args.state_root.value(), "/no/such/state")
    assert_equal(args.token_file.value(), "/no/such/token")
    var hidden = hidden_flag_names()
    assert_equal(len(hidden), 2)
    assert_equal(hidden[0], "--state-root")
    assert_equal(hidden[1], "--token-file")
    var help = help_text()
    for name in hidden:
        assert_false(help.contains(name), name)


def test_the_visible_flags_are_listed_in_the_help_and_each_is_accepted() raises:
    """The visible flags are the eleven the page names, each in the help with its value name (each is read by the
    tests above).

    Catches: a flag declared and not read, and one read and not declared."""
    var names = visible_flag_names()
    assert_equal(len(names), 11)
    for name in [
        "--flags-file",
        "--server",
        "--host-cert",
        "--host-key",
        "--ca-cert",
        "--host-id",
        "--host-id-from-facts",
        "--for",
        "--lease-secs",
        "--holder",
        "--take-over",
    ]:
        var found = False
        for have in names:
            if have == String(name):
                found = True
        assert_true(found, name)
        assert_true(help_text().contains(String(name)), name)
    var help = help_text()
    assert_true(help.contains("--for <DURATION>"), help)
    assert_true(help.contains("--lease-secs <N>"), help)
    assert_true(help.contains("--flags-file <PATH>"), help)
    assert_true(help.contains("--holder <NAME>"), help)


def test_help_is_a_refusal_for_standard_output_and_lists_the_lines_and_statuses() raises:
    """`--help` is raised as a refusal that goes to standard output with the help text, which names every line the verb
    prints and every exit status, and says that a process killed with SIGKILL leaves its cordon to lapse within
    `--lease-secs`.

    Catches: a help that is an error, one that is silent about the lapse, and one that stops listing a line a script
    reads, the holder and the ways to recover from a stale one."""
    var found = Refusal(String(), False)
    try:
        _ = parse_args(_w("--help"))
    except e:
        found = e^
    assert_true(found.help)
    assert_equal(found.text, help_text())
    assert_true(help_text().contains(AFTER_HELP))
    for word in [
        "cordoned host=<id> holder=<h> expires_in_ms=<n> leases=<n>",
        "idle host=<id>",
        "lifted host=<id>",
        "lapsed host=<id>",
        "kept host=<id> reason=already_cordoned holder=<h|-> expires_in_ms=<n>",
        "kept host=<id> reason=taken_over holder=<h|->",
        "SIGHUP",
        "--take-over",
        "js host uncordon --host-id <id>",
        "SIGKILL",
        "lapses by itself within --lease-secs",
        "3 another holder's cordon",
    ]:
        assert_true(help_text().contains(String(word)), word)
    var wrong = Refusal(String(), True)
    try:
        _ = parse_args(_w("--nope"))
    except e:
        wrong = e^
    assert_false(wrong.help)


# ---- where the verb connects --------------------------------------------------------------------------------------


def test_the_verbs_own_flags_are_the_settings_without_a_flags_file() raises:
    """Without `--flags-file` the settings are the verb's own flags, as given.

    Catches: a setting taken from the wrong flag."""
    var args = parse_args(
        _w(
            "--server https://leases.example:7300 --host-cert /c --host-key /k --ca-cert /ca --host-id h-9 --for 1m"
        )
    )
    var got = settings(args, EUID, FakeFiles())
    assert_equal(got.server, "https://leases.example:7300")
    assert_equal(got.ca_cert.value(), "/ca")
    assert_equal(got.host_id.value(), "h-9")
    assert_false(Bool(got.host_id_from_facts))
    assert_equal(got.host_cert.value(), "/c")
    assert_equal(got.host_key.value(), "/k")


def test_the_agents_flags_file_names_the_server_the_host_and_the_host_certificate() raises:
    """With `--flags-file` the settings are the file's: its server, the certificate to trust, its host id source and
    its host certificate and key, read as the agent reads the file.

    Catches: a verb that takes another identity than the certificate the file names."""
    var got = _settings_of(_certified(), 0o644)
    assert_equal(got.server, "https://leases.example:7300")
    assert_equal(got.ca_cert.value(), "/etc/js-agent/ca.pem")
    assert_false(Bool(got.host_id))
    assert_equal(got.host_id_from_facts.value(), String(FACTS))
    assert_equal(got.host_cert.value(), String(CERT))
    assert_equal(got.host_key.value(), String(KEY))
    var plain = _settings_of("--server=https://leases.example:7300\n--pool=farm\n--host-id=node-5\n", 0o644)
    assert_equal(plain.host_id.value(), "node-5")
    assert_false(Bool(plain.host_cert))


def test_agent_flags_of_the_file_that_the_verb_does_not_read_are_passed_over() raises:
    """A flags file also holding the agent's other flags (a label, a CPU limit) gives its server and pool as before.

    Catches: a verb that refuses the flags file of a host whose agent has more flags than the verb needs."""
    var text = _certified() + "--label=rack=r1\n--cpu-millis=4000\n--no-jobs\n"
    var got = _settings_of(text, 0o644)
    assert_equal(got.server, "https://leases.example:7300")


def test_a_flags_file_the_agent_would_refuse_is_refused_with_its_reason() raises:
    """A file group or others can write, a file owned by another user, a file that is not there, a file without the
    agent's required `--pool`, a file naming one host flag without the other, a nested `--flags-file` and a file
    naming both ways to name the host are each refused with the reason that names the file or the flag.

    Catches: a verb that trusts a file the agent would not, and one where a second value silently wins."""
    var good = "--server=https://leases.example:7300\n--pool=farm\n--host-id=node-5\n"
    assert_equal(
        _settings_error(good, 0o664),
        "--flags-file /etc/js-agent/flags: writable by group or others (mode 0664)",
    )
    var no_pool = _settings_error("--server=https://leases.example:7300\n--host-id=node-5\n", 0o644)
    assert_true(no_pool.contains("the following required arguments were not provided"), no_pool)
    assert_true(no_pool.contains("--pool <NAME>"), no_pool)
    var no_key = _settings_error(good + "--host-cert=" + String(CERT) + "\n", 0o644)
    assert_true(no_key.contains("--host-key <PATH>"), no_key)
    var no_cert = _settings_error(good + "--host-key=" + String(KEY) + "\n", 0o644)
    assert_true(no_cert.contains("--host-cert <PATH>"), no_cert)
    var both = _settings_error(good + "--host-id-from-facts=/f.json\n", 0o644)
    assert_true(both.contains("cannot be used with"), both)
    var nested = _settings_error(good + "--flags-file=/other\n", 0o644)
    assert_true(nested.contains("may not appear in a flags file"), nested)
    var not_a_flag = _settings_error(good + "pool\n", 0o644)
    assert_true(not_a_flag.contains("not a flag"), not_a_flag)
    var no_server = _settings_error("--pool=farm\n", 0o644)
    assert_true(no_server.contains("--server"), no_server)

    var other_user = FakeFiles().with_facts(FLAGS, _file(good, 0o644, UInt32(5)))
    var args = parse_args(_w("--flags-file " + String(FLAGS) + " --for 1m"))
    var owned = String("accepted")
    try:
        _ = settings(args, EUID, other_user)
    except e:
        owned = e.text.copy()
    assert_true(owned.contains("owned by user 5"), owned)

    var absent = String("accepted")
    try:
        _ = settings(args, EUID, FakeFiles())
    except e:
        absent = e.text.copy()
    assert_true(absent.startswith("--flags-file /etc/js-agent/flags: cannot be read: "), absent)


def test_a_flags_file_of_the_users_own_is_trusted_like_roots() raises:
    """A flags file owned by the user running the verb is read like a root-owned one.

    Catches: an owner rule that trusts root alone."""
    var mine = FakeFiles().with_facts(
        FLAGS, _file("--server=https://leases.example:7300\n--pool=farm\n--host-id=node-5\n", 0o600, EUID)
    )
    var args = parse_args(_w("--flags-file " + String(FLAGS) + " --for 1m"))
    assert_equal(settings(args, EUID, mine).host_id.value(), "node-5")


# ---- how the verb proves who it is -----------------------------------------------------------------------------------


def test_the_host_certificate_is_what_the_verb_sends_and_the_words_name_its_path_only() raises:
    """With a certificate and a key the verb sends them, and the words that say so name the certificate's path and
    nothing of either file.

    Catches: a verb that connects with another identity than the one hostkeeper keeps, and a key in the words."""
    var chosen = login(_settings_of(_certified(), 0o644))
    assert_equal(chosen.host_cert, String(CERT))
    assert_equal(chosen.host_key, String(KEY))
    assert_equal(chosen.said, "the host certificate " + String(CERT))
    assert_false(chosen.said.contains(String(KEY)))


def test_without_a_host_certificate_and_key_the_verb_says_where_they_are_named() raises:
    """With neither, or with one of the two, the verb is refused with the words that name both flags and the place
    they may be given.

    Catches: a verb that cordons with some other identity."""
    var said = "--host-cert and --host-key: required, here or in the --flags-file that names them"
    var plain = _settings_of("--server=https://leases.example:7300\n--pool=farm\n--host-id=node-5\n", 0o644)
    var text = String("accepted")
    try:
        _ = login(plain)
    except e:
        text = e.text.copy()
    assert_equal(text, said)
    var half = plain.copy()
    half.host_cert = Optional[String]("/c")
    text = String("accepted")
    try:
        _ = login(half)
    except e:
        text = e.text.copy()
    assert_equal(text, said)


def main() raises:
    test_a_window_is_terms_of_a_number_and_a_unit()
    test_a_window_that_is_not_one_is_refused_with_its_text_quoted()
    test_a_holder_is_an_id_and_a_bad_one_says_the_id_rule()
    test_the_defaults_are_a_lease_of_300_seconds_and_a_holder_of_the_runs_own()
    test_every_flag_is_read_into_its_field()
    test_the_lease_length_is_from_1_to_3600()
    test_a_wrong_window_names_the_flag_and_the_text()
    test_a_holder_that_is_not_an_id_is_refused_naming_the_flag()
    test_the_window_and_the_server_are_required()
    test_a_flag_the_flags_file_names_may_not_be_given_beside_it()
    test_one_host_flag_without_the_other_names_the_other()
    test_two_ways_to_name_the_host_conflict()
    test_the_flags_of_an_earlier_release_are_accepted_and_hidden()
    test_the_visible_flags_are_listed_in_the_help_and_each_is_accepted()
    test_help_is_a_refusal_for_standard_output_and_lists_the_lines_and_statuses()
    test_the_verbs_own_flags_are_the_settings_without_a_flags_file()
    test_the_agents_flags_file_names_the_server_the_host_and_the_host_certificate()
    test_agent_flags_of_the_file_that_the_verb_does_not_read_are_passed_over()
    test_a_flags_file_the_agent_would_refuse_is_refused_with_its_reason()
    test_a_flags_file_of_the_users_own_is_trusted_like_roots()
    test_the_host_certificate_is_what_the_verb_sends_and_the_words_name_its_path_only()
    test_without_a_host_certificate_and_key_the_verb_says_where_they_are_named()
    print("test_cordon_args: PASS")
