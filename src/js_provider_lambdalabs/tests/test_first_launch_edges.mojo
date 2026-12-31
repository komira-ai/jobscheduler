# =============================================================================
# test_first_launch_edges.mojo: the edges of the first-launch runner's
# helpers: the numbers its flags may hold, the words of a failed file call,
# and the text of a refused table.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostRef
from js_provider_lambdalabs import Refused
from js_provider_lambdalabs.first_launch_args import parse_u64
from js_provider_lambdalabs.first_launch_rig import make_dir, write_file
from js_provider_lambdalabs.first_launch_state import RealSync, State, StateError
from runtime_paths import test_tmpdir


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/edges-" + name
    make_dir(dir)
    return dir^


def _state() raises -> State:
    return State(
        acquire=AcquireId.new("first-launch-abc"),
        launched_unix=5,
        key_name="k",
        instance_type="gpu_1x_a10",
        region="r",
        price_cents_per_hour=75,
        instances=List[HostRef](),
    )


def _create_error(path: String) raises -> StateError:
    var state = _state()
    try:
        state.create(path, RealSync())
    except e:
        return e^
    raise Error("the state file was created at " + path)


def test_a_number_is_digits_with_an_optional_plus_up_to_the_largest_u64() raises:
    """`parse_u64` reads digits, accepts one leading `+` and the largest u64,
    and refuses an empty text, a lone `+`, a sign, a non-digit and a number
    one above the largest."""
    assert_equal(parse_u64("42").value(), UInt64(42))
    assert_equal(parse_u64("+7").value(), UInt64(7))
    assert_equal(parse_u64("18446744073709551615").value(), UInt64(18446744073709551615))
    assert_false(Bool(parse_u64("")))
    assert_false(Bool(parse_u64("+")))
    assert_false(Bool(parse_u64("-1")))
    assert_false(Bool(parse_u64("4x")))
    assert_false(Bool(parse_u64("18446744073709551616")))
    assert_false(Bool(parse_u64("99999999999999999999")))


def test_a_state_file_that_cannot_be_made_says_why_in_the_words_of_the_failed_call() raises:
    """Creating a state file in a directory that is not there reads `entity
    not found`, one whose parent is a file reads `not a directory`, and one
    that exists reads `entity already exists`."""
    var dir = _scratch("why")
    var missing = _create_error(dir + "/absent/state")
    assert_equal(String(missing), dir + "/absent/state: entity not found")
    write_file(dir + "/plain", "x", 0o600)
    var under_file = _create_error(dir + "/plain/state")
    assert_equal(String(under_file), dir + "/plain/state: not a directory")
    var again = _create_error(dir + "/plain")
    assert_equal(String(again), dir + "/plain: entity already exists")


def test_a_rewrite_over_a_directory_is_an_error_naming_the_path() raises:
    """`State.replace` over a path that is a directory cannot rename onto it
    and says so with the path first."""
    var dir = _scratch("rename")
    make_dir(dir + "/target")
    var state = _state()
    var failed = False
    var text = String()
    try:
        state.replace(dir + "/target", RealSync())
    except e:
        failed = True
        text = String(e)
    assert_true(failed)
    assert_true(text.startswith(dir + "/target: "), text)


def test_a_refused_table_reads_field_colon_reason() raises:
    """A `Refused` is written as the field at fault, a colon and a space, and
    the reason."""
    var refused = Refused("types[2].gpu", "is not a number")
    assert_equal(String(refused), "types[2].gpu: is not a number")


def main() raises:
    test_a_number_is_digits_with_an_optional_plus_up_to_the_largest_u64()
    test_a_state_file_that_cannot_be_made_says_why_in_the_words_of_the_failed_call()
    test_a_rewrite_over_a_directory_is_an_error_naming_the_path()
    test_a_refused_table_reads_field_colon_reason()
    print("test_first_launch_edges: PASS")
