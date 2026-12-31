# =============================================================================
# test_first_launch_args.mojo: the dry run, the plan it prints, and the command
# line of the first-launch runner.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/args.rs (the
# sixteen tests, by name) and of the two unit tests of src/first_launch.rs
# (`the_runners_constant_ids_are_valid`, `first_launch_writes_name_only_rows`).
#
# The rig is `js_provider_lambdalabs.first_launch_rig`: `Rig()` holds a
# `FakeLambda` stocked with `offers()`, a `ManualClock` that moves only when the
# runner sleeps, a scratch directory under `runtime_paths.test_tmpdir()`, a key
# file written owner-only, and the run's seams (connect, sleep, wall clock,
# directory sync, stop request). `r.exec(args)` runs `first_launch.run` and
# returns an `Outcome(status, out)`; the rig fails a run whose output holds the
# key's bytes. `r.args(extra)` is the flags every run has, then `extra`.
#
# The runner's module `first_launch` makes `OWNER`, `owner_id()`,
# `acquire_id(hash)` and `allow_list_row(instance_type)` public for the two unit
# tests (they are private in the Rust file).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs import ApiError, Architecture, Call, InstanceTypeOffer, SetupError
from js_provider_lambdalabs.first_launch import OWNER, acquire_id, allow_list_row, owner_id
from js_provider_lambdalabs.first_launch_rig import (
    BASE,
    KEY_BYTES,
    Rig,
    exists,
    hash_of,
    offers,
    read_file,
    set_mode,
    write_file,
)
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.rig import offer


def _none() -> List[String]:
    return List[String]()


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _contains_all(text: String, needles: List[String]) raises:
    for needle in needles:
        assert_true(needle in text, String('"') + needle + '" missing:\n' + text)


def _expect_usage(r: Rig, extra: List[String], message: String) raises:
    var run = r.exec(r.args(extra))
    assert_equal(run.status, 2, run.out)
    assert_true(message in run.out, run.out)
    assert_true("STOP:" in run.out, run.out)


def test_a_dry_run_launches_nothing_and_prints_the_plan_with_its_hash() raises:
    """A dry run exits 0, prints the type, region, price, limits, choice and
    key name, the hash and the stop line, calls no launch, makes no state file
    and builds the client once for the base URL."""
    var r = Rig()
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 0, run.out)
    _contains_all(
        run.out,
        [
            "instance type: gpu_1x_a10",
            "region: region-a",
            "price: 75 cents per hour (from the API)",
            "boot deadline: 900 s",
            "wall-clock cap: 1800 s",
            "spend cap: 100 cents, reached 4800 s after the launch at this price",
            "choice: the cheapest x86_64 GPU type with capacity",
            "ssh key name on the account: my-key",
            "dry run: nothing was launched.",
            "STOP: paste back this output",
        ],
    )
    assert_true("api: " + String(BASE) in run.out, run.out)
    assert_equal(hash_of(run.out).byte_length(), 16)
    assert_equal(r.fake.launched(), 0)
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_false(exists(r.state))
    var connected = r.connected()
    assert_equal(len(connected), 1)
    assert_equal(connected[0], BASE)


def test_the_cheaper_arm_type_and_the_type_without_capacity_are_passed_over() raises:
    """The dry run passes over a cheaper arm64 type, a type with no capacity
    and a cheaper GPU type the catalog table does not know, and picks the
    cheapest x86_64 type the table knows."""
    var r = Rig()
    var run = r.exec(r.args(_none()))
    assert_false("gpu_1x_h100_sxm5" in run.out, run.out)
    assert_false("gpu_1x_h100_pcie" in run.out, run.out)
    assert_false("gpu_1x_rtx6000" in run.out, run.out)
    assert_true("instance type: gpu_1x_a10\n" in run.out, run.out)


