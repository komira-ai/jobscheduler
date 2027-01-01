# =============================================================================
# test_contract_params.mojo: the `--params <file>` table
# (js_server_update_hook.params).
#
# The ported tests of crates/js-lease-server/tests/update_hook/contract.rs
# (section params.rs): `a_params_table_reads_into_its_fields`,
# `every_params_refusal_names_its_key`,
# `a_params_file_is_read_from_disk_and_a_missing_one_is_refused`,
# `the_flags_are_put_into_the_params`.
#
# Differences from the Rust tests:
# - the errors are one struct with a `kind` and the key it names;
# - komira's TOML reader names the line and column of a syntax error, where the
#   `toml` crate's words are its own: the test pins the fixed prefix and that a
#   place is named;
# - the words of a file that cannot be read are the words of the call that
#   failed (the Rust test pins the operating system's text): the test pins the
#   fixed prefix and the file's path in the rest;
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_server_update_hook.args import DEFAULT_UNIT, Flags
from js_server_update_hook.params import Params, ParamsError

comptime FULL_PARAMS = (
    '"updater.staged_release" = "/opt/releases/2.0.0"\n'
    '"updater.previous_release" = "/opt/releases/1.0.0"\n'
    '"updater.target_version" = "2.0.0"\n'
    '"updater.previous_version" = "1.0.0"\n'
    "defer_retry_secs = 60\n"
    '"updater.something_new" = 5\n'
    'unrelated = "x"\n'
)
comptime BASE = '"updater.staged_release" = "/r"\n"updater.target_version" = "2"\n'


def _refusal(text: String) raises -> ParamsError:
    """The refusal of the params table `text`, which must be refused."""
    try:
        _ = Params.parse(text)
    except e:
        return e.copy()
    raise Error("the table was accepted: " + text)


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


def test_a_params_table_reads_into_its_fields() raises:
    """A full table reads into every field with the flags' fields at their defaults, a first install's table has no previous release or version, zero seconds is allowed and keys the hook does not read are ignored."""
    var got = Params.parse(FULL_PARAMS)
    assert_equal(got.staged_release, "/opt/releases/2.0.0")
    assert_equal(got.previous_release.value(), "/opt/releases/1.0.0")
    assert_equal(got.target_version, "2.0.0")
    assert_equal(got.previous_version.value(), "1.0.0")
    assert_equal(got.defer_retry_secs, 60)
    assert_false(Bool(got.release_link))
    assert_equal(got.unit, DEFAULT_UNIT)
    var first = Params.parse(
        '"updater.staged_release" = "/r/2"\n"updater.target_version" ='
        ' "2"\ndefer_retry_secs = 0\n'
    )
    assert_false(Bool(first.previous_release))
    assert_false(Bool(first.previous_version))
    assert_equal(first.defer_retry_secs, 0)


