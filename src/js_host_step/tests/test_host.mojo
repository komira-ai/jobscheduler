# =============================================================================
# test_host.mojo: the vocabulary of the host layer: the constants, `Kind`,
# `Meta`, `Cmd`, `RunOutput`, `HostError`, `Account`, `UnitVerb`, `octal4`.
#
# The Rust crate crates/js-host-step has no test file of its own for these
# (its tests reach them through the planner and the hosts); the one Rust test
# whose subject is among them, `as_user_wraps_and_lookups_read_getent_exit_codes`
# of tests/plan.rs, is ported in test_plan.mojo. The tests here read the text
# each item prints and the values the Rust items hold, so that a change of a
# word a plan line or an error shows is seen.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_host_step import (
    Account,
    Cmd,
    DRY_RUN_NOTE,
    GETENT,
    HostError,
    HostErrorKind,
    Ids,
    Kind,
    Meta,
    NOTHING_TO_DO,
    RUNUSER,
    RunOutput,
    SYSTEMCTL,
    USERADD,
    UnitVerb,
    octal4,
)


def test_the_constants_are_the_words_a_plan_prints_and_the_programs_it_runs() raises:
    """The notes and the absolute program paths of the Rust crate's `lib.rs`."""
    assert_equal(DRY_RUN_NOTE, "dry run: nothing changed; re-run with --apply to carry it out")
    assert_equal(NOTHING_TO_DO, "nothing to do")
    assert_equal(SYSTEMCTL, "/usr/bin/systemctl")
    assert_equal(GETENT, "/usr/bin/getent")
    assert_equal(RUNUSER, "/usr/sbin/runuser")
    assert_equal(USERADD, "/usr/sbin/useradd")
    print("  test_the_constants_are_the_words_a_plan_prints_and_the_programs_it_runs: PASS")


def test_a_mode_is_written_in_four_octal_digits_and_never_cut() raises:
    """`{mode:04o}` of Rust: padded to four digits, and a longer number is
    written whole."""
    assert_equal(octal4(0), "0000")
    assert_equal(octal4(0o7), "0007")
    assert_equal(octal4(0o750), "0750")
    assert_equal(octal4(0o600), "0600")
    assert_equal(octal4(0o4755), "4755")
    assert_equal(octal4(0o7777), "7777")
    assert_equal(octal4(0o12345), "12345")
    print("  test_a_mode_is_written_in_four_octal_digits_and_never_cut: PASS")


def test_a_kind_compares_and_is_written_by_its_name() raises:
    """The three kinds differ, and write as the Rust variants do."""
    assert_true(Kind.FILE == Kind.FILE)
    assert_true(Kind.FILE != Kind.DIR)
    assert_true(Kind.DIR != Kind.OTHER)
    assert_true(Kind.FILE != Kind.OTHER)
    assert_equal(String(Kind.FILE), "File")
    assert_equal(String(Kind.DIR), "Dir")
    assert_equal(String(Kind.OTHER), "Other")
    print("  test_a_kind_compares_and_is_written_by_its_name: PASS")


def test_a_meta_compares_member_by_member() raises:
    """Two metas are equal only when kind, mode, owner, group and size are."""
    var a = Meta(Kind.FILE, 0o640, 900, 901, 12)
    assert_true(a == Meta(Kind.FILE, 0o640, 900, 901, 12))
    assert_true(a != Meta(Kind.DIR, 0o640, 900, 901, 12))
    assert_true(a != Meta(Kind.FILE, 0o600, 900, 901, 12))
    assert_true(a != Meta(Kind.FILE, 0o640, 1, 901, 12))
    assert_true(a != Meta(Kind.FILE, 0o640, 900, 1, 12))
    assert_true(a != Meta(Kind.FILE, 0o640, 900, 901, 13))
    assert_equal(a.kind, Kind.FILE)
    assert_equal(a.mode, 0o640)
    assert_equal(a.uid, 900)
    assert_equal(a.gid, 901)
    assert_equal(a.size, 12)
    print("  test_a_meta_compares_member_by_member: PASS")


def test_ids_compare_and_are_written_as_user_and_group() raises:
    """An owner is a user id and a group id."""
    assert_true(Ids(1, 2) == Ids(1, 2))
    assert_true(Ids(1, 2) != Ids(2, 2))
    assert_true(Ids(1, 2) != Ids(1, 1))
    assert_equal(String(Ids(1, 2)), "1:2")
    print("  test_ids_compare_and_are_written_as_user_and_group: PASS")


def test_a_command_is_a_program_and_its_arguments_in_order() raises:
    """`arg` and `add_args` add to the end of a copy; `line` and `argv` give
    the program first."""
    var plain = Cmd("/bin/x")
    assert_equal(plain.program, "/bin/x")
    assert_equal(len(plain.arguments), 0)
    assert_equal(plain.line(), "/bin/x")
    assert_equal(len(plain.argv()), 1)
    var one = plain.arg("a")
    assert_equal(len(plain.arguments), 0)
    assert_equal(one.line(), "/bin/x a")
    var more = one.add_args(List[String]("b", "c d"))
    assert_equal(more.line(), "/bin/x a b c d")
    var argv = more.argv()
    assert_equal(len(argv), 4)
    assert_equal(argv[0], "/bin/x")
    assert_equal(argv[1], "a")
    assert_equal(argv[2], "b")
    assert_equal(argv[3], "c d")
    assert_true(more == Cmd("/bin/x").arg("a").arg("b").arg("c d"))
    assert_true(more != Cmd("/bin/y").arg("a").arg("b").arg("c d"))
    assert_true(more != one)
    print("  test_a_command_is_a_program_and_its_arguments_in_order: PASS")


