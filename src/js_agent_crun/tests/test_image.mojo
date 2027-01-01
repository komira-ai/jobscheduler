# =============================================================================
# test_image.mojo: reading the config the store keeps for an image
# (`kept_config`), over files of the test's own.
#
# Catches: see the line before each test.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from js_agent_crun.image import CONFIG_LIMIT_BYTES, config_path, kept_config, parse_config
from libc.posix_io import RawWriteFd

comptime DIGEST: StaticString = "sha256:abababababababababababababababababababababababababababababababab"


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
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


def _put(path: String, body: List[UInt8]) raises:
    """Makes the file `path` hold `body`."""
    var file = RawWriteFd.open_truncate(path)
    if len(body) > 0:
        file.write_bytes(Span(body))
    file.close()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _refusal(dir: String) -> String:
    """The text of the refusal of the config kept in `dir` for `DIGEST`; empty
    when it is read."""
    try:
        _ = kept_config(dir, String(DIGEST))
    except e:
        return e.message.copy()
    return String()


# Catches: a kept config that is not read as the image's own, or a file of bytes that are not UTF-8 text turned into text
# without a look: the config that is there is read; one whose bytes are not UTF-8 is refused with the words of a failed
# read (as `read_to_string` gives in the Rust) and names the file; so are one that is too big and one that is not there.
def test_a_kept_config_that_is_not_utf8_text_is_refused() raises:
    var dir = realpath(mkdtemp())
    var path = config_path(dir, String(DIGEST))
    _put(path, _bytes('{"config":{"Entrypoint":["/bin/tool"]},"rootfs":{"diff_ids":[]}}'))
    var config = kept_config(dir, String(DIGEST))
    var args = List[String]()
    args.append("--go")
    var argv = config.argv(args)
    assert_equal(len(argv), 2)
    assert_equal(argv[0], "/bin/tool")
    assert_equal(argv[1], "--go")
    var prefix = "the config kept for the image cannot be read: " + path + ": "

    var not_text = _bytes('{"config":{"Entrypoint":["/bin/')
    not_text.append(0xFF)
    var tail = _bytes('"]}}')
    not_text.extend(Span(tail))
    _put(path, not_text)
    assert_equal(_refusal(dir), prefix + "stream did not contain valid UTF-8")

    _put(path, List[UInt8](length=CONFIG_LIMIT_BYTES + 1, fill=UInt8(32)))
    assert_equal(_refusal(dir), prefix + "too big")

    remove(path)
    assert_true(_refusal(dir).startswith(prefix), _refusal(dir))
    _remove_tree(dir)


def _argv_of(config_text: String, run_args: List[String]) raises -> List[String]:
    """The argument list the config in `config_text` gives a run that asks for `run_args`."""
    return parse_config(config_text).argv(run_args)


def _config_with(process: String) -> String:
    return '{"config":{' + process + '},"rootfs":{"diff_ids":[]}}'


def _words(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word.copy())
    return out^


def _assert_words(got: List[String], want: List[String]) raises:
    """Asserts that `got` is the whole list `want`, word by word."""
    assert_equal(len(got), len(want), "the number of words")
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Catches: an argument list that drops the image's Entrypoint, or uses its Cmd when the run gives arguments, or leaves
# the Cmd out when the run gives none, or puts the run's arguments before the Entrypoint.
def test_a_run_without_arguments_gets_the_entrypoint_and_cmd_and_one_with_arguments_replaces_the_cmd() raises:
    var both = _config_with('"Entrypoint":["/bin/tool","--flag"],"Cmd":["default","args"]')
    _assert_words(_argv_of(both, List[String]()), _words("/bin/tool", "--flag", "default", "args"))
    _assert_words(_argv_of(both, _words("one", "two")), _words("/bin/tool", "--flag", "one", "two"))

    var cmd_only = _config_with('"Cmd":["/bin/sh","-c","true"]')
    _assert_words(_argv_of(cmd_only, List[String]()), _words("/bin/sh", "-c", "true"))
    _assert_words(_argv_of(cmd_only, _words("/bin/other")), _words("/bin/other"))

    var entrypoint_only = _config_with('"Entrypoint":["/bin/tool"]')
    _assert_words(_argv_of(entrypoint_only, List[String]()), _words("/bin/tool"))
    _assert_words(_argv_of(entrypoint_only, _words("-v")), _words("/bin/tool", "-v"))


# Catches: a config with no Entrypoint and no Cmd that gives an empty command to a run that names none, and the
# refusal applied when the run does name one.
def test_a_run_with_no_command_anywhere_is_refused_and_one_that_names_a_command_is_not() raises:
    var bare = parse_config(_config_with('"Env":["A=1"]'))
    var refused = String()
    try:
        _ = bare.argv(List[String]())
    except e:
        refused = e.message.copy()
    assert_equal(refused, "the image has no ENTRYPOINT or CMD and the run gives no command")
    _assert_words(bare.argv(_words("/bin/true")), _words("/bin/true"))


# Catches: a config whose rootfs.diff_ids is not a list (a string, an object, null) read as a config, where the Rust
# refuses it, and a missing list taking the same text.
def test_a_config_whose_diff_ids_is_not_a_list_is_refused() raises:
    var prefix = "the image config is not a config: "
    var kinds = _words('"sha256:aa"', '{"a":1}', "null", "7")
    for i in range(len(kinds)):
        var refused = String()
        try:
            _ = parse_config('{"rootfs":{"diff_ids":' + kinds[i] + "}}")
        except e:
            refused = e.message.copy()
        assert_equal(refused, prefix + "rootfs.diff_ids is not a list")
    var missing = String()
    try:
        _ = parse_config('{"rootfs":{}}')
    except e:
        missing = e.message.copy()
    assert_equal(missing, prefix + "rootfs has no diff_ids")
    assert_equal(len(parse_config('{"rootfs":{"diff_ids":["sha256:aa"]}}').entrypoint), 0)


def main() raises:
    test_a_run_without_arguments_gets_the_entrypoint_and_cmd_and_one_with_arguments_replaces_the_cmd()
    test_a_run_with_no_command_anywhere_is_refused_and_one_that_names_a_command_is_not()
    test_a_config_whose_diff_ids_is_not_a_list_is_refused()
    test_a_kept_config_that_is_not_utf8_text_is_refused()
    print("test_image: PASS")
