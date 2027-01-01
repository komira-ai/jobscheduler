# =============================================================================
# test_contract_declaration.mojo: the hook's declaration and the bounds its
# step timeouts are held to (js_server_update_hook.declaration).
#
# The ported tests of crates/js-lease-server/tests/update_hook/contract.rs
# (section declaration.rs): `a_good_declaration_reads_into_its_fields`,
# `a_declaration_file_is_read_and_a_missing_or_malformed_one_is_refused`,
# `a_path_that_is_not_plain_is_refused`,
# `a_state_dir_that_is_not_a_write_path_is_refused`,
# `a_write_path_inside_another_or_twice_is_refused`,
# `the_declaration_must_name_exactly_one_unit`,
# `the_minimum_timeouts_are_the_sums_of_the_waits`,
# `a_step_timeout_under_its_minimum_is_refused`,
# `the_verify_deadline_must_cover_verify_and_rollback`.
#
# Differences from the Rust tests:
# - the errors are one struct with a `kind` and the fields the variant carries;
# - komira's TOML reader names the line and column of a refusal, where the
#   `toml` crate's words are its own: a test pins the fixed prefix;
# - a key of the wrong type is a `Parse` refusal here as there, and an
#   integer that is not a whole non-negative number of seconds is too;
# - the words of a file that cannot be read are the words of the call that
#   failed: the test pins the fixed prefix and the file's path;
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import (
    CUTOVER_MARGIN_SECS,
    PREPARE_MARGIN_SECS,
    ROLLBACK_MARGIN_SECS,
    START_WAIT_SECS,
    VERIFY_MARGIN_SECS,
)

from js_server_update_hook.declaration import (
    CLEANUP_SECS,
    LOCK_WAIT_SECS,
    MIN_TIMEOUTS,
    PREPARE_WORK_SECS,
    SERVE_WAIT_SECS,
    STOP_WAIT_SECS,
    VERIFY_WAIT_SECS,
    Declaration,
    DeclarationError,
    Timeouts,
)

def NAMES() -> List[String]:
    """The five steps, in order."""
    return ["prepare", "cutover", "verify", "rollback", "cleanup"]


struct Spec(Copyable, Movable):
    """A declaration's text, with each part replaceable."""

    var state_dir: String
    var paths: List[String]
    var units: List[String]
    var timeouts: List[UInt64]
    var deadline: Optional[UInt64]

    def __init__(out self):
        self.state_dir = "/srv/state"
        self.paths = ["/srv/releases", "/srv/link", "/srv/state"]
        self.units = ["js-lease-server.service"]
        self.timeouts = _min_array()
        self.deadline = None

    def text(self) -> String:
        """The declaration's TOML."""
        var deadline = String()
        if self.deadline:
            deadline = "verify_deadline_secs = " + String(self.deadline.value()) + "\n"
        return String(
            'state_dir = "', self.state_dir, '"\n', deadline,
            "extra_key = true\n[hook]\nunits = [", _list(self.units),
            "]\nwrite_paths = [", _list(self.paths), "]\nnew_key = 1\n",
            "[hook.timeout_secs]\nprepare = ", self.timeouts[0],
            "\ncutover = ", self.timeouts[1],
            "\nverify = ", self.timeouts[2],
            "\nrollback = ", self.timeouts[3],
            "\ncleanup = ", self.timeouts[4], "\n",
        )

    def refused(self) raises -> DeclarationError:
        """The refusal of this declaration, which must be refused."""
        try:
            _ = Declaration.parse(self.text())
        except e:
            return e.copy()
        raise Error("the declaration was accepted:\n" + self.text())

    def accepted(self) raises -> Declaration:
        """This declaration, which must be accepted."""
        try:
            return Declaration.parse(self.text())
        except e:
            raise Error("refused: " + String(e) + "\n" + self.text())


def _list(items: List[String]) -> String:
    """`items` as the inside of a TOML array of strings."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += '"' + items[i] + '"'
    return out^


def _min_array() -> List[UInt64]:
    """The least timeouts, in the contract's order."""
    return [
        MIN_TIMEOUTS.prepare,
        MIN_TIMEOUTS.cutover,
        MIN_TIMEOUTS.verify,
        MIN_TIMEOUTS.rollback,
        MIN_TIMEOUTS.cleanup,
    ]