def test_flags_name_the_type_and_the_region_and_appear_in_the_plan_and_its_hash() raises:
    """`--instance-type` and `--region` choose what the plan shows and change
    its hash; a type in a region it has no capacity in is refused with status
    1."""
    var r = Rig()
    var plain = r.hash(_none())
    var run = r.exec(r.args(["--instance-type", "gpu_8x_h100_sxm5"]))
    assert_equal(run.status, 0, run.out)
    assert_true("instance type: gpu_8x_h100_sxm5" in run.out)
    assert_true("choice: named by flag" in run.out)
    assert_true(hash_of(run.out) != plain)
    run = r.exec(r.args(["--region", "region-b"]))
    assert_true("region: region-b" in run.out, run.out)
    run = r.exec(r.args(["--instance-type", "gpu_8x_h100_sxm5", "--region", "region-b"]))
    assert_equal(run.status, 1, run.out)
    assert_true("error: no x86_64 GPU instance type with capacity fits the flags" in run.out, run.out)


def test_every_limit_is_in_the_plan() raises:
    """The boot deadline, the wall-clock cap and the spend cap given as flags
    are in the plan, with the seconds the spend cap lasts; no ssh check is
    named."""
    var r = Rig()
    var run = r.exec(
        r.args(["--boot-deadline-secs", "60", "--wall-cap-secs", "120", "--spend-cap-cents", "3"])
    )
    _contains_all(
        run.out,
        [
            "boot deadline: 60 s",
            "wall-clock cap: 120 s",
            "spend cap: 3 cents, reached 144 s after the launch",
        ],
    )
    assert_false("ssh check" in run.out, run.out)


def test_a_limit_too_long_for_milliseconds_is_the_longest_one_not_a_short_one() raises:
    """A boot deadline and a wall-clock cap of 18446744073709551615 seconds
    are the longest limit there is: the plan shows u64::MAX / 1000 seconds
    for each, not the seconds of a wrapped number of milliseconds."""
    var r = Rig()
    var run = r.exec(
        r.args(["--boot-deadline-secs", "18446744073709551615", "--wall-cap-secs", "18446744073709551615"])
    )
    _contains_all(run.out, ["boot deadline: 18446744073709551 s", "wall-clock cap: 18446744073709551 s"])


def test_a_price_that_changed_since_the_dry_run_changes_the_hash() raises:
    """The hash is of the plan as read now: a new price gives another hash."""
    var r = Rig()
    var before = r.hash(_none())
    var priced = offers()
    priced[0].price_cents_per_hour = 80
    priced[5].price_cents_per_hour = 80
    r.fake.set_offers(priced^)
    assert_true(r.hash(_none()) != before)


def test_a_dry_run_with_a_state_file_in_place_is_still_a_dry_run() raises:
    """A state file that exists does not stop a dry run and is not touched."""
    var r = Rig()
    write_file(r.state, "x", 0o600)
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 0)
    assert_equal(read_file(r.state), "x")


def test_the_plan_is_refused_when_no_type_fits_or_the_api_gives_no_price_or_no_types() raises:
    """A type with no price, an account with no types and a type with no
    region each end the run with status 1 and their own sentence, and a stop
    line that says nothing was launched."""
    var r = Rig()
    r.fake.set_offers([offer("gpu_1x_a10", 0, 1, Architecture.X86_64(), ["r"])])
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("the API gave no price" in run.out, run.out)
    r.fake.set_offers(List[InstanceTypeOffer]())
    run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("no usable GPU instance type" in run.out, run.out)
    r.fake.set_offers([offer("gpu_1x_a10", 5, 1, Architecture.X86_64(), List[String]())])
    run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("no x86_64 GPU instance type with capacity" in run.out, run.out)
    assert_true("STOP: nothing was launched" in run.out)


def test_an_api_failure_reading_the_types_is_reported_whichever_read_it_hits() raises:
    """A failing read of the instance types is reported with status 1 whether
    the fault falls on the first read or, after a passing one, on the
    second."""
    var r = Rig()
    r.fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("the instance types cannot be read" in run.out, run.out)
    r.fake.pass_next(Call.InstanceTypes)
    r.fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("the instance types cannot be read" in run.out, run.out)