def test_a_command_run_as_a_user_goes_through_runuser() raises:
    """`as_user` puts the user switch first and the command after `--`, with
    the command's own arguments kept."""
    var cmd = Cmd("/bin/x").arg("a").arg("b").as_user("svc")
    assert_equal(cmd.program, RUNUSER)
    assert_equal(cmd.line(), "/usr/sbin/runuser -u svc -- /bin/x a b")
    assert_equal(Cmd("/bin/x").as_user("u").line(), "/usr/sbin/runuser -u u -- /bin/x")
    print("  test_a_command_run_as_a_user_goes_through_runuser: PASS")


def test_a_command_is_written_the_way_rust_debug_writes_it() raises:
    """The text of a command in a failed assertion."""
    assert_equal(String(Cmd("/bin/x").arg("go")), 'Cmd { program: "/bin/x", args: ["go"] }')
    assert_equal(String(Cmd("/bin/x")), 'Cmd { program: "/bin/x", args: [] }')
    print("  test_a_command_is_written_the_way_rust_debug_writes_it: PASS")


def test_what_a_program_printed_compares_whole() raises:
    """`RunOutput` holds the exit status, standard output and standard error."""
    var out = RunOutput(3, "o", "e")
    assert_equal(out.code, 3)
    assert_equal(out.stdout, "o")
    assert_equal(out.stderr, "e")
    assert_true(out == RunOutput(3, "o", "e"))
    assert_true(out != RunOutput(4, "o", "e"))
    assert_true(out != RunOutput(3, "x", "e"))
    assert_true(out != RunOutput(3, "o", "x"))
    print("  test_what_a_program_printed_compares_whole: PASS")


def test_a_host_error_reads_as_the_io_error_of_its_kind() raises:
    """The text of each kind is the Display of the Rust `io::Error` of that
    kind; a custom error is its message."""
    var missing = HostError.not_found()
    assert_true(missing.kind == HostErrorKind.NOT_FOUND)
    assert_equal(missing.text(), "entity not found")
    var denied = HostError.permission_denied()
    assert_true(denied.kind == HostErrorKind.PERMISSION_DENIED)
    assert_equal(denied.text(), "permission denied")
    assert_equal(String(denied), "permission denied")
    var big = HostError.file_too_large()
    assert_true(big.kind == HostErrorKind.FILE_TOO_LARGE)
    assert_equal(big.text(), "file too large")
    var other = HostError.other("refused: /x: why")
    assert_true(other.kind == HostErrorKind.OTHER)
    assert_equal(other.text(), "refused: /x: why")
    assert_equal(String(other), "refused: /x: why")
    assert_true(HostErrorKind.NOT_FOUND != HostErrorKind.OTHER)
    assert_true(HostErrorKind.PERMISSION_DENIED != HostErrorKind.FILE_TOO_LARGE)
    print("  test_a_host_error_reads_as_the_io_error_of_its_kind: PASS")


def test_an_account_is_a_user_and_a_group_by_name() raises:
    """`Account.root` is `root:root`; accounts compare by both names."""
    var root = Account.root()
    assert_equal(root.user, "root")
    assert_equal(root.group, "root")
    assert_true(root == Account("root", "root"))
    assert_true(Account("svc", "svc") != root)
    assert_true(Account("svc", "svc") != Account("svc", "other"))
    assert_equal(String(root), 'Account { user: "root", group: "root" }')
    print("  test_an_account_is_a_user_and_a_group_by_name: PASS")


def test_a_unit_verb_has_the_words_systemctl_takes() raises:
    """Each verb's words, and its name as Rust's `Debug` writes it."""
    assert_equal(" ".join(UnitVerb.DAEMON_RELOAD.words()), "daemon-reload")
    assert_equal(" ".join(UnitVerb.ENABLE.words()), "enable")
    assert_equal(" ".join(UnitVerb.START.words()), "start")
    assert_equal(" ".join(UnitVerb.RESTART.words()), "restart")
    assert_equal(" ".join(UnitVerb.DISABLE_NOW.words()), "disable --now")
    assert_equal(String(UnitVerb.DAEMON_RELOAD), "DaemonReload")
    assert_equal(String(UnitVerb.ENABLE), "Enable")
    assert_equal(String(UnitVerb.START), "Start")
    assert_equal(String(UnitVerb.RESTART), "Restart")
    assert_equal(String(UnitVerb.DISABLE_NOW), "DisableNow")
    assert_true(UnitVerb.START == UnitVerb.START)
    assert_true(UnitVerb.START != UnitVerb.RESTART)
    assert_false(UnitVerb.ENABLE == UnitVerb.DISABLE_NOW)
    print("  test_a_unit_verb_has_the_words_systemctl_takes: PASS")


def main() raises:
    test_the_constants_are_the_words_a_plan_prints_and_the_programs_it_runs()
    test_a_mode_is_written_in_four_octal_digits_and_never_cut()
    test_a_kind_compares_and_is_written_by_its_name()
    test_a_meta_compares_member_by_member()
    test_ids_compare_and_are_written_as_user_and_group()
    test_a_command_is_a_program_and_its_arguments_in_order()
    test_a_command_run_as_a_user_goes_through_runuser()
    test_a_command_is_written_the_way_rust_debug_writes_it()
    test_what_a_program_printed_compares_whole()
    test_a_host_error_reads_as_the_io_error_of_its_kind()
    test_an_account_is_a_user_and_a_group_by_name()
    test_a_unit_verb_has_the_words_systemctl_takes()
    print("test_host: PASS")