def _remove_tree(path: String):
    """Removes `path` and everything under it; what cannot be removed is
    left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def test_a_good_declaration_reads_into_its_fields() raises:
    """A good declaration reads into its fields, keys the hook does not read are ignored, and `by_step` lists the five timeouts in the contract's order with their names."""
    var got = Spec().accepted()
    assert_equal(got.state_dir, "/srv/state")
    assert_equal(got.unit, "js-lease-server.service")
    assert_equal(len(got.write_paths), 3)
    assert_equal(got.write_paths[0], "/srv/releases")
    assert_equal(got.write_paths[1], "/srv/link")
    assert_equal(got.write_paths[2], "/srv/state")
    assert_true(got.timeouts == MIN_TIMEOUTS)
    var t = Timeouts(1, 2, 3, 4, 5)
    var by = t.by_step()
    assert_equal(len(by), 5)
    for i in range(5):
        assert_equal(by[i][0], NAMES()[i])
        assert_equal(by[i][1], UInt64(i + 1))


def test_a_declaration_file_is_read_and_a_missing_or_malformed_one_is_refused() raises:
    """A declaration file is read from disk, a missing one is a read refusal with the fixed prefix and the path, and text that is not TOML or lacks a key is a parse refusal."""
    var dir = realpath(mkdtemp())
    var file = dir + "/decl.toml"
    with open(file, "w") as f:
        f.write(Spec().text())
    var read = Declaration.read(file)
    assert_equal(read.unit, Spec().accepted().unit)
    assert_true(read.timeouts == MIN_TIMEOUTS)

    var missing = dir + "/absent.toml"
    var said = DeclarationError.units(0)
    var refused = False
    try:
        _ = Declaration.read(missing)
    except e:
        said = e.copy()
        refused = True
    assert_true(refused)
    assert_equal(said.kind, DeclarationError.READ)
    assert_true(
        String(said).startswith("cannot read the declaration: "), String(said)
    )
    assert_true(missing in String(said), String(said))

    for text in ["not = = toml", 'state_dir = "/a"\n']:
        var got = DeclarationError.units(0)
        var parsed = True
        try:
            _ = Declaration.parse(String(text))
        except e:
            got = e.copy()
            parsed = False
        assert_false(parsed, String(text))
        assert_equal(got.kind, DeclarationError.PARSE)
        assert_true(
            String(got).startswith("the declaration is not usable: "),
            String(got),
        )
    _remove_tree(dir)


def test_a_path_that_is_not_plain_is_refused() raises:
    """A state directory or a write path that is relative or has `..`, `.`, a doubled or a trailing slash is refused as not plain, with its exact words."""
    var words = (
        "state_dir and every write path must be absolute paths of plain"
        " components"
    )
    for bad in [
        "rel/state",
        "/srv/../state",
        "/srv/./state",
        "/srv//state",
        "/srv/state/",
    ]:
        var spec = Spec()
        spec.state_dir = String(bad)
        spec.paths = [String(bad), "/srv/link"]
        var got = spec.refused()
        assert_equal(got.kind, DeclarationError.NOT_PLAIN, String(bad))
        assert_equal(String(got), words)

        var other = Spec()
        other.paths = ["/srv/state", String(bad)]
        assert_equal(
            other.refused().kind, DeclarationError.NOT_PLAIN, "write path " + String(bad)
        )


def test_a_state_dir_that_is_not_a_write_path_is_refused() raises:
    """A state directory missing from the write paths is refused, with its exact words."""
    var spec = Spec()
    spec.paths = ["/srv/releases", "/srv/link"]
    var got = spec.refused()
    assert_equal(got.kind, DeclarationError.STATE_DIR_NOT_LISTED)
    assert_equal(String(got), "state_dir is not listed in hook.write_paths")


def test_a_write_path_inside_another_or_twice_is_refused() raises:
    """A write path inside another, or listed twice, is refused naming both, and a sibling that merely shares a name prefix is accepted.

    Catches a release directory that could reach the record or the link."""
    var spec = Spec()
    spec.paths = [
        "/srv/state",
        "/srv/releases",
        "/srv/releases/inner",
        "/srv/link",
    ]
    var got = spec.refused()
    assert_equal(got.kind, DeclarationError.NESTED)
    assert_equal(got.inner, "/srv/releases/inner")
    assert_equal(got.outer, "/srv/releases")
    assert_equal(
        String(got),
        "hook.write_paths /srv/releases/inner lies inside /srv/releases",
    )

    var twice = Spec()
    twice.paths = ["/srv/state", "/srv/state", "/srv/link"]
    assert_equal(
        String(twice.refused()),
        "hook.write_paths /srv/state lies inside /srv/state",
    )

    var sibling = Spec()
    sibling.paths = ["/srv/state", "/srv/releases", "/srv/releases-old"]
    _ = sibling.accepted()


def test_the_declaration_must_name_exactly_one_unit() raises:
    """`hook.units` with none or with two units is refused with the count, and with one is accepted."""
    for n in range(0, 3, 2):
        var spec = Spec()
        spec.units = List[String]()
        if n == 2:
            spec.units = ["a.service", "b.service"]
        var got = spec.refused()
        assert_equal(got.kind, DeclarationError.UNITS)
        assert_equal(got.count, n)
        assert_equal(
            String(got),
            "hook.units must name exactly one unit, not " + String(n),
        )