def test_a_key_name_the_account_cannot_hold_is_refused() raises:
    """A key name of 65 characters is refused with the rule's sentence."""
    var r = Rig()
    var args = r.args(_none())
    for i in range(len(args)):
        if args[i] == "my-key":
            args[i] = _repeat("k", 65)
    var run = r.exec(args)
    assert_equal(run.status, 1)
    assert_true("the ssh key name must be 1 to 64 printable ASCII" in run.out, run.out)


def test_a_missing_key_name_or_state_file_is_a_usage_error() raises:
    """Without `--key-name` and `--state-file` the run is a usage error,
    status 2."""
    var r = Rig()
    var run = r.exec(r.args_without_plan(_none()))
    assert_equal(run.status, 2)
    assert_true("--key-name and --state-file are required" in run.out, run.out)


def test_every_malformed_command_line_is_refused_with_status_2() raises:
    """Each malformed command line is status 2 with its sentence and a stop
    line; a missing `--base-url` or `--key-file` is named as required."""
    var r = Rig()
    _expect_usage(r, ["stray"], "unexpected argument")
    _expect_usage(r, ["--bogus", "1"], "unknown flag --bogus")
    _expect_usage(r, ["--region"], "--region needs a value")
    _expect_usage(r, ["--wall-cap-secs", "0"], "--wall-cap-secs must be a whole number above zero")
    _expect_usage(r, ["--boot-deadline-secs", "x"], "--boot-deadline-secs must be")
    _expect_usage(r, ["--spend-cap-cents", "-1"], "--spend-cap-cents must be")
    _expect_usage(r, ["--plan-hash", "abc"], "--plan-hash goes with --go")
    _expect_usage(r, ["--teardown-only", "f", "--go"], "--teardown-only stands alone")
    _expect_usage(r, ["--teardown-only", "f", "--plan-hash", "h"], "--teardown-only stands alone")
    var required: List[String] = ["--base-url", "--key-file"]
    for flag in required:
        var args = r.args(_none())
        var kept = List[String]()
        var skip = False
        for each in args:
            if skip:
                skip = False
            elif each == flag:
                skip = True
            else:
                kept.append(each)
        var run = r.exec(kept)
        assert_equal(run.status, 2)
        assert_true(flag + " is required" in run.out, run.out)


def test_a_stray_argument_is_never_echoed() raises:
    """An argument that is not a flag is not written back."""
    var r = Rig()
    var run = r.exec(r.args(["a-secret-typed-as-an-argument"]))
    assert_false("a-secret-typed" in run.out, run.out)


def test_a_key_file_others_can_read_is_refused_without_quoting_it() raises:
    """A key file readable by others is refused with the rule's sentence, the
    key's bytes are not in the output, and no call is made and no client is
    built."""
    var r = Rig()
    set_mode(r.key, 0o644)
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("nobody else can read or write" in run.out, run.out)
    assert_false(KEY_BYTES in run.out)
    assert_equal(len(r.fake.calls()), 0)
    assert_equal(len(r.connected()), 0)


def test_a_client_that_cannot_be_built_is_reported_before_any_call() raises:
    """A client the seam cannot build ends the run with status 1 and the
    setup error's sentence, before any call to the account."""
    var r = Rig()
    r.fail_connect(SetupError(SetupError.BASE_URL, "", "", ""))
    var run = r.exec(r.args(_none()))
    assert_equal(run.status, 1)
    assert_true("the base URL must be scheme://host[:port]" in run.out, run.out)
    assert_equal(len(r.fake.calls()), 0)