def test_every_params_refusal_names_its_key() raises:
    """Each refusal of a params table is its kind with its exact words: not TOML, a missing key (the retry seconds first, then the staged release, then the target version), a key of the wrong type, a relative directory, and seconds that are negative, fractional or text."""
    var syntax = _refusal("this is = = not toml")
    assert_equal(syntax.kind, ParamsError.SYNTAX)
    assert_true(
        String(syntax).startswith("the params file is not a TOML table: "),
        String(syntax),
    )

    var missing = _refusal("")
    assert_equal(missing.kind, ParamsError.MISSING)
    assert_equal(missing.key, "defer_retry_secs")
    assert_equal(String(missing), 'params key "defer_retry_secs" is required')

    assert_equal(
        String(
            _refusal('defer_retry_secs = 1\n"updater.target_version" = "2"\n')
        ),
        'params key "updater.staged_release" is required',
    )
    assert_equal(
        String(
            _refusal('defer_retry_secs = 1\n"updater.staged_release" = "/r"\n')
        ),
        'params key "updater.target_version" is required',
    )

    var seconds = (
        'params key "defer_retry_secs" must be a whole number of seconds, not'
        " negative"
    )
    var cases = List[Tuple[String, String]]()
    cases.append(("defer_retry_secs = -1\n", seconds))
    cases.append(("defer_retry_secs = 1.5\n", seconds))
    cases.append(('defer_retry_secs = "60"\n', seconds))
    cases.append((
        'defer_retry_secs = 1\n"updater.previous_version" = 1\n',
        'params key "updater.previous_version" must be a string',
    ))
    cases.append((
        'defer_retry_secs = 1\n"updater.previous_release" = "rel/1"\n',
        'params key "updater.previous_release" must be an absolute path',
    ))
    cases.append((
        'defer_retry_secs = 1\n"updater.previous_release" = 7\n',
        'params key "updater.previous_release" must be a string',
    ))
    for i in range(len(cases)):
        assert_equal(
            String(_refusal(String(BASE) + cases[i][0])), cases[i][1], cases[i][0]
        )

    var not_text_staged = _refusal(
        'defer_retry_secs = 1\n"updater.staged_release" = 5\n'
        '"updater.target_version" = "2"\n'
    )
    assert_equal(not_text_staged.kind, ParamsError.NOT_TEXT)
    assert_equal(not_text_staged.key, "updater.staged_release")
    var relative_staged = _refusal(
        'defer_retry_secs = 1\n"updater.staged_release" = "r"\n'
        '"updater.target_version" = "2"\n'
    )
    assert_equal(relative_staged.kind, ParamsError.RELATIVE)
    assert_equal(relative_staged.key, "updater.staged_release")
    assert_equal(
        String(
            _refusal(
                'defer_retry_secs = 1\n"updater.staged_release" = "/r"\n'
                '"updater.target_version" = 2\n'
            )
        ),
        'params key "updater.target_version" must be a string',
    )


def test_a_params_file_is_read_from_disk_and_a_missing_one_is_refused() raises:
    """`Params.read` reads a file from disk, and a missing file is a read refusal with the fixed prefix and the path."""
    var dir = realpath(mkdtemp())
    var file = dir + "/params.toml"
    with open(file, "w") as f:
        f.write(FULL_PARAMS)
    var read = Params.read(file)
    var parsed = Params.parse(FULL_PARAMS)
    assert_equal(read.staged_release, parsed.staged_release)
    assert_equal(read.target_version, parsed.target_version)
    assert_equal(read.defer_retry_secs, parsed.defer_retry_secs)

    var missing = dir + "/absent.toml"
    var said = ParamsError.missing("x")
    var refused = False
    try:
        _ = Params.read(missing)
    except e:
        said = e.copy()
        refused = True
    assert_true(refused)
    assert_equal(said.kind, ParamsError.READ)
    assert_true(
        String(said).startswith("cannot read the params file: "), String(said)
    )
    assert_true(missing in String(said), String(said))
    _remove_tree(dir)


def test_the_flags_are_put_into_the_params() raises:
    """`with_flags` puts the release link and the unit in, and with no flags leaves no link and the default unit (not a unit left from before)."""
    var base = Params.parse(FULL_PARAMS)
    var flags = Flags()
    flags.release_link = Optional[String]("/opt/link")
    flags.unit = Optional[String]("u.service")
    base.with_flags(flags)
    assert_equal(base.release_link.value(), "/opt/link")
    assert_equal(base.unit, "u.service")
    assert_equal(base.target_version, "2.0.0")
    base.with_flags(Flags())
    assert_false(Bool(base.release_link))
    assert_equal(base.unit, DEFAULT_UNIT)


def main() raises:
    test_a_params_table_reads_into_its_fields()
    test_every_params_refusal_names_its_key()
    test_a_params_file_is_read_from_disk_and_a_missing_one_is_refused()
    test_the_flags_are_put_into_the_params()
    print("test_contract_params: PASS")