def test_the_minimum_timeouts_are_the_sums_of_the_waits() raises:
    """`MIN_TIMEOUTS` is the documented sum of each step's constants, as numbers.

    Catches a wait that grew without the least timeout growing with it."""
    assert_equal(
        MIN_TIMEOUTS.prepare, PREPARE_WORK_SECS + PREPARE_MARGIN_SECS
    )
    assert_equal(
        MIN_TIMEOUTS.cutover,
        STOP_WAIT_SECS + LOCK_WAIT_SECS + START_WAIT_SECS + CUTOVER_MARGIN_SECS,
    )
    assert_equal(MIN_TIMEOUTS.verify, VERIFY_WAIT_SECS + VERIFY_MARGIN_SECS)
    assert_equal(
        MIN_TIMEOUTS.rollback,
        STOP_WAIT_SECS
        + LOCK_WAIT_SECS
        + START_WAIT_SECS
        + SERVE_WAIT_SECS
        + ROLLBACK_MARGIN_SECS,
    )
    assert_equal(MIN_TIMEOUTS.cleanup, CLEANUP_SECS)
    assert_equal(STOP_WAIT_SECS, 90)
    assert_equal(LOCK_WAIT_SECS, 30)
    assert_equal(VERIFY_WAIT_SECS, 285)
    assert_equal(SERVE_WAIT_SECS, 120)
    assert_equal(PREPARE_WORK_SECS, 30)
    assert_equal(CLEANUP_SECS, 60)
    var least = _min_array()
    assert_equal(least[0], 90)
    assert_equal(least[1], 300)
    assert_equal(least[2], 300)
    assert_equal(least[3], 420)
    assert_equal(least[4], 60)


def test_a_step_timeout_under_its_minimum_is_refused() raises:
    """For each step a timeout one second under its minimum is refused naming the step, the declared and the minimum, one at the minimum is accepted, and with two steps short the first in the contract's order is named."""
    for i in range(5):
        var least = _min_array()[i]
        var spec = Spec()
        spec.timeouts[i] = least - 1
        var got = spec.refused()
        assert_equal(got.kind, DeclarationError.TIMEOUT)
        assert_equal(got.step, NAMES()[i])
        assert_equal(got.declared, least - 1)
        assert_equal(got.min, least)
        assert_equal(
            String(got),
            "the declared "
            + String(NAMES()[i])
            + " timeout "
            + String(least - 1)
            + " s is shorter than the hook's "
            + String(least)
            + " s",
        )
        spec.timeouts[i] = least
        _ = spec.accepted()
    var two = Spec()
    two.timeouts = [1, 1, _min_array()[2], _min_array()[3], 1]
    assert_equal(two.refused().step, "prepare")


def test_the_verify_deadline_must_cover_verify_and_rollback() raises:
    """`verify_deadline_secs` under the declared verify plus rollback timeouts is refused with its exact words, equal to them or absent is accepted, and the sum is of the declared values, not of the minimums.

    Catches an updater deadline that would roll back a verify still allowed to run."""
    var least = _min_array()
    var sum = least[2] + least[3]
    var spec = Spec()
    spec.deadline = Optional[UInt64](sum - 1)
    var got = spec.refused()
    assert_equal(got.kind, DeclarationError.VERIFY_DEADLINE)
    assert_equal(got.deadline, sum - 1)
    assert_equal(got.verify, least[2])
    assert_equal(got.rollback, least[3])
    assert_equal(
        String(got),
        "verify_deadline_secs "
        + String(sum - 1)
        + " is less than the verify bound "
        + String(least[2])
        + " plus the rollback bound "
        + String(least[3]),
    )
    spec.deadline = Optional[UInt64](sum)
    _ = spec.accepted()
    spec.deadline = None
    _ = spec.accepted()

    spec.timeouts[2] += 100
    spec.deadline = Optional[UInt64](sum)
    assert_equal(spec.refused().kind, DeclarationError.VERIFY_DEADLINE)


def main() raises:
    test_a_good_declaration_reads_into_its_fields()
    test_a_declaration_file_is_read_and_a_missing_or_malformed_one_is_refused()
    test_a_path_that_is_not_plain_is_refused()
    test_a_state_dir_that_is_not_a_write_path_is_refused()
    test_a_write_path_inside_another_or_twice_is_refused()
    test_the_declaration_must_name_exactly_one_unit()
    test_the_minimum_timeouts_are_the_sums_of_the_waits()
    test_a_step_timeout_under_its_minimum_is_refused()
    test_the_verify_deadline_must_cover_verify_and_rollback()
    print("test_contract_declaration: PASS")