def test_a_ca_bundle_flag_reaches_the_client_and_is_absent_otherwise() raises:
    """`--ca-bundle` is passed to the seam that builds the client; a run
    without it passes none."""
    var r = Rig()
    var run = r.exec(r.args(["--ca-bundle", "/roots.pem"]))
    assert_equal(run.status, 0, run.out)
    run = r.exec(r.args(_none()))
    assert_equal(run.status, 0, run.out)
    var bundles = r.bundles()
    assert_equal(len(bundles), 2)
    assert_equal(bundles[0].value(), "/roots.pem")
    assert_true(not Bool(bundles[1]))


def test_the_ssh_flags_are_refused_because_the_launch_has_no_inbound_access() raises:
    """`--ssh-key`, `--ssh-user` and `--ssh-command` are refused with status 2
    for what they are (also with no value), whether or not `--go` is given,
    and their values are not echoed; nothing is launched."""
    var r = Rig()
    var cases: List[List[String]] = [
        ["--ssh-key", "/id"],
        ["--ssh-user", "ubuntu"],
        ["--ssh-command", "uptime"],
        ["--ssh-key", "/id", "--ssh-user", "ubuntu"],
        ["--ssh-key"],
    ]
    for extra in cases:
        for go in range(2):
            var flags = extra.copy()
            if go == 1:
                flags.append("--go")
            var run = r.exec(r.args(flags))
            assert_equal(run.status, 2, run.out)
            assert_true(
                "has no effect and is refused: the launch has no inbound access, so nothing can connect over ssh"
                in run.out,
                run.out,
            )
            assert_false("ubuntu" in run.out, run.out)
            assert_false("/id" in run.out, run.out)
            assert_equal(r.fake.count(Call.Launch), 0)


def test_the_runners_constant_ids_are_valid() raises:
    """The runner's owner passes the scheduler id constructor, and the owner
    with a 16-digit hex digest passes the acquire id constructor."""
    assert_equal(owner_id().as_str(), String(OWNER))
    assert_equal(acquire_id("0123456789abcdef").as_str(), "first-launch-0123456789abcdef")


def test_first_launch_writes_name_only_rows() raises:
    """The row the runner writes for an instance type is the name alone, in
    the allow-list shape, and parses as that one row."""
    var row = allow_list_row("gpu_1x_a10")
    assert_equal(row, '[[option]]\ninstance_type = "gpu_1x_a10"\n')
    assert_false("gpu_class" in row, row)
    assert_false("gpus" in row, row)
    var table = OptionTable.parse(row)
    assert_equal(len(table.rows()), 1)
    assert_equal(table.rows()[0].instance_type, "gpu_1x_a10")


def main() raises:
    test_a_dry_run_launches_nothing_and_prints_the_plan_with_its_hash()
    test_the_cheaper_arm_type_and_the_type_without_capacity_are_passed_over()
    test_flags_name_the_type_and_the_region_and_appear_in_the_plan_and_its_hash()
    test_every_limit_is_in_the_plan()
    test_a_limit_too_long_for_milliseconds_is_the_longest_one_not_a_short_one()
    test_a_price_that_changed_since_the_dry_run_changes_the_hash()
    test_a_dry_run_with_a_state_file_in_place_is_still_a_dry_run()
    test_the_plan_is_refused_when_no_type_fits_or_the_api_gives_no_price_or_no_types()
    test_an_api_failure_reading_the_types_is_reported_whichever_read_it_hits()
    test_a_key_name_the_account_cannot_hold_is_refused()
    test_a_missing_key_name_or_state_file_is_a_usage_error()
    test_every_malformed_command_line_is_refused_with_status_2()
    test_a_stray_argument_is_never_echoed()
    test_a_key_file_others_can_read_is_refused_without_quoting_it()
    test_a_client_that_cannot_be_built_is_reported_before_any_call()
    test_a_ca_bundle_flag_reaches_the_client_and_is_absent_otherwise()
    test_the_ssh_flags_are_refused_because_the_launch_has_no_inbound_access()
    test_the_runners_constant_ids_are_valid()
    test_first_launch_writes_name_only_rows()
    print("test_first_launch_args: PASS")
